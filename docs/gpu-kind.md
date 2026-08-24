# A real GPU in kind, for $0

`make lab-up` runs `fake-gpu-operator`, which invents layer 4 and nothing else. This runs the **real** `nvidia-device-plugin` against the host's actual GPU, so `nvidia.com/gpu` is genuinely allocatable and a pod that requests one runs real CUDA.

```bash
make gpu-kind        # ~50s on a warm machine
make gpu-kind-test   # asserts a pod ran actual CUDA, not just that it scheduled
make gpu-kind-down
```

Separate cluster from `lab-up` on purpose: both advertise `nvidia.com/gpu`, and running them together gives you a node claiming GPUs that half exist.

## The trap this exists to teach

Partway through building it, the cluster reached this state:

```
allocatable nvidia.com/gpu = 1     <- Kubernetes is happy
pod gpu-smoke-real  Scheduled      <- the scheduler is happy
$ kubectl logs gpu-smoke-real
sh: 1: nvidia-smi: not found       <- nothing was ever injected
```

That looks like success from every angle a dashboard can see. It is the four-layer model failing exactly where the layers meet:

- **Layer 4, the device plugin**, publishes a *number* and hands kubelet a set of device IDs. It was working perfectly.
- **Layer 3, the container runtime**, does the actual injection: mounting the driver libraries and device nodes into the container. It did not exist inside kind.

So Kubernetes confidently allocated a GPU that never reached the container. **`fake-gpu-operator` produces this state permanently and on purpose**, which is precisely why this rung has to exist: you cannot tell the difference from the Kubernetes API alone.

`make gpu-kind-test` greps the pod's logs for a real GPU UUID for this reason. A test that only asserted "pod scheduled" would have passed against a GPU that was never there.

## The three layers you have to fix, and no single doc lists all three

**1. Outer docker.** kind has no `--gpus` flag, so the node container inherits GPU access only if the nvidia runtime is docker's *default*. Needs your sudo, and `make gpu-kind` prints the exact commands rather than half-applying them:

```bash
sudo nvidia-ctk runtime configure --runtime=docker --set-as-default
sudo nvidia-ctk config --in-place --set accept-nvidia-visible-devices-as-volume-mounts=true
sudo systemctl restart docker
```

The second line is the non-obvious one. Without it the plugin cannot claim devices and you get 0 GPUs with no error anywhere. Note `systemctl restart docker` **stops running containers** unless `live-restore` is on, so tear down other kind clusters first.

**2. The device plugin.** Upstream assumes the runtime already injects the driver, true on a GPU AMI and false here. `lab/gpu-kind/device-plugin-patch.yaml` is our delta, kept as a patch so upstream stays the source of truth:

- `privileged: true` for `/dev/nvidia*`
- `NVIDIA_DRIVER_ROOT=/driver-root` with the node's `/` mounted there, because the node already holds the driver
- `DEVICE_DISCOVERY_STRATEGY=nvml`, because `auto` cannot work without the toolkit binaries in the plugin's own container

**3. The inner containerd.** The one that is easy to miss. Pods are started by containerd *inside* the kind node, which knows nothing about NVIDIA even though the node itself can see the GPU. `make gpu-kind` installs the toolkit inside the node and runs `nvidia-ctk runtime configure --runtime=containerd --set-as-default`.

## Two failures that lie to you

**A rejected patch reported as a successful rollout.** Upstream sets `allowPrivilegeEscalation: false`, and the API server rejects that combined with `privileged: true`. The patch is refused, but `kubectl rollout status` then reports success against the *old* spec. It looks applied and is not. The patch file sets both fields for this reason.

**`nvidia-ctk` writes a drop-in, not `config.toml`.** It creates `/etc/containerd/conf.d/99-nvidia.toml`, and `config.toml` imports `conf.d/*.toml`. So `grep nvidia /etc/containerd/config.toml` returns **0 matches** and looks like the command failed. `containerd config dump` is what tells the truth, and the script asserts on that rather than on the file.

## Time-slicing, and the lie it tells the scheduler

```bash
make gpu-kind-timeslice
```

