# CUDA OOM against host OOM

Two failures that both get called "it OOMed" and have almost nothing in common. One
is the GPU refusing an allocation, which your process sees and can handle. The other
is the Linux kernel killing your container, which your process never sees at all.
They have different symptoms, different diagnostics and opposite fixes, and the fast
way to tell them apart is that **a CUDA OOM leaves the pod alive**.

Everything below was reproduced at $0 on this laptop during Week 3, with
`make gpu-kind-timeslice`, then repeated on a real T4.

## Symptoms

**CUDA OOM.** The container keeps running unless the app chooses to exit:

- `torch.cuda.OutOfMemoryError: CUDA out of memory. Tried to allocate ...`
- `cudaErrorMemoryAllocation`, or from the driver API, `rc=2 out of memory`
- `RuntimeError: CUDA error: out of memory`
- Pod state `Running` or `Error`, exit code 1, and **application logs exist**

**Host OOM.** The kernel kills the container:

- Pod state `OOMKilled`, **exit code 137**
- `kubectl describe pod` shows `Last State: Terminated, Reason: OOMKilled`
- `dmesg` carries `Out of memory: Killed process ... (python)`
- **No traceback.** The process got SIGKILL, so it could not log anything

The first distinction to make, before any other diagnosis:

| | CUDA OOM | Host OOM |
|---|---|---|
| What ran out | GPU VRAM | Container RAM against its `memory` limit |
| Who noticed | The CUDA driver | The Linux OOM killer / cgroup |
| Pod survives | yes | no |
| Exit code | 1, or none | **137** |
| Traceback | yes | none |
| Fixed by | smaller batch, less on the GPU | raising the `memory` limit |

Raising the memory limit does nothing for a CUDA OOM. Shrinking the batch size does
nothing for a host OOM if the data loader is what is eating RAM.

## Probable causes

**CUDA OOM, in the order worth checking:**

1. **Someone else is on the card.** The common case on any shared GPU, and the one
   Kubernetes actively hides from you. See the time-slicing section below.
2. **The model plus activations plus optimizer state genuinely do not fit.** Adam
   carries two extra fp32 states per parameter, so a model that loads fine trains OOM.
3. **Fragmentation.** Enough free VRAM in total, no contiguous block big enough.
   PyTorch reports this as `Tried to allocate X (Y free; Z reserved)` with Y > X.
4. **The desktop, or another process, is holding VRAM.** Measured here: a 2048 MiB
   card reported **1681 MiB total available**, because the display was using the rest.
5. **A dead process still holds a context.** `nvidia-smi` shows memory in use with no
   obvious owner.

**Host OOM:**

1. The `resources.limits.memory` is simply too low for the data loader.
2. Too many dataloader workers, each with a copy of the dataset.
3. Pinned memory. `pin_memory=True` allocates page-locked host RAM that cannot swap.
4. No limit set at all, so the pod inherits node pressure and gets killed on a busy node.

## The Kubernetes trap: time-slicing gives you no memory budget

This is the one that surprises SREs, and it is measured, not theoretical. With the
device plugin's time-slicing enabled, one physical GPU advertised as four:

```
GPU-0254fbce-f0d1-a7e6-23db-6b49a0613bfa, 2048 MiB, 5 MiB
GPU-0254fbce-f0d1-a7e6-23db-6b49a0613bfa, 2048 MiB, 5 MiB
distinct physical GPUs: 1
```

Four pods, identical GPU UUID, and **each one reports the full 2048 MiB as its own**.
Then four pods each allocating 700 MiB on a 2048 MiB card:

```
before: free 65 MiB of 1681 MiB
ALLOC 700 MiB FAILED: rc=2 out of memory
pods failed: 4 of 4
```

The scheduler permitted all four because it counted four devices. **Time-slicing
partitions time, not memory.** There is no VRAM budget, no enforcement and no fault
isolation, so `nvidia.com/gpu: 1` in a pod spec is not a memory reservation and
`kubectl describe node` will never show you the real contention.

Two operational details from that run:

- One pod saw **1465 MiB free and still failed to allocate 700 MiB**. A free-memory
  reading is stale the moment you read it when three other pods are allocating.
- A pod can OOM without having done anything wrong. The pod that loses this race is
  arbitrary, so the failure looks non-deterministic and gets blamed on the app.

**The same test on a 15360 MiB T4** (2026-08-26), four pods at 5300 MiB each:

```
ALLOC 5300 MiB OK, card gave up 5300 MiB, free now 9690 MiB
ALLOC 5300 MiB OK, card gave up 5300 MiB, free now 4288 MiB
ALLOC 5300 MiB FAILED: rc=2 out of memory
ALLOC 5300 MiB FAILED: rc=2 out of memory
```

**2 of 4**, where the laptop gave 4 of 4. Same lesson, cleaner arithmetic: 15095 MiB
usable, two allocations fit, two do not. The laptop's 4 of 4 mixed two causes. A CUDA
context costs about 102 MiB, under 1% of a T4 and a real fraction of a 2 GB card, so
there the contexts alone ate much of the budget before anything allocated.

If you need real memory isolation, time-slicing is the wrong tool. MIG partitions
memory in hardware (A100/H100 only); MPS shares a context and still does not isolate
memory but at least gives concurrent execution. Week 3's `docs/gpu-kind.md` has the
measured comparison.

