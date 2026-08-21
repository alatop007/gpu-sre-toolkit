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

## What this rung can and cannot prove

**Can:** that the real device plugin advertises a real GPU, that a pod requesting `nvidia.com/gpu` gets one, taints and tolerations, `resources.limits`, Pending triage, and time-slicing (a device-plugin ConfigMap, so it needs no datacenter card).

**Cannot:** anything needing more than one GPU or more than 2 GB of VRAM, MIG (Ampere and later only), or a full DCGM field set. Those go to `make kaggle-probe` or a real T4.

## Where it sits

| Rung | Command | Proves |
|---|---|---|
| 1 | `make karpenter-kwok` | NodePools, scheduling, consolidation |
| 2 | `make gpu-kind` | real device plugin, real GPU, real CUDA in a pod |
| 3 | `make kaggle-probe` | datacenter GPU, 16 GB, full DCGM field set |
| 4 | `make gpu-box` 💰 | the T4 itself, and everything above measured against it |

Rungs 1 to 3 are free. Do them until boring, then pay.