**Time-slicing is a device-plugin setting, not a hardware feature.** That is why it
rehearses here for nothing, and why a 2 GB laptop card is arguably the *better*
teacher: the same lesson on a 16 GB T4 needs pods ten times larger to reach the
wall.

`lab/gpu-kind/time-slicing.yaml` sets `replicas: 4`, and the node goes from
advertising 1 GPU to 4. There is still one card.

### One card, four pods, one UUID

Four pods each requesting a whole `nvidia.com/gpu`, all scheduled, all reporting:

```
GPU-0254fbce-f0d1-a7e6-23db-6b49a0613bfa, 2048 MiB, 5 MiB
GPU-0254fbce-f0d1-a7e6-23db-6b49a0613bfa, 2048 MiB, 5 MiB
GPU-0254fbce-f0d1-a7e6-23db-6b49a0613bfa, 2048 MiB, 5 MiB
GPU-0254fbce-f0d1-a7e6-23db-6b49a0613bfa, 2048 MiB, 5 MiB
distinct physical GPUs: 1
```

Two things in that output. The **identical UUID**: the scheduler counted four
devices and there is one. And **each pod reports the full 2048 MiB**, not 512.
Nothing partitions memory, and every pod believes it owns the whole card.

### Then they fight over it

Four pods, 700 MiB each, on a card with 2048 MiB. The scheduler permitted all four
because it counted four GPUs; nothing enforces a memory budget:

```
before: free 65 MiB of 1681 MiB
ALLOC 700 MiB FAILED: rc=2 out of memory
...
pods failed: 4 of 4
```

**Time-slicing partitions time, not memory.** It interleaves kernel execution; it
does not give anyone a VRAM budget, and it provides no fault isolation either. A
pod that wedges the GPU wedges it for all four.

Two details worth pulling out of that run:

- **Total reads 1681 MiB, not 2048.** The desktop is using the rest. On a shared
  card your budget is whatever is left, not the spec sheet.
- **One pod saw 1465 MiB free and still failed to allocate 700.** Two reasons, and
  both matter operationally: the free-memory reading is **stale the instant you
  read it**, because nothing coordinates between pods; and every pod's CUDA
  context costs VRAM before it allocates anything, so four contexts on a 2 GB card
  eat a real fraction of it.

## MPS: the option between time-slicing and MIG

```bash
make gpu-mps                                   # small kernel, MPS scales
MPS_BLOCKS=256 make gpu-mps                    # saturating kernel, it does not
```

Time-slicing lets processes **take turns**. MPS lets their kernels **run at the
same time**. Whether that helps depends entirely on whether one process can fill
the GPU, and the target measures both cases.

### Measured on a 14-SM MX450, 4 clients, 8s each

Small kernel, 2 blocks, so one process cannot fill the card:

| | launches | vs one client |
|---|---|---|
| 1 client alone | 4823 | reference |
| 4 clients, time-sliced | 4727 | **0.98x** |
| 4 clients, MPS | 19257 | **3.99x** |

**Four time-sliced clients achieved the throughput of one.** The driver interleaved
their contexts; it never ran them together. MPS scaled to essentially 4x, because
a 2-block kernel leaves 12 of 14 SMs idle and separate CUDA contexts cannot share
them.

Now the same test with a 256-block kernel that saturates the card:

| | launches | vs one client |
|---|---|---|
| 1 client alone | 1138 | reference |
| 4 clients, time-sliced | 1076 | 0.95x |
| 4 clients, MPS | 1171 | **1.03x** |

**MPS bought 9%, not 300%.** That is not MPS failing. It is MPS having nothing left
to exploit, and it is the most useful thing to understand about it: *MPS converts
idle SMs into throughput, so if you have none, it converts nothing.*

Run both before believing either. A benchmark showing MPS is transformative and a
benchmark showing it is pointless are the same benchmark at different kernel
sizes, which is exactly how vendor numbers get chosen.

### What MPS does and does not fix

It shares the **compute** better. It does **not** fix what time-slicing gets wrong:

