# GPU pod stays Pending

The single most useful failure in the lab, because it is the same symptom you get on real hardware for four different reasons. Learn the triage order here where it costs nothing.

## Symptoms

- `make lab-test` fails at `kubectl wait` after 90s
- `kubectl get pod gpu-smoke` shows `Pending`, no restarts, no logs
- `kubectl describe pod` ends with `0/3 nodes are available: 3 Insufficient nvidia.com/gpu`
- `make lab-up`'s final table prints `<none>` under GPU for every node

## Probable causes

In the order worth checking, most common first:

1. **Worker nodes are missing the pool label.** `run.ai/simulated-gpu-node-pool=default` is what fake-gpu-operator adopts. Unlabeled nodes advertise no `nvidia.com/gpu` and stay CPU-only. The control-plane node is unlabeled on purpose and correctly shows `<none>`.
2. **The pool name doesn't exist in the topology.** The label value has to match a key under `topology.nodePools`. `lab/fgo-values.yaml` defines exactly one, `default`. A typo produces a labeled node with no capacity.
3. **The device plugin isn't running.** It is what advertises the resource to the kubelet. No plugin, no capacity, regardless of labels.
4. **Capacity exists but is fully allocated.** Two GPUs per worker, four total. A previous test pod that never terminated is still holding one.
5. **The request is in the wrong place.** Extended resources like `nvidia.com/gpu` must appear under `limits`. A `requests`-only spec is silently not a GPU request.

On real hardware add two more.

6. **A `nvidia.com/gpu` taint with no matching toleration.** The lab's nodes are untainted, which is why `lab/manifests/gpu-smoke.yaml` carries no toleration. Worth remembering before you copy that manifest to EKS; `lab/eks/gpu-smoke.yaml` has it.
7. **A `nodeSelector` on the product label, with time-slicing on.** The GPU Operator renames `nvidia.com/gpu.product` to `Tesla-T4-SHARED` when sharing is enabled (measured 2026-08-26). A selector on `Tesla-T4` stops matching and the event says only that no node matched. The kind lab cannot show this: its hand-patched plugin leaves the label alone.

## Diagnostics

Walk the chain from the bottom. Each command answers exactly one question.

```bash
# 1. does the scheduler see any capacity at all?
kubectl get nodes -o custom-columns=NAME:.metadata.name,GPU:.status.capacity.'nvidia\.com/gpu'

# 2. are the workers labeled?
kubectl get nodes -L run.ai/simulated-gpu-node-pool

# 3. is the plugin running on them?
kubectl get pods -n gpu-operator -o wide

# 4. what does the scheduler actually say?
kubectl describe pod gpu-smoke | sed -n '/Events/,$p'

# 5. who is holding the GPUs?
kubectl get pods -A -o json \
  | jq -r '.items[] | select(.spec.containers[].resources.limits."nvidia.com/gpu")
           | "\(.metadata.namespace)/\(.metadata.name) \(.status.phase)"'
```

Healthy output from 1 and 2:

```
NAME                      GPU
aiops-lab-control-plane   <none>
aiops-lab-worker          2
aiops-lab-worker2         2
```

If step 1 shows capacity and the pod is still Pending, it is not a GPU problem. Read the events in step 4 for the real reason.

## Fix

**Missing label.** Labels come from `lab/kind.yaml` at join time, so the durable fix is a rebuild:

```bash
make lab-down && make lab-up
```

To confirm the diagnosis first without a 4-minute rebuild, label a node by hand and watch capacity appear within about 30s:

```bash
kubectl label node aiops-lab-worker run.ai/simulated-gpu-node-pool=default
```

That is a test, not a fix. It disappears on the next rebuild, which is exactly why the label belongs in `lab/kind.yaml`.

**Pool name mismatch.** Reconcile the two files. The value in `lab/kind.yaml` must be a key under `topology.nodePools` in `lab/fgo-values.yaml`. Then:

```bash
helm upgrade -i gpu-operator fake-gpu-operator/fake-gpu-operator \
  --version 0.0.59 -f lab/fgo-values.yaml -n gpu-operator --wait
```

**Plugin not running.** Read why before restarting it:

```bash
kubectl -n gpu-operator describe pod -l app=device-plugin | sed -n '/Events/,$p'
kubectl -n gpu-operator rollout restart ds device-plugin
```

`ImagePullBackOff` here means the staging registry is unreachable, not that anything is misconfigured.

**GPUs held by a stuck pod.** `gpu-smoke` is `restartPolicy: Never` and completes after 30s, so a leftover Completed pod still occupies its slot until deleted. `lab-test` deletes before it applies for this reason.

```bash
kubectl delete pod gpu-smoke --ignore-not-found
```

**Request under `requests`.** Move it to `limits`. Kubernetes does not treat extended resources as requestable-only, and there is no warning.

## When Karpenter is involved, read its events specifically

Measured 2026-08-21 on the kwok rung. Four different causes, and `default-scheduler` describes them almost identically. The Karpenter event is the one that names the cause:

| Actual cause | `default-scheduler` | `karpenter` |
|---|---|---|
| NodePool `limits` exhausted | `Insufficient cpu` **and** `untolerated taint(s)` | `all available instance types exceed limits for nodepool` |
| Missing toleration | `untolerated taint(s)` | `did not tolerate taint (taint=...)` |
| Request exceeds every instance type | `Insufficient cpu` | `no instance type has enough resources` + full requirements |

**The first row is the trap.** A NodePool limit is reported by the scheduler as insufficient capacity *and* an untolerated taint. Both are wrong. Fix the toleration and nothing changes, because tolerations were never the problem.

```bash
kubectl describe pod <pod> | sed -n '/Events:/,$p'    # read every event, not the first
kubectl get nodepool <np> -o jsonpath='{.spec.limits} {.status.resources}{"\n"}'
kubectl logs -n kube-system deploy/karpenter --tail=50   # kube-system on both EKS and kwok here
```

**Zero NodeClaims is not necessarily a stuck Karpenter.** If the pod could not use the node, Karpenter correctly declines to create one. Check whether a node would actually have helped before assuming the controller is broken.

**And one NodeClaim is not necessarily progress.** That decline is what kwok does. On real EKS the missing-toleration drill produced `Nominated: Pod should schedule on nodeclaim/...` and launched a **real `g4dn.xlarge`** the pod could never use (2026-08-22, [karpenter-kwok.md](../karpenter-kwok.md)). A Pending GPU pod next to a freshly launched, empty GPU node is this bug, and the node is on the bill while you read events.

## Prevention

- `make lab-test` is the gate. Run it after every `lab-up`, before building anything on top. Its exit criterion is deliberately "a GPU pod schedules", not "helm reported success".
- Keep the node label in `lab/kind.yaml`, never applied by hand. A hand-labeled cluster works until the next rebuild and then fails in a way that looks unrelated.
- Change the pool name in one place and you have to change it in the other. Grep for it: `grep -r simulated-gpu-node-pool .`
- On EKS, add the toleration check to this list. The lab cannot teach you that one because its nodes are untainted.
- Select GPU nodes on something sharing does not rewrite. `nvidia.com/gpu.present=true` or your own NodePool label survives time-slicing; `nvidia.com/gpu.product` does not.
