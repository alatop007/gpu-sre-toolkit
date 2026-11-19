# Chaos findings

Three drills against the GPU stack, run 2026-08-24. Everything here is measured on
this laptop: `make gpu-kind` for the real-GPU cases (MX450, one card, single node)
and `make lab-up` for the metrics and multi-node cases (fake-gpu-operator, two
workers, 2 simulated GPUs each). Cost $0.

The point of a drill is not to confirm that Kubernetes works. It is to find the
place where something is broken and nothing says so. Two of the three found one.

## Summary

| Drill | What broke | What noticed | Time to notice |
|---|---|---|---|
| Kill the device plugin pod | nothing, DaemonSet healed | nothing needed to | 6 to 12s to heal |
| Hold the device plugin down | new GPU pods cannot schedule | the scheduler, clearly | ~20s to allocatable=0 |
| Hold dcgm-exporter down | **every GPU alert went blind** | **nothing at all** | never, before this week |
| Cordon a GPU node | nothing running, new pods blocked | the scheduler, clearly | immediate |
| Drain a GPU node | workload moved or died | drain itself | 31 to 33s |

## Drill 1: the device plugin

### Killing the pod is a non-event

`kubectl delete pod -n kube-system -l name=nvidia-device-plugin-ds` with a pod
holding the GPU:

```
[ 6s] allocatable=1  gpu-hold=Running  plugin=Terminating
[12s] allocatable=1  gpu-hold=Running  plugin=Running
```

`allocatable` never dropped. The running pod kept its GPU and `nvidia-smi -L`
inside it still worked throughout. A DaemonSet heals faster than the kubelet
withdraws the resource, so the honest conclusion is that this drill cannot show
the failure mode. It has to be held down.

### Holding it down separates capacity from allocatable

Delete the DaemonSet so nothing rescues it:

```
[10s] capacity=1  allocatable=1  gpu-hold=Running
[20s] capacity=1  allocatable=0  gpu-hold=Running
[80s] capacity=1  allocatable=0  gpu-hold=Running
```

**`capacity` stayed 1 for the entire outage.** It is a static advertisement written
when the plugin last registered, and it does not decay. `allocatable` is the live
number and went to 0 in about 20 seconds. Anything reading `capacity` to decide
whether a fleet has GPUs will be wrong for as long as the plugin is down.

The pod already holding the GPU was untouched. The device was injected into its
namespace at container start and the plugin is not in the data path afterwards, so
killing the plugin cannot take a GPU away from a running container. New pods get:

```
0/1 nodes are available: 1 Insufficient nvidia.com/gpu.
```

Restoring the DaemonSet brought `allocatable` back in 10s.

### allocatable is not availability

This one was an accident and is the most useful thing in the drill. After recovery,
`allocatable=1` while the new pod stayed `Pending` for 111s. Nothing was broken:
`gpu-hold` still owned the only GPU.

```
allocatable:       1
requested by pods: 1
free = allocatable - requested = 0
```

`allocatable` is what the node advertises, not what is left. Reading it as free
capacity is the GPU version of reading total RAM as available RAM. `kubectl describe
node` under `Allocated resources` is the number that answers "can anything schedule
here". The newcomer went `Running` 35s after the holder was deleted.

## Drill 2: dcgm-exporter, and the alerts that were never going to fire

### The finding

Delete the dcgm-exporter DaemonSet and the entire GPU alerting stack goes quiet
while reporting itself healthy:

```
GPUZombie             state=pending   health=ok
GPUXidError           state=inactive  health=ok
GPUUncorrectableECC   state=inactive  health=ok
GPUHot                state=inactive  health=ok
GPUThermalThrottling  state=inactive  health=ok
GPUPowerThrottling    state=inactive  health=ok

DCGM series available to them: 0
exporter pods:                 0
firing alerts, GPU-related:    0
```

Six rules, loaded, `health=ok`, evaluating on schedule, against nothing. Every rule
was a statement about a metric that exists. Not one of them said the metric *must*
exist. The fleet was completely unobservable and the monitoring looked green,
which is worse than having no alerts at all: no alerts is a known gap, this is a
false assurance.

`GPUZombie` showing `pending` is not a rescue. It was matching stale samples still
inside its 30m lookback. Once those aged out it had no series either.

Killing only the pods is not enough to see this. `sum(up)` dipped for a single
scrape window and recovered in about 40s, which no sane `for:` clause would catch.

### The obvious fix is also broken

With the DaemonSet deleted, measured directly against Prometheus:

| expression | result | fires? |
|---|---|---|
| `up{job="nvidia-dcgm-exporter"} == 0` | EMPTY | no |
| `sum(up{job="nvidia-dcgm-exporter"}) == 0` | EMPTY | no |
| `count(up{job="nvidia-dcgm-exporter"} == 1)` | EMPTY | no |
| `absent(up{job="nvidia-dcgm-exporter"})` | `1` | **yes** |

When the targets are gone there is no `up` series to compare against, and **an empty
vector is not zero**. `sum()` over no series returns no series, not 0. So the rule
most people write for "the exporter is down" is itself silently inert in exactly the
case it was written for. Only `absent()` fires.

That is why the fix is two rules, not one. They cover different failures:

- **`DCGMExporterDown`**, `up == 0`, `for: 15m`. The target is registered but scrapes
  fail: crashloop, OOMKill, wrong port. `up` exists and is 0.
