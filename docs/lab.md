# The $0 kind lab

Three Docker containers, four fake GPUs, a real Prometheus. This is the daily driver: dashboards, alerts, Helm charts and chaos drills all get built here first, and paid cloud is reserved for the numbered GPU Days.

## Targets

| Target | Does |
|---|---|
| `make lab-up` | creates the cluster, installs fake-gpu-operator and kube-prometheus-stack, wires DCGM into Prometheus, prints GPU capacity per node |
| `make lab-test` | applies the smoke pod, waits for Ready, prints where it landed, deletes it |
| `make lab-down` | deletes the cluster and everything in it |

`lab-up` is re-runnable. It skips cluster creation when `aiops-lab` already exists, and both Helm releases are `upgrade -i`, so a second run reconciles rather than failing. `helm repo add` needs `--force-update` for the same reason: without it the second run dies on "repository already exists".

Expect 3 to 5 minutes cold, most of it pulling images.

## kind.yaml, the cluster

One control plane, two workers. Both workers carry `run.ai/simulated-gpu-node-pool=default`, which is the label fake-gpu-operator adopts. An unlabeled node advertises no `nvidia.com/gpu` and stays CPU-only, which is why the control plane prints `<none>`:

```
NAME                      GPU
aiops-lab-control-plane   <none>
aiops-lab-worker          2
aiops-lab-worker2         2
```

Two workers rather than one, because half the interesting scenarios need somewhere for a pod to go: scale-out, drain, cordon mid-workload, reschedule after a killed node.

kind runs each node as a Docker container, so the cluster is visible from outside Kubernetes:

```bash
docker ps --filter name=aiops-lab
```

Only the API server port is published to the host (`127.0.0.1:<random>->6443/tcp`). There are no `extraPortMappings`, which matters for Grafana below.

## fake-gpu-operator, the GPUs

Installs into the `gpu-operator` namespace:

| Workload | Kind | Job |
|---|---|---|
| `device-plugin` | DaemonSet on labeled workers | advertises `nvidia.com/gpu` to the kubelet, which is what makes the resource schedulable |
| `nvidia-dcgm-exporter` | DaemonSet on labeled workers | serves fake DCGM metrics on port 9400 |
| `status-updater` | Deployment | writes the `nvidia.com/gpu.*` node labels a real GPU Operator would |
| `topology-server` | Deployment | serves the node-pool topology, meaning GPU count and model per pool |
| `kwok-gpu-device-plugin` | Deployment | config-map controller for the kwok-simulated-node path |

The point of the labels is fidelity. Each worker ends up with:

```
nvidia.com/gpu.count=2   nvidia.com/gpu.product=Tesla-K80
nvidia.com/gpu.memory=11441   nvidia.com/gpu.present=true
nvidia.com/mig.strategy=mixed   run.ai/fake.gpu=true
```

Node selectors and dashboard queries keyed on `nvidia.com/gpu.product` therefore run unchanged against real hardware on GPU Day. That is the whole reason to prefer this over hand-faking a resource.

```bash
kubectl get pods -n gpu-operator -o wide
kubectl get nodes -o custom-columns=NAME:.metadata.name,GPU:.status.capacity.'nvidia\.com/gpu'
```

## dcgm-servicemonitor.yaml, wiring the halves together

kube-prometheus-stack installs Prometheus, Alertmanager, Grafana, node-exporter and kube-state-metrics, but it does not know the GPU exporter exists. Without this ServiceMonitor the lab looks healthy and Prometheus never scrapes a single GPU metric.

Two things it has to get right:

- `labels: {release: kps}`. Prometheus is deployed with `serviceMonitorSelector: {matchLabels: {release: kps}}`, so an unlabeled ServiceMonitor is inert.
- `port: gpu-metrics`. That is the port's *name* on the service, not `metrics` and not `9400`. A wrong name matches nothing and fails silently.

It lives in `gpu-operator` next to the exporter. Prometheus's `serviceMonitorNamespaceSelector` is `{}`, meaning all namespaces, so no `namespaceSelector` is needed.

Confirm the scrape rather than assuming it:

```bash
kubectl port-forward -n monitoring svc/kps-kube-prometheus-stack-prometheus 9090:9090
# then: http://localhost:9090/targets, or
curl -s 'http://localhost:9090/api/v1/query?query=DCGM_FI_DEV_GPU_UTIL' | jq '.data.result | length'
```

4 series is correct: 2 fake GPUs times 2 workers.

### Known gap: no Xid errors

The fake exporter emits exactly three DCGM metrics:

```
DCGM_FI_DEV_FB_FREE   DCGM_FI_DEV_FB_USED   DCGM_FI_DEV_GPU_UTIL
```

No `DCGM_FI_DEV_XID_ERRORS`, no temperature, power or SM clocks. Utilization and framebuffer dashboards can be built here in full; Xid alerting cannot be exercised against live data. Either unit-test that rule with `promtool test rules`, which needs no running exporter, or defer it to GPU Day #1 against real DCGM.

## gpu-smoke.yaml, the acceptance test

The exit criterion is not "it installed", it is "a GPU pod schedules". `make lab-test` applies a busybox pod requesting `nvidia.com/gpu: 1`, waits for Ready, and prints the node it landed on:

```
pod/gpu-smoke condition met
scheduled on aiops-lab-worker
```

If that pod goes Running, the device plugin, the node labels and the scheduler all agree, and Weeks 2, 3, 4, 8, 11, 12, 17 and 19 have somewhere to run. If it sits Pending, the resource is not being advertised: check the `device-plugin` DaemonSet and the node label before anything else.

The pod is `restartPolicy: Never` and sleeps 30s, so `lab-test` deletes before it applies. Re-applying over a completed pod fails on immutable fields.

## Viewing things

```bash
# raw DCGM output, straight from the exporter
kubectl run dcgm -n gpu-operator --rm -i --restart=Never --image=busybox:1.37 \
  --command -- wget -qO- http://nvidia-dcgm-exporter:9400/metrics

# Prometheus
kubectl port-forward -n monitoring svc/kps-kube-prometheus-stack-prometheus 9090:9090

# Grafana at http://localhost:3000, user admin
kubectl port-forward -n monitoring svc/kps-grafana 3000:80
kubectl get secret -n monitoring kps-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

`lab-up` sets `grafana.service.type=NodePort`, but kind publishes no NodePort range to the host, so that node port is unreachable from the browser. Port-forward is the working path. To make the NodePort real instead, add `extraPortMappings` to `kind.yaml` and recreate the cluster.

## Teardown

```bash
make lab-down
```

Nothing here bills, so teardown is about laptop RAM, not money. The cloud teardown discipline lives in [aws-budget.md](aws-budget.md).
