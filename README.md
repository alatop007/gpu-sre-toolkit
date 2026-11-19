# gpu-sre-toolkit

GPU operations on Kubernetes: driver stack, GPU Operator, Karpenter autoscaling, DCGM monitoring, and the runbooks for what breaks. Built by an SRE learning the GPU layer the way you learn any other piece of infrastructure: by breaking it on purpose and writing down what happened.

Almost all of it runs for $0 on a laptop GPU and a kind cluster. Four paid AWS sessions came to **$2.27**, billed, tax included, and the ones on a real Tesla T4 are where the rehearsals turned out to be wrong: [four of six alert rules could not fire on real hardware](docs/blog/week-3-alerts-that-quietly-do-nothing.md#update-then-i-ran-it-on-a-real-t4).

## Architecture

The stack is four layers, and the reason this repo exists is that **failures at each
layer look identical from `kubectl`**: a pod stuck `Pending`. The runbooks are organised
by symptom for that reason.

```mermaid
flowchart TB
    subgraph L4["layer 4 · Kubernetes"]
        DP["nvidia-device-plugin<br/>advertises nvidia.com/gpu"]
        KARP["Karpenter<br/>NodePool: spot first, expireAfter 4h"]
        DCGM["dcgm-exporter"]
    end
    subgraph L3["layer 3 · container runtime"]
        CT["nvidia-container-toolkit<br/>CDI spec, mode=auto"]
    end
    subgraph L2["layer 2 · userspace"]
        LIB["libcuda / NVML<br/>must match the kernel driver"]
    end
    subgraph L1["layer 1 · kernel"]
        DRV["nvidia.ko + the physical GPU"]
    end
    L4 --> L3 --> L2 --> L1
    DCGM --> PROM["Prometheus"] --> GRAF["Grafana"]
    PROM --> RULES["8 alert rules<br/>incl. the dead-man pair"]
```

Where each layer can be exercised for free, and where it cannot:

| Layer | `make lab-up` (kind + fake) | `make gpu-kind` (real GPU) | AWS |
|---|---|---|---|
| 4 device plugin, scheduling | simulated | **real** | real |
| 3 container toolkit, CDI | not present | **real** | real |
| 2 driver/library matching | not present | **real** | real |
| 1 kernel driver, the card | not present | **real** (MX450, 2 GB) | real (T4, 16 GB) |
| Karpenter, spot, multi-node | `make karpenter-kwok` | no | **only here** |

The laptop's MX450 is compute capability **7.5, the same as a T4**, so layers 1 to 3
behave identically on both. The 2 GB of VRAM is the wall: it ends model serving, not
driver work.

## Quickstart

Nothing here needs an AWS account. Start with the two that cost nothing and prove the
most:

```bash
make lab-up && make lab-test    # kind + fake GPUs + Prometheus. a GPU pod schedules
make gpu-kind && make gpu-kind-test   # a REAL GPU in kind. the pod runs actual CUDA
make test                        # lint, cost guardrails, 8 alert rules and 28 mutants of them
```

`make gpu-kind` needs a real NVIDIA GPU on the host and docker's default runtime set to
`nvidia`; the script prints the exact sudo commands rather than running them.

<details>
<summary>Every target</summary>

```bash
make lab-up          # kind + fake-gpu-operator + kube-prometheus-stack (free)
make lab-test        # smoke test: a pod requesting nvidia.com/gpu actually schedules
make lab-down        # delete the kind cluster
make karpenter-kwok  # real Karpenter, simulated nodes: NodePools and consolidation, free
make karpenter-kwok-test   # scale-from-zero and consolidation, timed
make gpu-kind        # real device plugin + real GPU in kind: a pod runs actual CUDA
make gpu-kind-test   # asserts the pod computed, not just that it scheduled
make gpu-kind-timeslice    # 1 GPU advertised as 4, then 4 pods failing to share its VRAM
make gpu-burn        # load-test a real local GPU, no CUDA toolchain needed
make gpu-mps         # MPS vs time-slicing: 4 clients, measured both ways
make cuda-probe      # driver vs runtime version, and forward-compat
make kaggle-probe    # same probes on a free datacenter GPU via Kaggle (free)
make set-quota       # request G-instance vCPUs (do this first, approval takes days)
make set-budget      # apply the AWS Budget + alerts
make alert-test      # unit-test the GPU alert rules, no cluster or GPU needed
make alert-mutate    # break each rule on purpose, confirm the tests notice
make dashboard-check # which dashboard/alert metrics actually have data here
make docs-check      # markdown fences balanced, relative links resolve
make test            # lint + docs + terraform guardrails + alert rules + mutants. free, offline
make plan            # terraform plan, free, read it before spending
make up              # apply the saved plan (paid)
make down            # terraform destroy
make gpu-box         # one throwaway GPU box, self-terminates after 4h (paid)
make gpu-box-down    # terminate it and clean up
make destroy-check   # verify nothing billable is left running
```

</details>

## The dashboard

![GPU dashboard on the kind lab](docs/img/gpu-dashboard.png)

Captured on `make lab-up`, and the empty half is the honest half. Utilisation,
framebuffer and memory pressure carry real series from four simulated GPUs. Temperature,
throttling and Xid are **empty because the fake exporter does not emit them**, which on a
graph looks identical to a healthy GPU reading zero. That ambiguity is why the dashboard
carries its own warning panel and why `make dashboard-check` exists: it cross-checks every
`DCGM_FI_*` the dashboard and alert rules reference against what Prometheus actually
scrapes. On kind, 3 of 8 have data. On a real T4 with a **stock** GPU Operator install
it is 4 of 8, not 8, which left 4 of 6 alert rules unable to fire on real hardware.
Double-bit ECC and both throttle counters are commented out of the exporter's default
field list; `lab/eks/dcgm-metrics.yaml` turns them on and makes it 7 of 8. The eighth,
Xid, is in the default list and exports nothing until a card actually faults.

## Layout

Split by what it costs to run, so the tree answers "what's free?" without opening a file:

```
lab/              $0.  kind.yaml, fgo-values.yaml, manifests/ (the daily driver)
lab/karpenter/    $0.  NodePool + probe for the kwok provider
lab/gpu-kind/     $0.  real device plugin against the host GPU
lab/monitoring/   $0.  GPU PrometheusRule, its promtool tests, the dashboard
lab/eks/          💰   the same manifests for a real cluster: NodePool, EC2NodeClass,
                       time-slicing, and the DCGM field list a stock install lacks
kaggle/           $0.  probe.py + metadata template: a real datacenter GPU, free
terraform/        💰   VPC + EKS + Karpenter's IAM. applying it is what bills
scripts/               one per make target: destroy-check, set-budget, set-quota,
                       gpu-box, gpu-box-down, gpu-burn, gpu-mps, cuda-probe,
                       kaggle-probe, alert-test, alert-mutate, dashboard-check,
                       docs-check,
                       karpenter-kwok{,-test,-down}, gpu-kind{,-test,-timeslice,-down}
aws/                   budget.json, budget-notifications.json (API payload templates)
docs/                  guides, runbooks/, adr/, blog/
```

Each script is named after the `make` target that calls it. Everything under `lab/` except `lab/eks/` is free to run and free to break, which is the point.

Six guides. [docs/driver-stack.md](docs/driver-stack.md) is the layer-by-layer driver reference: who provides what, every failure mode with its real error string, and measured numbers. [docs/lab.md](docs/lab.md) is the $0 kind lab. [docs/cloud.md](docs/cloud.md) is everything AWS: account setup, the Terraform component by component, what bills, and teardown. [docs/testing.md](docs/testing.md) is the free test suite. [docs/karpenter-kwok.md](docs/karpenter-kwok.md) runs the real Karpenter controller against simulated nodes, so NodePools and consolidation are rehearsable before they cost anything. [docs/gpu-kind.md](docs/gpu-kind.md) puts a **real** GPU into kind, so a pod requesting `nvidia.com/gpu` runs actual CUDA rather than a simulation.

When something breaks, start from the symptom, not the component you think is broken.
[docs/runbooks/](docs/runbooks/) has thirteen, each following the same five beats:
symptoms → probable causes → diagnostics → fix → prevention.

| Symptom | Runbook |
|---|---|
| GPU pod stuck `Pending` | [gpu-pod-pending.md](docs/runbooks/gpu-pod-pending.md) |
| Node advertises a GPU the container never receives | [gpu-allocatable-but-unusable.md](docs/runbooks/gpu-allocatable-but-unusable.md) |
| `Driver/library version mismatch` | [driver-library-mismatch.md](docs/runbooks/driver-library-mismatch.md) |
| GPU container will not start, host `nvidia-smi` fine | [cdi-spec-stale.md](docs/runbooks/cdi-spec-stale.md) |
| `Xid` in dmesg | [xid-triage.md](docs/runbooks/xid-triage.md) |
| Node `NotReady`, cordoned, or advertising GPUs nothing can use | [gpu-node-notready.md](docs/runbooks/gpu-node-notready.md) |
| "It OOMed": CUDA OOM against exit code 137 | [cuda-oom-vs-host-oom.md](docs/runbooks/cuda-oom-vs-host-oom.md) |
| Spot node reclaimed, or GPU capacity never arrives | [spot-interruption-gpu-workload.md](docs/runbooks/spot-interruption-gpu-workload.md) |
| No DCGM series, empty Grafana panels | [no-gpu-metrics.md](docs/runbooks/no-gpu-metrics.md) |

Plus four for the lab and the account itself: `kind-lab-wont-start`, `aws-preflight`,
`destroy-check-fails`, `gpu-box-wont-launch`.

[docs/chaos-findings.md](docs/chaos-findings.md) is the drill log behind several of
them: what happened when the device plugin, dcgm-exporter and a GPU node were broken
on purpose, and which failures nothing noticed.

Write-ups, one per week:

- [Week 0: a GPU-on-Kubernetes lab that bills $0](docs/blog/week-0-a-gpu-lab-that-bills-nothing.md)
- [Week 1: the GPU was already broken and nobody had noticed](docs/blog/week-1-the-gpu-was-already-broken.md)
- [Week 2: ninety-one seconds, and the four things that broke first](docs/blog/week-2-ninety-one-seconds.md)
- [Week 3: sharing a GPU, and the alerts that quietly do nothing](docs/blog/week-3-alerts-that-quietly-do-nothing.md), with the update from running it on a real T4

## Benchmarks

| Scenario | Metric | Result |
|---|---|---|
| Karpenter on kwok, 0→5 pods @ 1 cpu | scale-from-zero (pod Pending → Running) | **2 to 7s** |
| Karpenter on kwok, back to 0 | consolidation (`consolidateAfter: 10s`) | **39 to 45s** |
| **Karpenter on EKS**, g4dn.xlarge spot | **scale-from-zero, real T4** | **91s** |
| the gap between them | EC2 launch + AMI boot + kubelet + device plugin | **~85s** |
| Karpenter on EKS, on-demand fallback, cold GPU Operator | scale-from-zero, real T4 | **125s** |
| Time-slicing, 4 pods @ 700 MiB on a 2048 MiB card | pods surviving | **0 of 4** |
| MPS, 4 clients, 2-block kernel (14 SMs) | throughput vs 1 client | **3.99x** (time-sliced: 0.98x) |
| MPS, 4 clients, 256-block saturating kernel | throughput vs 1 client | **1.03x** |
| Time-slicing, 4 pods @ 5300 MiB on a 15360 MiB T4 | pods surviving | **2 of 4** |
| Alert metric coverage on the kind lab | DCGM metrics with data | **3 of 8**, so 5 of 6 rules inert |
| Alert metric coverage, real T4, stock GPU Operator | DCGM metrics with data | **4 of 8**, so 4 of 6 rules inert |
| Same T4, with `lab/eks/dcgm-metrics.yaml` | DCGM metrics with data | **7 of 8** |
| NAT data processing against the GPU node, 2026-08-26 | billed, before tax | **$0.18 against $0.14**: 4.0 GB pulled through the NAT, 16 min of on-demand T4 |
| Estimate against the bill, August 2026 | rate times wall clock vs Cost Explorer | **$1.74 vs $1.86** of infrastructure before tax; $2.27 billed with tax |
| Power throttling on the T4, once the counter existed | `DCGM_FI_DEV_POWER_VIOLATION` | **10.7 s** accumulated and climbing (10.7e9 ns; MX450: 0) |
| Alert test suite under mutation, 28 mutants | killed / accepted / escaped | **27 / 1 / 0** (before `make alert-mutate`: 9 escaped) |
| Device plugin pod killed | time to self-heal, `allocatable` never dropped | **6 to 12s** |
| Device plugin held down | `allocatable` → 0, while `capacity` stayed stale at 1 | **~20s** |
| dcgm-exporter deleted | GPU alerts firing while the fleet was unobservable | **0 of 6** |
| Drain a GPU node | GPU released clean, 5 MiB, no leaked context | **31 to 33s** |

## Three findings worth the whole repo

1. **Alerts that cannot fire look exactly like alerts that have nothing to report.**
   Deleting dcgm-exporter left six GPU rules loaded, `health=ok`, evaluating against
   zero data, with nothing firing. Blind and green.
2. **An empty vector is not zero.** The obvious fix for the above, `sum(up{...}) == 0`,
   is *also* silently inert, because `sum()` over no series returns no series. Only
   `absent()` fires. That is why there are now two rules, not one.
3. **`capacity` is a stale advertisement and `allocatable` is not availability.**
   Through a full device-plugin outage `capacity` never moved off 1. And `allocatable=1`
   with the card already held reads as free capacity when nothing can schedule.

The pattern behind all three, and behind the `CONFIG_FILE` and `release: kps` traps in
earlier weeks: **present, valid, ignored.** The configuration is there, it parses, and
nothing consumes it. No error is ever raised.

Three more, from the first run on a real T4. The free rungs predicted none of them:

4. **A healthy exporter on real hardware still left 4 of 6 rules without data.** Three
   metrics were not in the exporter's default field list. Both rules built on Week 1's
   "alert on the throttle counters, never on clocks" were among the dead ones, because
   the clock ships by default and the counters do not.
5. **The Xid rule could not fire, and its tests passed anyway.** The metric is the code
   of the last Xid, not a count, and the series does not exist until the fault, so
   `increase()` had nothing to work with. The unit tests used an input shape no card
   produces. A test whose input you invented checks the rule against your own belief.
6. **The oversubscription test had been measuring 32%, not 138%.** `cuMemAlloc_v2`
   through ctypes with no `argtypes` truncated 5300 MiB to 1204 and returned success.
   It could not have failed on a 2 GB laptop card, because the truncation needs an
   allocation above 4 GiB. A small rig is not always a smaller version of the big one.

All three are written up in the [Week 3 update](docs/blog/week-3-alerts-that-quietly-do-nothing.md#update-then-i-ran-it-on-a-real-t4),
and the last pass over the tests found the same shape twice more: a cost guardrail
that was checking its own fixture, and an alert rule with no test at all
([testing.md](docs/testing.md)).

## Design decisions

- [001: the throwaway GPU box is a shell script, not Terraform](docs/adr/001-gpu-box-is-a-script.md). Everything else here is Terraform. This one resource terminates itself on purpose, which is the one lifecycle Terraform cannot hold without permanent drift.

## Cost notes

Free-first. `make lab-up` is the daily driver and bills nothing: dashboards, alerts, and Helm charts get built against fake DCGM metrics on kind. `make up` is the only path that touches paid cloud, and it runs as a batched 2–4 hr session, never overnight: EKS control plane $0.10/hr + NAT $0.045/hr + one t3.large spot ~$0.025/hr ≈ **$0.53 for a 3 hr session**, plus **$0.045 for every GB the nodes pull through the NAT gateway**, which the original rate table left out and which a GPU session does not get to ignore. The Week 0 proving run held the cluster for about 40 minutes and was billed **$0.11**, which matched the table because it pulled almost nothing. Allow for `make up` at ~14 min and `make down` at ~10, most of it the control plane. That cluster is CPU only. GPU nodes arrive through Karpenter, which picks by instance family from `lab/eks/nodepool-gpu-spot.yaml` (g4dn first; GPU Day #2 narrows it to g5 for A10G and bf16) at $0.526/hr on-demand for a `g4dn.xlarge` when spot has none. `make destroy-check` runs before closing the laptop. Full breakdown in [docs/cloud.md](docs/cloud.md).

Spend so far, from Cost Explorer: **$2.27** for August 2026, which holds all four paid sessions, against a $20/month cap. Before tax, per session: **$0.10** (Week 0 proving apply), **$0.66** (Week 1 T4 box), **$0.52** (Week 2, first GPU node on EKS) and **$0.58** (Week 3, alert coverage on the T4), plus $0.03 of Cost Explorer API calls and $0.38 tax. The estimates had said $1.74. The gap is mostly the per-GB NAT charge above, and on 2026-08-26 that one line cost more than the GPU node. Reconciled line by line in [docs/cloud.md](docs/cloud.md#measured-not-projected). Nothing has billed since.

`make gpu-box` is the one paid path that skips the cluster entirely: a single `g4dn.xlarge` with a real T4. Spot at ~$0.31 to $0.33/hr when capacity exists, on-demand at $0.526/hr when it does not, plus $0.0088/hr for the root volume. A 74 minute session was billed **$0.66**. It walks live spot prices cheapest first and falls back to on-demand, opens SSH to your address only, and carries a self-terminate deadline inside the guest that **re-arms on every boot**, so it stops billing whether or not you are awake to run `make gpu-box-down`.

Budget for the driver install, not the work: `ubuntu-drivers install --gpgpu` took **31 minutes** of that 75, so name your driver packages explicitly instead. Full account in [docs/cloud.md](docs/cloud.md).

Rehearse before you launch it. The driver stack, the container toolkit, legacy hook against CDI and every version-mismatch failure mode behave the same on any Turing card, including the dev laptop's, at no cost. Do the install there first, then do it again here, where the paid hours buy what only a T4 has: 16 GB of VRAM, tensor cores, a DCGM that supports its full field set, and the datacenter `nvidia-smi` fields. Then write down every way the two runs differed, which is the part worth keeping.

Two account guardrails, both Week 0, both `.env`-driven, both written up in [docs/cloud.md](docs/cloud.md):

- `make set-budget`: $20/mo cap with email alerts at 25/50/100%, so a node that survives `make down` arrives as an email instead of an invoice.
- `make set-quota`: new accounts sit at 0 G-family vCPUs. Approval takes days and blocks Week 1, so run this before anything else.
