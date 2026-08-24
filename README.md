# gpu-sre-toolkit

GPU operations on Kubernetes: driver stack, GPU Operator, Karpenter autoscaling, DCGM monitoring, and the runbooks for what breaks. Built by an SRE learning the GPU layer the way you learn any other piece of infrastructure by breaking it on purpose and writing down what happened.

## Architecture

```mermaid
flowchart LR
    subgraph EKS Cluster
        Karpenter --> NodePool[gpu-spot NodePool]
        NodePool --> Node[g4dn/g5 spot GPU node]
        Node --> Operator[GPU Operator]
        Operator --> DCGM[dcgm-exporter]
    end
    DCGM --> Prometheus --> Grafana
    Prometheus --> Alertmanager
```

_Diagram is a placeholder replace as the cluster takes shape._

## Quickstart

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
make dashboard-check # which dashboard/alert metrics actually have data here
make test            # lint + terraform guardrails + alert rules. free, offline
make plan            # terraform plan, free, read it before spending
make up              # apply the saved plan (paid)
make down            # terraform destroy
make gpu-box         # one throwaway GPU box, self-terminates after 4h (paid)
make gpu-box-down    # terminate it and clean up
make destroy-check   # verify nothing billable is left running
```

## Layout

Split by what it costs to run, so the tree answers "what's free?" without opening a file:

```
lab/              $0.  kind.yaml, fgo-values.yaml, manifests/ (the daily driver)
lab/karpenter/    $0.  NodePool + probe for the kwok provider
lab/gpu-kind/     $0.  real device plugin against the host GPU
lab/monitoring/   $0.  GPU PrometheusRule + its promtool unit tests
kaggle/           $0.  probe.py + metadata template: a real datacenter GPU, free
terraform/        💰   VPC + EKS. the only thing here that bills
scripts/               one per make target: destroy-check, set-budget, set-quota,
                       gpu-box, gpu-box-down, gpu-burn, cuda-probe, kaggle-probe,
                       karpenter-kwok{,-test,-down}, gpu-kind{,-test,-down}
