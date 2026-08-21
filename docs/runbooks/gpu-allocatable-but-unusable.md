# Node advertises a GPU, pod schedules, container has no GPU

The worst shape a GPU failure takes, because every signal you would normally trust says everything is fine.

```
$ kubectl get node -o jsonpath='{.status.allocatable.nvidia\.com/gpu}'
1
$ kubectl get pod gpu-job
NAME      READY   STATUS    RESTARTS
gpu-job   1/1     Running   0
$ kubectl logs gpu-job
CUDA error: no CUDA-capable device is detected
```

Scheduler happy, node happy, pod Running. The GPU was never in the container.

## Symptoms

- `nvidia.com/gpu` allocatable is 1 or more and pods schedule against it
- inside the container: `nvidia-smi: not found`, `libcuda.so.1: cannot open shared object file`, or `no CUDA-capable device is detected`
- `ls /dev/nvidia*` inside the container returns No such file
- the **node** passes every check: `nvidia-smi` works on it, `/dev/nvidia*` present
- nothing has errored anywhere, so no alert fired

## Probable causes

1. **The container runtime is not injecting.** The commonest cause and the one that produces the exact symptom above. The device plugin publishes a *number* and hands kubelet device IDs; **layer 3, the runtime, does the injection**. If containerd has no nvidia runtime configured, the resource is advertised and nothing is mounted. Inside kind this is the default state, because the node's own GPU access comes from the *outer* docker runtime and the *inner* containerd knows nothing about it.
2. **`fake-gpu-operator` is installed.** It produces this state permanently and by design. Correct for rehearsing scheduling and dashboards, fatal if you thought it was real. If both it and the real plugin are running, they fight over the same resource name.
3. **A stale or broken CDI spec.** The runtime is configured but its spec points at paths that no longer exist. Usually errors at container creation rather than schedule, so you get a Pending or failed pod instead. See [cdi-spec-stale.md](cdi-spec-stale.md).
4. **The plugin is advertising a device the node cannot back**, e.g. time-slicing `replicas: 4` on one physical GPU. Four pods schedule, all four share one GPU, and the ones needing real VRAM fail on memory rather than on device presence.

## Diagnostics

Work top down here, unusually, because the symptom is a *disagreement between layers* rather than a broken layer:

```bash
# 1. what does k8s think it has?
kubectl get node <node> -o jsonpath='{.status.allocatable.nvidia\.com/gpu}{"\n"}'

# 2. can the NODE see a GPU? (if no, it is a layer 1/2 problem, not this one)
#    on kind:
docker exec <cluster>-control-plane nvidia-smi -L
#    on a real node: ssh in and run nvidia-smi

# 3. THE DECIDING TEST. does the runtime inject?
kubectl run gputest --rm -it --restart=Never \
  --image=nvidia/cuda:13.0.3-base-ubuntu24.04 \
  --overrides='{"spec":{"containers":[{"name":"c","image":"nvidia/cuda:13.0.3-base-ubuntu24.04","command":["sh","-c","ls /dev/nvidia* 2>&1; nvidia-smi -L 2>&1"],"resources":{"limits":{"nvidia.com/gpu":1}}}]}}'

# 4. is the runtime actually configured? grep the FILE and you will be misled:
#    nvidia-ctk writes a drop-in, and config.toml imports conf.d/*.toml
containerd config dump | grep default_runtime_name        # want: nvidia

# 5. which plugin is running? both is a bug
kubectl get pods -A | grep -Ei 'device-plugin|gpu-operator'
```

Step 3 is the whole runbook. If the node sees a GPU and the pod does not, it is layer 3.

## Fix

**Configure the runtime to inject.** On a normal node that means the container toolkit plus:

```bash
sudo nvidia-ctk runtime configure --runtime=containerd --set-as-default
sudo systemctl restart containerd
```

Inside kind, the toolkit has to be installed **in the node container**, because that is where the inner containerd lives. `make gpu-kind` does this; see [gpu-kind.md](../gpu-kind.md).

On EKS, use a **GPU AMI** and this is handled for you, which is the entire reason to use one. If you are hand-rolling nodes, you have inherited this problem.

**If `fake-gpu-operator` is installed and you wanted a real GPU**, uninstall it. Never run both.

## Prevention

**Never accept "allocatable" as proof.** It means one component published a number. Assert that a pod ran real CUDA:

```bash
kubectl logs <pod> | grep -q "GPU 0" || echo "advertised but not usable"
```

`make gpu-kind-test` does exactly this, and it is the reason the failure was caught rather than shipped. A smoke test asserting only `Ready` or `Scheduled` passes against a GPU that is not there.

**Know which layer owns what**, because the symptom never names the layer:

| Layer | Provides | Failure looks like |
|---|---|---|
| 1 kernel driver | `/dev/nvidia*` | node has no GPU at all |
| 2 userspace libs | `libcuda`, NVML | `nvidia-smi` fails on the node |
| 3 container runtime | **injection into containers** | **this runbook** |
| 4 device plugin | a number in `allocatable` | pod Pending forever |

Full map with measured numbers: [driver-stack.md](../driver-stack.md).