- **`GPUMonitoringBlind`**, `absent(up)`, `for: 10m`. The targets are gone: DaemonSet
  deleted, ServiceMonitor removed, namespace dropped, selector typo.

15m on the first one is deliberate. A DaemonSet rollout measured ~40s to heal and a
node reboot is longer; a rule that pages on routine restarts gets muted, and a muted
rule is the same as no rule.

Both are in `lab/monitoring/gpu-alerts.yaml` under `gpu.meta`, with promtool cases in
`gpu-alerts.test.yaml`. Mutation tested per the repo convention:

| mutation | result |
|---|---|
| `absent()` to `up == 0` | RED |
| `absent()` to `sum(up) == 0` | RED |
| `up == 0` inverted to `== 1` | RED |
| `for: 15m` to `30s` | RED (after the test was strengthened) |
| `for: 15m` to `5m` | GREEN, accepted |

The last row is honest rather than fixed. The suite pins "must outlast a 3 minute
rollout". The distance from 5m to 15m is margin, which is a judgement call, and
encoding a judgement call as a test only makes the test brittle. `make alert-mutate`
now runs all of these on every `make test` and lists that row as accepted, so it
stays a decision rather than becoming a gap.

One promtool detail worth keeping: `absent()` propagates the labels from the equality
matchers in its selector, so the alert carries `job="nvidia-dcgm-exporter"` even
though no series ever existed. The first version of the test failed on that.

### Verified live, not just in promtool

Applied to the blind cluster and watched:

```
GPUMonitoringBlind  pending  -> firing after 570s   (for: 10m)
DCGMExporterDown    inactive                        (correct: no series to compare)
```

`DCGMExporterDown` sitting inactive during the outage is the whole finding in one
line. It is the rule you would have written, and it does nothing here.

Restoring the DaemonSet: DCGM series back within 15s, alert cleared at 45s.

## Drill 3: cordon and drain

### Cordon does not evict

With a CUDA workload mid-run on the real GPU:

```
node:     Ready,SchedulingDisabled
gpu-work: Running          <- still computing
```

Cordon only sets `unschedulable`. New GPU pods are blocked with a **different**
message from the device plugin case, and telling them apart matters when triaging a
`Pending` GPU pod:

| cause | scheduler message |
|---|---|
| plugin down / GPUs all taken | `1 Insufficient nvidia.com/gpu` |
| node cordoned | `1 node(s) were unschedulable` |

### Drain refuses bare pods, then releases the GPU cleanly

```
error: cannot delete Pods that declare no controller (use --force to override):
default/gpu-work
```

Worth knowing before an incident: a hand-run GPU debug pod blocks a drain until
someone passes `--force`. Lab pods and interactive debugging sessions are exactly
the things that are not behind a controller.

With `--force`, single node, 31s. The GPU came back clean:

```
compute apps: none
free VRAM:    5 MiB / 2048 MiB
```

No orphaned CUDA context, no leaked memory. The device was returned when the
container died, without the device plugin being involved.

### With somewhere to go, the pods move

On the two-worker lab, a 2-replica Deployment each requesting 1 GPU, one pod per
worker. Draining `aiops-lab-worker` took 33s and both pods ended up on
`aiops-lab-worker2`:

```
worker2: capacity=2  allocatable=2  requested=2
```

Which is the case worth noticing. It fit exactly, and only because the survivor had
precisely enough GPUs. A GPU fleet drained one node at a time has no headroom unless
someone deliberately left some, and unlike CPU there is no compressible slack: a pod
wanting a GPU either gets a whole one or stays `Pending`. On a real cluster this is
where Karpenter has to launch a node, which measured 91s in Week 2.

## What changed because of this

- `lab/monitoring/gpu-alerts.yaml`: new `gpu.meta` group, `DCGMExporterDown` and
  `GPUMonitoringBlind`. 6 rules to 8.
- `lab/monitoring/gpu-alerts.test.yaml`: 4 new cases, including an empty
  `input_series` case that pins the `absent()` behaviour so nobody simplifies it back.
  A fifth came later from `make alert-mutate`: `GPUMonitoringBlind` at `for: 0m`
  survived the suite until a case with a scrape gap shorter than the window existed.
- `docs/runbooks/gpu-node-notready.md` and `docs/runbooks/no-gpu-metrics.md` updated
  with the capacity/allocatable split and the two scheduler messages.

## What these drills cannot reach

Spot interruption, a real node going `NotReady` from a driver crash rather than a
cordon, and multi-node scheduling pressure. All three need AWS.

**None of these drills has been re-run on a T4 yet.** The two paid sessions since
(2026-08-22 and 2026-08-26) went to scale-from-zero and alert coverage. So the device
plugin and dcgm behaviours above are measured on kind, against a real MX450 for the
plugin and a fake exporter for the metrics, and should be read that way until they
are repeated with the GPU Operator's own DaemonSets on real hardware. The operator
reconciles what it owns, so "delete the DaemonSet and hold it down" may not even be
possible there in the same form, which is itself worth finding out.

What the T4 session did confirm is the conclusion rather than the drill: on real
hardware, with a healthy exporter, 4 of 6 rules still had no data
([cloud.md](cloud.md)). The exporter does not have to be down for the alerts to be
blind.