aws/                   budget.json, budget-notifications.json (API payload templates)
docs/                  guides, runbooks/, adr/, blog/
```

Each script is named after the `make` target that calls it. Everything under `lab/` is free to run and free to break, which is the point.

Four guides. [docs/driver-stack.md](docs/driver-stack.md) is the layer-by-layer driver reference: who provides what, every failure mode with its real error string, and measured numbers. [docs/lab.md](docs/lab.md) is the $0 kind lab. [docs/cloud.md](docs/cloud.md) is everything AWS: account setup, the Terraform component by component, what bills, and teardown. [docs/testing.md](docs/testing.md) is the free test suite. [docs/karpenter-kwok.md](docs/karpenter-kwok.md) runs the real Karpenter controller against simulated nodes, so NodePools and consolidation are rehearsable before they cost anything. [docs/gpu-kind.md](docs/gpu-kind.md) puts a **real** GPU into kind, so a pod requesting `nvidia.com/gpu` runs actual CUDA rather than a simulation.

When something breaks, start from the symptom: [docs/runbooks/](docs/runbooks/) covers a lab that won't start, a GPU pod stuck `Pending`, missing DCGM metrics, AWS auth and quota failures, a `destroy-check` that won't go green, a driver/library version mismatch, a GPU container that won't start while the host is fine, and a node that advertises a GPU the container never receives. Each is symptoms → probable causes → diagnostics → fix → prevention.

Write-ups, one per week:

- [Week 0: a GPU-on-Kubernetes lab that bills $0](docs/blog/week-0-a-gpu-lab-that-bills-nothing.md)
- [Week 1: the GPU was already broken and nobody had noticed](docs/blog/week-1-the-gpu-was-already-broken.md)
- [Week 2: ninety-one seconds, and the four things that broke first](docs/blog/week-2-ninety-one-seconds.md)
- [Week 3: sharing a GPU, and the alerts that quietly do nothing](docs/blog/week-3-alerts-that-quietly-do-nothing.md)

## Benchmarks

| Scenario | Metric | Result |
|---|---|---|
| Karpenter on kwok, 0→5 pods @ 1 cpu | scale-from-zero (pod Pending → Running) | **2 to 7s** |
| Karpenter on kwok, back to 0 | consolidation (`consolidateAfter: 10s`) | **39 to 45s** |
| **Karpenter on EKS**, g4dn.xlarge spot | **scale-from-zero, real T4** | **91s** |
| the gap between them | EC2 launch + AMI boot + kubelet + device plugin | **~85s** |
| Time-slicing, 4 pods @ 700 MiB on a 2048 MiB card | pods surviving | **0 of 4** |
| MPS, 4 clients, 2-block kernel (14 SMs) | throughput vs 1 client | **3.99x** (time-sliced: 0.98x) |
| MPS, 4 clients, 256-block saturating kernel | throughput vs 1 client | **1.03x** |
| Alert metric coverage on the kind lab | DCGM metrics with data | **3 of 8**, so 5 of 6 rules inert |

## Design decisions

- [001: the throwaway GPU box is a shell script, not Terraform](docs/adr/001-gpu-box-is-a-script.md). Everything else here is Terraform. This one resource terminates itself on purpose, which is the one lifecycle Terraform cannot hold without permanent drift.

## Cost notes

Free-first. `make lab-up` is the daily driver and bills nothing: dashboards, alerts, and Helm charts get built against fake DCGM metrics on kind. `make up` is the only path that touches paid cloud, and it runs as a batched 2–4 hr session, never overnight: EKS control plane $0.10/hr + NAT $0.045/hr + one t3.large spot ~$0.025/hr ≈ **$0.53 for a 3 hr session**. The Week 0 proving run held the cluster for about 40 minutes and was billed **$0.11**, so the rate table is measured, not guessed. Allow for `make up` at ~14 min and `make down` at ~10, most of it the control plane. That cluster is CPU only. GPU capacity arrives through Karpenter in Week 2, which is also when `GPU_INSTANCE_TYPE` starts being read by the cluster (g4dn.xlarge default, g5.xlarge for GPU Day #2's A10G and bf16 work). `make destroy-check` runs before closing the laptop. Full breakdown in [docs/cloud.md](docs/cloud.md).

`make gpu-box` is the one paid path that skips the cluster entirely: a single `g4dn.xlarge` with a real T4. Spot at ~$0.31 to $0.33/hr when capacity exists, on-demand at $0.526/hr when it does not, plus $0.0088/hr for the root volume. A measured 75 minute session cost **$0.66**. It walks live spot prices cheapest first and falls back to on-demand, opens SSH to your address only, and carries a self-terminate deadline inside the guest that **re-arms on every boot**, so it stops billing whether or not you are awake to run `make gpu-box-down`.

Budget for the driver install, not the work: `ubuntu-drivers install --gpgpu` took **31 minutes** of that 75, so name your driver packages explicitly instead. Full account in [docs/cloud.md](docs/cloud.md).

Rehearse before you launch it. The driver stack, the container toolkit, legacy hook against CDI and every version-mismatch failure mode behave the same on any Turing card, including the dev laptop's, at no cost. Do the install there first, then do it again here, where the paid hours buy what only a T4 has: 16 GB of VRAM, tensor cores, a DCGM that supports its full field set, and the datacenter `nvidia-smi` fields. Then write down every way the two runs differed, which is the part worth keeping.

Two account guardrails, both Week 0, both `.env`-driven, both written up in [docs/cloud.md](docs/cloud.md):

- `make set-budget`: $20/mo cap with email alerts at 25/50/100%, so a node that survives `make down` arrives as an email instead of an invoice.
- `make set-quota`: new accounts sit at 0 G-family vCPUs. Approval takes days and blocks Week 1, so run this before anything else.