## Diagnostics

```bash
# 0. THE FIRST QUESTION: did the pod die, and how?
kubectl get pod <pod> -o jsonpath='{.status.containerStatuses[0].lastState}{"\n"}'
kubectl describe pod <pod> | grep -A3 'Last State'
#    Reason: OOMKilled + exit 137  -> host OOM, skip to the host section
#    exit 1 with a traceback       -> CUDA OOM, continue

# 1. who is actually on the card, and is it more than one pod?
nvidia-smi --query-compute-apps=pid,used_memory --format=csv
nvidia-smi --query-gpu=memory.total,memory.used,memory.free --format=csv

# 2. is this node time-sliced? if so, allocatable is a lie about memory
kubectl get node <node> -o jsonpath='{.status.allocatable.nvidia\.com/gpu}{"\n"}'
kubectl get cm -n kube-system nvidia-device-plugin-configs -o yaml 2>/dev/null | grep -A5 replicas

# 3. how many pods are sharing one physical GPU?
kubectl get pods -A -o json | python3 -c '
import sys,json
for p in json.load(sys.stdin)["items"]:
    for c in p["spec"]["containers"]:
        g=c.get("resources",{}).get("limits",{}).get("nvidia.com/gpu")
        if g: print(p["spec"].get("nodeName"), p["metadata"]["name"], g)'

# 4. CUDA OOM only: fragmentation or genuinely full?
#    PyTorch prints "Tried to allocate X (Y free; Z reserved)". Y > X means fragmented.
python3 -c "import torch;print(torch.cuda.memory_summary())"

# 5. host OOM only: what was the limit, and what did the kernel say?
kubectl get pod <pod> -o jsonpath='{.spec.containers[0].resources}{"\n"}'
dmesg -T | grep -i 'out of memory'

# 6. leaked context: memory used, no owning process
nvidia-smi   # look for used memory with an empty process table
```

### When an OOM test passes and should not have

An allocation that returns success is not proof it was the size you asked for. The T4
run above first reported all four pods **Succeeded** at 138% oversubscription. Each had
asked for 5300 MiB and each one's free memory had dropped by 1204:

```
5300 MiB               = 5,557,452,800 bytes
5,557,452,800 mod 2^32 = 1,262,485,504 bytes = 1204 MiB
```

`cuMemAlloc_v2` through Python `ctypes` with no `argtypes` passes the size as a 32-bit
int. The call succeeds with the truncated size. Under 4 GiB nothing wraps, so it never
showed on the 2 GB card and waited for a bigger one.

```python
cuda.cuMemAlloc_v2.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_size_t]
```

Two habits from it. Declare `argtypes` on any ctypes call that takes a size. And have a
memory test report **what the card gave up** (`cuMemGetInfo` before and after), not what
it requested: the jobs in `lab/eks/` and `lab/gpu-kind/` now print both and flag a gap.

## Fix

**CUDA OOM caused by sharing.** Stop over-subscribing. Either drop the time-slicing
replica count so the scheduler stops counting devices that do not exist, or give the
workload a whole GPU. There is no setting that makes four pods fit in memory they do
not have.

**CUDA OOM, genuinely too big.** In the order that costs least:

```python
# smaller batch first, it is one number and it always works
# then gradient accumulation to keep the effective batch size
# then gradient checkpointing: recompute activations, ~30% slower, large memory win
model.gradient_checkpointing_enable()
# then mixed precision, if the card has tensor cores (T4 and later, not the MX450)
# then fragmentation relief:
#   PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True
```

`torch.cuda.empty_cache()` returns cached blocks to the driver. It helps
fragmentation between phases and does nothing for a model that does not fit.

**Leaked context.** Find and kill the owning process; if there is none and the memory
stays held, `nvidia-smi -r` resets the GPU, but only when no process has it open. In
Kubernetes the reliable fix is deleting the pod, which measured **clean release** in
Week 4's drain drill: 5 MiB used, no compute apps.

**Host OOM.** Raise `resources.limits.memory`, then find out why it was wrong:

```yaml
resources:
  limits:
    memory: 16Gi          # start from measured RSS, not a guess
    nvidia.com/gpu: 1
  requests:
    memory: 16Gi          # equal to limits gets Guaranteed QoS, killed last
```

Then reduce `num_workers`, or turn off `pin_memory` if host RAM is tight.

## Prevention

- **Set `requests.memory` equal to `limits.memory`** for GPU pods. That is Guaranteed
  QoS, which is evicted last. A GPU pod killed for host RAM has wasted the scarce resource.
- **Never treat `nvidia.com/gpu: 1` as a VRAM reservation.** It is a device count.
  Under time-slicing it is not even that.
- **Alert on the sharing, not the OOM.** If a node is time-sliced, the useful signal is
  how many pods hold slices of one card, which the scheduler will not tell you.
- **Record `DCGM_FI_DEV_FB_USED` per GPU.** It is in the dashboard for this reason:
  a CUDA OOM at 90% VRAM is a capacity problem, at 30% it is fragmentation, and the
  fixes are different.
- **Keep the exit code in your incident notes.** 137 against 1 is the entire triage,
  and it is the first thing lost when someone summarises a failure as "it OOMed".
