# The $0 kind lab

Three Docker containers, four fake GPUs, a real Prometheus. This is the daily driver: dashboards, alerts, Helm charts and chaos drills all get built here first, and paid cloud is reserved for the numbered GPU Days.

## Targets

| Target | Does |
|---|---|
| `make lab-up` | creates the cluster, installs fake-gpu-operator and kube-prometheus-stack, wires DCGM into Prometheus, prints GPU capacity per node |
| `make lab-test` | applies the smoke pod, waits for Ready, prints where it landed, deletes it |
| `make lab-down` | deletes the cluster and everything in it |

`lab-up` is re-runnable. It skips cluster creation when `aiops-lab` already exists, and both Helm releases are `upgrade -i`, so a second run reconciles rather than failing. `helm repo add` needs `--force-update` for the same reason: without it the second run dies on "repository already exists".

Both charts are pinned via `FGO_VERSION` and `KPS_VERSION` at the top of the Makefile. This doc asserts specifics that a chart bump can quietly invalidate: the service port is named `gpu-metrics`, Prometheus selects on `release: kps`, the fake exporter emits exactly three metrics. Unpinned, `lab-up` reconciles into a different lab every time upstream cuts a release, and the failure surfaces as a dashboard that silently stopped having data.

Expect 3 to 5 minutes cold, most of it pulling images.

## lab/kind.yaml, the cluster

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

Besides the API server (`127.0.0.1:<random>->6443/tcp`), the control-plane node publishes two `extraPortMappings`: container `30300` → host `3000` for Grafana and `30090` → `9090` for Prometheus. A NodePort is otherwise invisible from the host, so without these the `grafana.service.type=NodePort` that `lab-up` sets would be inert config and port-forward the only way in.

`extraPortMappings` are read at create time only. Change them and the cluster has to be rebuilt: `make lab-down && make lab-up`.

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
nvidia.com/gpu.count=2   nvidia.com/gpu.product=Tesla-T4
nvidia.com/gpu.memory=15360   nvidia.com/gpu.present=true
nvidia.com/mig.strategy=mixed   run.ai/fake.gpu=true
```

Node selectors and dashboard queries keyed on `nvidia.com/gpu.product` therefore run unchanged against real hardware on GPU Day. That is the whole reason to prefer this over hand-faking a resource.

The card is not the chart default. `lab/fgo-values.yaml` overrides the topology from the shipped Tesla-K80 / 11441 MiB to a T4 at 15360 MiB, which is the card Kaggle's notebooks offer free and the one a `g4dn.xlarge` carries on GPU Day #1. **Confirmed on real hardware 2026-08-20**: a `g4dn.xlarge` reported `Tesla T4, 7.5, 15360 MiB`, matching this file exactly, so selectors and VRAM sums rehearsed here transfer unchanged. Two per worker matches a Kaggle box exactly. Left at the default, every `gpu.product` selector and every VRAM sum rehearsed here would be tuned against a card the roadmap never touches, and the claim in the paragraph above would be false.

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
# http://localhost:9090/targets, or
curl -s 'http://localhost:9090/api/v1/query?query=DCGM_FI_DEV_GPU_UTIL' | jq '.data.result | length'
```

4 series is correct: 2 fake GPUs times 2 workers.

### Known gap: no Xid errors

The fake exporter emits exactly three DCGM metrics:

```
DCGM_FI_DEV_FB_FREE   DCGM_FI_DEV_FB_USED   DCGM_FI_DEV_GPU_UTIL
```

No `DCGM_FI_DEV_XID_ERRORS`, no temperature, power or SM clocks. Utilization and framebuffer dashboards can be built here in full; Xid alerting cannot be exercised against live data. Unit-test that rule with `promtool test rules`, which needs no running exporter. Waiting for real hardware does not help: a healthy T4 exports no Xid series either.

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

# Grafana admin password
kubectl get secret -n monitoring kps-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

Prometheus is at <http://localhost:9090> and Grafana at <http://localhost:3000> (user `admin`), straight from the browser, no port-forward needed. Both are NodePort services pinned to fixed ports, `30090` and `30300`, published to the host by `lab/kind.yaml`. Pinning matters: left to allocate, Kubernetes picks a random port from the 30000–32767 range and the mapping stops lining up on the next `helm upgrade`.

Port-forward still works if a host port is already taken:

```bash
kubectl port-forward -n monitoring svc/kps-kube-prometheus-stack-prometheus 9090:9090
kubectl port-forward -n monitoring svc/kps-grafana 3000:80
```

## Teardown

```bash
make lab-down
```

Nothing here bills, so teardown is about laptop RAM, not money. The cloud teardown discipline lives in [cloud.md](cloud.md).

## Dashboards and alerts on fake metrics

```bash
make lab-up
kubectl apply -f lab/monitoring/gpu-alerts.yaml
make dashboard-check
```

`lab/monitoring/gpu-dashboard.json` is deliberately lean: utilisation, framebuffer,
a derived memory-pressure panel, and an idle-GPU count that matches the
`GPUZombie` alert. Below a divider sit the panels that need real hardware, kept
visible on purpose rather than deleted.

### The number that matters here

```
3 with data, 5 with none, in this environment
```

Measured on the kind lab. Only `DCGM_FI_DEV_GPU_UTIL`, `FB_USED` and `FB_FREE`
exist. Temperature, Xid, ECC and both throttle counters return **zero series**.

So **five of the six GPU alert rules are inert on kind.** Not broken, not
misconfigured. Inert. And this is the failure worth internalising:

- a **panel** on a missing metric draws empty axes, which is indistinguishable
  from a healthy GPU reading zero
- an **alert** on a missing metric never fires, which is indistinguishable from a
  rule with nothing to report

Neither appears as an error anywhere in Grafana, Prometheus or Alertmanager. You
would find out during the incident the rule was written for.

`make dashboard-check` is the answer: it reads every `DCGM_FI_*` identifier out of
both the dashboard and the rules, queries Prometheus for each, and prints which
have data. **Run it against a real cluster too.** Anything still reading NO DATA
there is a rule you believe you have and do not.

That was done on 2026-08-26, and the answer was not the 8 of 8 this doc assumed:

| Environment | Metrics with data | Rules able to fire, of the 6 that read DCGM |
|---|---|---|
| kind, fake exporter | 3 of 8 | 1 of 6 |
| real T4, stock GPU Operator | 4 of 8 | 2 of 6 |
| real T4, with `lab/eks/dcgm-metrics.yaml` | 7 of 8 | 6 of 6, Xid by construction only |

Real hardware bought one metric. The rest took a ConfigMap, and the eighth, Xid,
exports nothing until a fault happens. Details in [cloud.md](cloud.md).

### Proving the path actually works

Rules loaded, but loaded is not firing and firing is not delivered. The lab can
prove all three, because `GPUZombie`'s expression is the one metric that exists:

```
[80s] state=firing
GPUZombieFireDrill  status=active   (x4, one per fake GPU)
```

A short-window copy of `GPUZombie` reached `firing` in Prometheus after 80s and
arrived in Alertmanager, four times, once per simulated GPU. That is the whole
chain verified: `PrometheusRule` picked up via the `release: kps` label, evaluated,
routed, received.

Two details worth keeping. The **`release: kps` label is load-bearing**: without it
the rule object exists, `kubectl get prometheusrule` lists it, and Prometheus
ignores it entirely. And rules sit in state `unknown` for the first evaluation
cycle, which is not a fault, just not enough samples yet.
