# GPU node NotReady, or advertising GPUs it cannot give out

A GPU node has more ways to be unhealthy than a CPU node, and most of them do not
show up as `NotReady`. The node can be `Ready` and still be useless: advertising a
GPU count from a plugin that died, cordoned by someone who forgot, or holding a card
the driver can no longer talk to. This runbook covers `NotReady` and the more common
case of a node that looks fine and schedules nothing.

The device plugin and cordon behaviours below were measured on this laptop in Week 4
(`docs/chaos-findings.md`), on kind with a real MX450. They have not been re-run on a
T4 yet. The driver-crash and cloud cases are documented, not reproduced.

## Symptoms

- `kubectl get nodes` shows `NotReady`, or `Ready,SchedulingDisabled`
- GPU pods stay `Pending` while the node looks healthy
- `kubectl get node -o jsonpath='{.status.capacity.nvidia\.com/gpu}'` returns a number
  but nothing can schedule
- Pods on the node go `Unknown` or get evicted after ~5 minutes
- `nvidia-smi` on the host hangs, returns `ERR!`, or reports no devices

## The three states that look the same from `kubectl get nodes`

| `kubectl get nodes` | What it means | GPU pods |
|---|---|---|
| `Ready` | kubelet is reporting | may still be unschedulable, see below |
| `Ready,SchedulingDisabled` | cordoned. Running pods untouched | new ones blocked |
| `NotReady` | kubelet stopped reporting past `node-monitor-grace-period` | evicted ~5 minutes later, when the default 300s `not-ready` / `unreachable` toleration runs out |

And the two scheduler messages that separate the causes. **Read the message, it names
the cause:**

| Scheduler says | Cause |
|---|---|
| `1 Insufficient nvidia.com/gpu` | no allocatable GPUs: plugin down, or all taken |
| `1 node(s) were unschedulable` | node is cordoned. Nothing to do with GPUs |
| `1 node(s) had untolerated taint` | GPU taint with no matching toleration |

## capacity is stale, allocatable is live

Measured, with the device plugin DaemonSet deleted:

```
[10s] capacity=1  allocatable=1
[20s] capacity=1  allocatable=0
[80s] capacity=1  allocatable=0
```

**`capacity` stayed 1 for the entire outage.** It is a static advertisement written
when the plugin last registered and it does not decay. `allocatable` went to 0 in
about 20 seconds. Any dashboard, script or capacity report reading `capacity` to
answer "does this fleet have GPUs" is wrong for the whole duration of an outage, and
wrong in the reassuring direction.

Two more things from that drill:

- **A running pod keeps its GPU.** The device is injected into the container's
  namespace at start; the plugin is not in the data path afterwards. Killing the
  plugin cannot take a GPU from a running container, and `nvidia-smi` inside it kept
  working throughout.
- **`allocatable` is not free capacity.** It is what the node advertises, not what is
  left. A pod stayed `Pending` for 111s against `allocatable=1` because another pod
  held the card. `kubectl describe node` under `Allocated resources` is the number
  that answers whether anything can schedule.

## Diagnostics

```bash
# 1. which of the three states is it actually in?
kubectl get nodes -o wide
kubectl get node <node> -o jsonpath='{.spec.unschedulable}{"\n"}'      # true = cordoned

# 2. what does the kubelet say is wrong? read conditions bottom-up
kubectl describe node <node> | sed -n '/Conditions/,/Addresses/p'
#    MemoryPressure / DiskPressure / PIDPressure True are all real causes
#    Ready=Unknown means the kubelet stopped reporting, not that it said "no"

# 3. capacity against allocatable against allocated. all three differ, and that is the point
kubectl get node <node> -o jsonpath='cap={.status.capacity.nvidia\.com/gpu} alloc={.status.allocatable.nvidia\.com/gpu}{"\n"}'
kubectl describe node <node> | sed -n '/Allocated resources/,/Events/p'

# 4. is the device plugin alive ON THIS NODE?
kubectl get pods -A -o wide | grep -E 'device-plugin|nvidia' | grep <node>

# 5. host level: is the driver still there? (needs node access or a debug pod)
kubectl debug node/<node> -it --image=busybox -- chroot /host nvidia-smi
#    hangs or ERR!  -> driver or hardware, see xid-triage.md
#    "no devices"   -> driver loaded but cards gone, check dmesg for Xid 79

# 6. kubelet's own view, when Ready=Unknown
kubectl debug node/<node> -it --image=busybox -- chroot /host journalctl -u kubelet -n 100

# 7. did something evict or taint it?
kubectl get node <node> -o jsonpath='{.spec.taints}{"\n"}'
kubectl get events --field-selector involvedObject.name=<node> --sort-by=.lastTimestamp | tail -20
```

## Fix

**Cordoned by accident.** The most common and most embarrassing:

```bash
kubectl uncordon <node>
```

**Device plugin down.** Restarting it restored `allocatable` in 10s in the drill:

```bash
kubectl rollout restart ds/nvidia-device-plugin-daemonset -n kube-system
# if the DaemonSet itself is gone, reapply it. capacity will keep lying until it registers
```

If the plugin crashloops, the cause is usually below it: check
`docs/runbooks/gpu-allocatable-but-unusable.md` and `driver-library-mismatch.md`. A
plugin cannot advertise a device it cannot open.

**Driver dead, node `Ready` but `nvidia-smi` broken.** Drain first, then reboot:

```bash
kubectl cordon <node>
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data
```

Measured in the drill: **drain refuses bare pods.**

```
error: cannot delete Pods that declare no controller (use --force to override)
```

A hand-run GPU debug pod will block a drain during an incident, which is exactly when
someone has left one running. With `--force` the drain took 31s on a single node and
33s with somewhere to reschedule, and the GPU came back clean: 5 MiB used, no compute
apps, no leaked context.

**`NotReady` from kubelet death.** Restart the kubelet. If the node does not come back,
on cloud terminate it and let the pool replace it. A GPU node is worth more than a CPU
node, which tempts people to nurse it; a node whose driver has crashed once will do it
again, and the cost of nursing is paid in confusing failures on the workloads that land there.

## Prevention

- **Never report fleet GPU capacity from `.status.capacity`.** Use `allocatable`, and
  subtract what is allocated. Capacity survives the outage it is supposed to reveal.
- **Alert on `allocatable` going to 0 while pods want GPUs**, not on node readiness.
  The failure that costs money is a `Ready` node advertising nothing.
- **Leave GPU headroom if you ever drain.** In the two-worker drill the survivor
  absorbed both pods and ended exactly full (`capacity=2, requested=2`). GPUs are not
  compressible: a pod gets a whole one or stays `Pending`. On a real cluster this is
  where Karpenter has to launch a node, measured at **91s** in Week 2.
- **Taint GPU nodes** (`nvidia.com/gpu:NoSchedule`, as `lab/eks/nodepool-gpu-spot.yaml`
  does) so CPU workloads cannot occupy them. A GPU node full of CPU pods is unschedulable for the only reason it exists.
- **Ship kernel logs off the node.** When a GPU node dies for real, `dmesg` dies with
  it, and `dmesg` is where the Xid was.
