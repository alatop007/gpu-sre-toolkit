# `make lab-up` won't come up

## Symptoms

- `missing dependency: kind` (or docker, kubectl, helm) and an immediate exit
- `failed to create cluster: node(s) already exist for a cluster with the name "aiops-lab"`
- `Error response from daemon: ports are not available: exposing port TCP 0.0.0.0:3000`
- Hangs at `Waiting ≤ 1m30s for control-plane = Ready ⏳`, then fails
- Helm exits with `context deadline exceeded` after the 10m timeout
- `kubectl` answers `The connection to the server localhost:8080 was refused`

## Probable causes

| Symptom | Cause |
|---|---|
| missing dependency | binary not installed, or not on the PATH the Makefile sees |
| nodes already exist | a previous cluster survived; `lab-up`'s guard only matches the exact name |
| ports not available | something already holds host 3000 or 9090, usually a dev server or a previous Grafana |
| control-plane never Ready | Docker starved of memory/disk, or the node image is still pulling |
| helm deadline exceeded | image pulls from `gcr.io/run-ai-staging` are slow or blocked |
| connection refused on :8080 | no kubeconfig context. Normal after `make lab-down`; kubectl falls back to a legacy default |

That last one is worth internalising. `localhost:8080` is not a service you run. It is kubectl telling you it has no current context at all, and it reads like a network problem.

## Diagnostics

```bash
for b in docker kind kubectl helm; do printf '%-8s ' $b; command -v $b || echo MISSING; done
docker info >/dev/null 2>&1 && echo "docker ok" || echo "docker not running"

kind get clusters
kubectl config current-context

# what is holding the host ports
ss -ltnp | grep -E ':3000|:9090'

# space and memory, kind needs both, and fails obscurely without them
docker system df
free -h
```

If the cluster exists but is unhealthy, look at the node containers directly. kind nodes are just containers:

```bash
docker ps -a --filter name=aiops-lab --format '{{.Names}}\t{{.Status}}'
docker logs aiops-lab-control-plane 2>&1 | tail -40
```

## Fix

**Missing binary.** Install it, then re-run. `lab-up` checks all four before touching anything, so you get one clean error instead of a half-built cluster.

**Stale cluster.** Delete and rebuild:

```bash
kind delete cluster --name aiops-lab
make lab-up
```

**Port conflict.** Free the port, or change the mapping. Changing it means editing both halves: `extraPortMappings` in `lab/kind.yaml` and the matching `--set ...nodePort=` in `lab-up`. They have to agree or the service becomes unreachable. `extraPortMappings` are read at create time only, so:

```bash
make lab-down && make lab-up
```

**Docker starved.** Reclaim and retry:

```bash
docker system prune -f
```

kind needs a few GB free. A full disk shows up as a control plane that never goes Ready, with nothing useful in the kind output.

**Slow pulls.** Re-run `make lab-up`. It is idempotent: cluster creation is skipped when the cluster exists, and both Helm releases are `upgrade -i`, so a second run resumes rather than starting over.

**No kubeconfig context.** If the cluster exists:

```bash
kubectl config use-context kind-aiops-lab
```

If it doesn't, there is nothing to point at. That is the expected state after `make lab-down`.

## Prevention

- Let `lab-up` do the dependency check. It exists so a missing binary fails in one second instead of halfway through a Helm install.
- Treat `lab-down` / `lab-up` as the fix for anything structural. The lab holds no state worth protecting, which is the point of it being free.
- Keep host ports 3000 and 9090 clear, or move them once and update both files together.
- Don't add `--wait` timeouts longer than 10m to paper over slow pulls. A pull that slow is usually a broken registry route, and the long timeout just delays finding out.