- **No memory isolation by default.** Same failure as the time-slicing OOM above.
  Volta and later do support `CUDA_MPS_PINNED_DEVICE_MEM_LIMIT` per client, which
  is the one real isolation knob short of MIG, but it is opt-in and off by default.
- **No fault isolation.** Worse in one respect: pre-Volta a client crash could take
  the MPS server down with it. Volta and later give each client its own address
  space, so this card (cc 7.5) is on the good side of that line.
- **It is global to the GPU.** The daemon changes scheduling for every CUDA process
  on the host, not just yours. The script always stops it on exit, including on
  Ctrl-C, and you should treat leaving one running as a bug.

`CUDA_MPS_ACTIVE_THREAD_PERCENTAGE` caps the SM fraction a client may use, which is
the closest thing to a compute quota without MIG.

### Checking whether MPS is running, without fooling yourself

```bash
echo get_server_list | nvidia-cuda-mps-control
```

`Cannot find MPS control daemon process` means it is off.

**Do not use `pgrep -f nvidia-cuda-mps` for this.** `-f` matches the whole command
line, so it matches the shell running the check and reports a daemon that is not
there. It caught me doing exactly that while verifying this script had cleaned up:
the daemon was already stopped and the check said otherwise. Ask the daemon; do not
grep for it.

### So which one

| | Partitions | Isolation | Needs | Good for |
|---|---|---|---|---|
| **Time-slicing** | time | none | any GPU, a ConfigMap | many tiny bursty pods, dev clusters |
| **MPS** | time + concurrent kernels | none by default | any GPU, a daemon | several small kernels that individually cannot fill the card |
| **MIG** | memory **and** SMs | hardware | A100/H100 | multi-tenant production, untrusted neighbours |

The honest summary: **time-slicing buys utilisation, MPS buys throughput, only MIG
buys isolation.** If what you actually need is one tenant not hurting another, the
first two are the wrong tool no matter how good the numbers look.

### When to reach for which

| | Partitions | Isolation | Needs |
|---|---|---|---|
| **Time-slicing** | time only | none | any GPU, a ConfigMap |
| **MPS** | time, concurrent kernels | none | any GPU, `nvidia-cuda-mps-control` |
| **MIG** | memory **and** SMs | hardware-enforced | A100/H100 only |

Time-slicing suits many small bursty inference pods that tolerate contention. It
is wrong for anything with a real memory footprint or a latency SLO, because a
noisy neighbour is indistinguishable from your own slowness.

**MIG is the one you cannot rehearse anywhere free**, not on Kaggle and not on
Colab. Read the docs, be able to describe the isolation model, and say plainly in
an interview that you have reasoned about it rather than run it.

### Resetting

`make gpu-kind-timeslice` applies a superset patch
(`device-plugin-timeslice-patch.yaml`). To go back to one real GPU:

```bash
kubectl patch ds -n kube-system nvidia-device-plugin-daemonset --type=strategic \
  --patch-file lab/gpu-kind/device-plugin-patch.yaml
```

The only difference between the two patches is `CONFIG_FILE=/config/any` and the
ConfigMap mount. Without `CONFIG_FILE` the ConfigMap exists and is simply never
read, and allocatable silently stays at 1, which is a quiet way to think you have
enabled sharing when you have not.

## What this rung can and cannot prove

**Can:** that the real device plugin advertises a real GPU, that a pod requesting `nvidia.com/gpu` gets one, taints and tolerations, `resources.limits`, Pending triage, and **time-slicing including its memory failure mode**, verified above.

**Cannot:** anything needing more than one GPU or more than 2 GB of VRAM, MIG (Ampere and later only), or a full DCGM field set. Those go to `make kaggle-probe` or a real T4.

## Where it sits

| Rung | Command | Proves |
|---|---|---|
| 1 | `make karpenter-kwok` | NodePools, scheduling, consolidation |
| 2 | `make gpu-kind` | real device plugin, real GPU, real CUDA in a pod |
| 3 | `make kaggle-probe` | datacenter GPU, 16 GB, full DCGM field set |
| 4 | `make gpu-box` 💰 | the T4 itself, and everything above measured against it |

Rungs 1 to 3 are free. Do them until boring, then pay.
