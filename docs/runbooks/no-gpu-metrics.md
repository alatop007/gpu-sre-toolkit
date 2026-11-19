# No GPU metrics in Prometheus

The lab looks completely healthy in this failure. Cluster up, pods Running, `lab-test` green, and Prometheus has never scraped a GPU. Nothing errors, so nothing tells you.

## Symptoms

- `DCGM_FI_DEV_GPU_UTIL` returns zero series
- No `dcgm-exporter` entry at <http://localhost:9090/targets>
- Grafana GPU panels render axes and no data
- The exporter itself serves metrics fine when curled directly

## Probable causes

1. **Scrape hasn't converged yet.** After a rebuild, Prometheus has to reload the ServiceMonitor, discover endpoints, and complete a 15s scrape. Zero series for the first 2 to 3 minutes after `lab-up` returns is normal, not a fault. Check this before changing anything. `make dashboard-check` refuses to answer in that window for exactly this reason.
2. **ServiceMonitor missing `release: kps`.** Prometheus is deployed with `serviceMonitorSelector: {matchLabels: {release: kps}}`. Without that label the object is inert. It exists, `kubectl get servicemonitor` lists it, and Prometheus ignores it entirely.
3. **Wrong port name.** `endpoints[].port` is the *name* of the service port, `gpu-metrics`. Not `metrics`, not `9400`. A wrong name matches nothing and logs nothing.
4. **Selector doesn't match the service.** The chart labels the service `app: nvidia-dcgm-exporter`.
5. **Exporter not running**, or running on nodes that have no GPUs.

Causes 2 and 3 are the interesting ones because both fail silently. Kubernetes accepts the object either way; there is no validation that a ServiceMonitor points at anything real.

On a real cluster with the NVIDIA GPU Operator, three more. All measured on a T4, 2026-08-26, and all silent:

6. **The operator's own ServiceMonitor has no release label.** It ships `additionalLabels: {}`, so kube-prometheus-stack ignores it. Cause 2 again, from the other direction: this time the object is not yours to edit. `--set dcgmExporter.serviceMonitor.additionalLabels.release=kps`.
7. **The metric is not in the exporter's field list.** Some series exist and the one you want does not. A stock install returned 4 of the 8 metrics this repo's rules and dashboard use. Double-bit ECC and both throttle counters are commented out of the default list. `lab/eks/dcgm-metrics.yaml` plus `--set dcgmExporter.config.name=dcgm-metrics`.
8. **The metric has nothing to report yet.** `DCGM_FI_DEV_XID_ERRORS` is in the default list and still returns zero series on a healthy card, because the exporter drops blank values. No configuration changes that. See [xid-triage.md](xid-triage.md).

And one waiting upstream: **the exporter renamed its metrics.** dcgm-exporter 4.9.0 (2026-11-06) renames seven of those eight and changes their units. After a GPU Operator upgrade that picks it up, every query here returns nothing and every rule stays green. Check the exporter's version before anything else if metrics vanish after an upgrade.

## Diagnostics

```bash
# 0. is it just too early? re-check after a minute before touching anything
curl -s 'http://localhost:9090/api/v1/query?query=DCGM_FI_DEV_GPU_UTIL' \
  | jq '.data.result | length'

# 1. does the ServiceMonitor carry the release label?
kubectl get servicemonitor -n gpu-operator dcgm-exporter -o jsonpath='{.metadata.labels}'; echo

# 2. what port name does the service actually expose?
kubectl get svc -n gpu-operator nvidia-dcgm-exporter \
  -o jsonpath='{.spec.ports[*].name}{"\n"}{.metadata.labels}'; echo

# 3. does the selector resolve to endpoints?
kubectl get endpoints -n gpu-operator nvidia-dcgm-exporter

# 4. is the exporter serving at all, independent of Prometheus?
kubectl run dcgm-probe -n gpu-operator --rm -i --restart=Never --image=busybox:1.37 \
  --command -- wget -qO- http://nvidia-dcgm-exporter:9400/metrics | head -20

# 5. what does Prometheus think it is scraping?
curl -s http://localhost:9090/api/v1/targets \
  | jq -r '.data.activeTargets[] | "\(.labels.job)\t\(.health)\t\(.lastError)"'
```

Healthy end state is four series, two simulated GPUs on each of two workers:

```
series: 4 | model: Tesla-T4
```

If step 4 returns metrics and step 5 has no dcgm job, the exporter is fine and the wiring is wrong. That splits the problem in half in one command.

When the target is up and only *some* metrics are missing, stop looking at the wiring. Ask the exporter what it emits and compare with what you reference:

```bash
# 6. which metrics does the exporter actually emit? (causes 7 and 8)
kubectl run dcgm-probe -n gpu-operator --rm -i --restart=Never --image=busybox:1.37 \
  --command -- wget -qO- http://nvidia-dcgm-exporter:9400/metrics \
  | grep -oE '^DCGM_[A-Z0-9_]+' | sort -u

# 7. and which of the ones the rules and dashboard reference have data?
make dashboard-check          # PROM_URL=... to point it at another Prometheus

# 8. which exporter version is this? the metric names depend on it
kubectl get ds -n gpu-operator nvidia-dcgm-exporter \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

## Fix

**Too early.** Wait. Poll rather than guess:

```bash
until [ "$(curl -s 'http://localhost:9090/api/v1/query?query=DCGM_FI_DEV_GPU_UTIL' \
  | jq '.data.result | length')" = "4" ]; do sleep 5; done; echo converged
```

**Missing release label or wrong port name.** Both live in `lab/manifests/dcgm-servicemonitor.yaml`. Fix and re-apply; Prometheus picks it up within a scrape interval:

```bash
kubectl apply -f lab/manifests/dcgm-servicemonitor.yaml
```

**Selector mismatch.** Match `spec.selector.matchLabels` to whatever step 2 printed. The chart's labels can move between versions, which is one reason the chart is pinned.

**Exporter not running.** Treat it as a scheduling problem and use [gpu-pod-pending.md](gpu-pod-pending.md). The exporter is a DaemonSet on the same labeled workers, so it fails for the same reasons the smoke pod does.

## When this failure is silent, which is most of the time

Measured in the Week 4 chaos drill (`docs/chaos-findings.md`): deleting the
dcgm-exporter DaemonSet left all six GPU alert rules loaded, `health=ok` and
evaluating against zero data, with **nothing firing**.

```
GPUXidError           state=inactive  health=ok
GPUThermalThrottling  state=inactive  health=ok
...
DCGM series available: 0
firing alerts, GPU-related: 0
```

Every rule was a statement about a metric that exists. None said the metric *must*.
So the symptom at the top of this runbook, empty panels, is the lucky version: someone
looked. The unlucky version is nobody looking and the alerting reporting itself green.

Two rules now cover it, in `lab/monitoring/gpu-alerts.yaml` under `gpu.meta`, and they
are two rather than one for a reason:

| expression | targets gone | fires? |
|---|---|---|
| `up{job="nvidia-dcgm-exporter"} == 0` | EMPTY | no |
| `sum(up{job="nvidia-dcgm-exporter"}) == 0` | EMPTY | no |
| `absent(up{job="nvidia-dcgm-exporter"})` | `1` | **yes** |

**An empty vector is not zero.** `sum()` over no series returns no series, so the rule
most people write for "the exporter is down" is inert in exactly the case it was
written for. `DCGMExporterDown` (`up == 0`, `for: 15m`) catches a registered target
that fails to scrape; `GPUMonitoringBlind` (`absent(up)`, `for: 10m`) catches targets
that no longer exist at all.

If you are debugging missing metrics and neither rule fired, check that they loaded:

```bash
curl -s localhost:9090/api/v1/rules | jq -r '.data.groups[]|select(.name=="gpu.meta").rules[]|"\(.name) \(.state)"'
```

## Prevention

- Alert on the absence of the exporter, not only on what it reports. Six healthy rules
  over no data is the failure this runbook exists for, and it looks like health.
- Assert the series count, don't eyeball a dashboard. Four is the number. An empty panel and a broken panel look identical.
- Keep the chart pinned. `KPS_VERSION` and `FGO_VERSION` are in the Makefile precisely because this wiring depends on names the charts choose.
- When you add another exporter, copy `release: kps` along with it. It is the single most common reason a ServiceMonitor does nothing.
- Remember what the lab cannot show you. The fake exporter emits three metrics: `DCGM_FI_DEV_FB_FREE`, `DCGM_FI_DEV_FB_USED`, `DCGM_FI_DEV_GPU_UTIL`. There is no `DCGM_FI_DEV_XID_ERRORS`, no temperature, no power. An Xid alert rule cannot be exercised here; unit-test it with `promtool test rules`, which needs no exporter at all.
- Do not assume real hardware fills the gaps. The expectation was 8 of 8 on a T4 and the measurement was 4 of 8. Run `make dashboard-check` on every new cluster and after every operator upgrade, and treat its number as the alert coverage, not the count of rules loaded.
- Pin the GPU Operator chart. Its exporter decides the metric names, and the names changed in 4.9.0.
