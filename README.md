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
make hooks           # once per clone: install the pre-commit and pre-push hooks
make lab-up          # kind + fake-gpu-operator + kube-prometheus-stack (free)
make lab-test        # smoke test: a pod requesting nvidia.com/gpu actually schedules
make lab-down        # delete the kind cluster
make set-quota       # request G-instance vCPUs (do this first, approval takes days)
make set-budget      # apply the AWS Budget + alerts
make test            # lint + terraform cost guardrails. free, offline, no AWS account
make plan            # terraform plan, free, read it before spending
make up              # apply the saved plan (paid)
make down            # terraform destroy
make destroy-check   # verify nothing billable is left running
```

## Layout

Split by what it costs to run, so the tree answers "what's free?" without opening a file:

```
lab/              $0.  kind.yaml, fgo-values.yaml, manifests/ (the daily driver)
terraform/        💰   VPC + EKS. the only thing here that bills
scripts/               destroy-check.sh, set-budget.sh, set-quota.sh
aws/                   budget.json, budget-notifications.json (API payload templates)
docs/                  guides, runbooks/, blog/
```

Each script is named after the `make` target that calls it. Everything under `lab/` is free to run and free to break, which is the point.

Three guides. [docs/lab.md](docs/lab.md) is the $0 kind lab. [docs/cloud.md](docs/cloud.md) is everything AWS: account setup, the Terraform component by component, what bills, and teardown. [docs/testing.md](docs/testing.md) is the free test suite.

When something breaks, start from the symptom: [docs/runbooks/](docs/runbooks/) covers a lab that won't start, a GPU pod stuck `Pending`, missing DCGM metrics, AWS auth and quota failures, and a `destroy-check` that won't go green. Each is symptoms → probable causes → diagnostics → fix → prevention.

Write-up of how the lab was built and what it cost: [Week 0: a GPU-on-Kubernetes lab that bills $0](docs/blog/week-0-a-gpu-lab-that-bills-nothing.md).

## Benchmarks

| Scenario | Metric | Result |
|---|---|---|
| _pending_ | scale-from-zero (pod Pending → Running) | |

## Design decisions

_ADRs land here as they're made._

## Cost notes

Free-first. `make lab-up` is the daily driver and bills nothing: dashboards, alerts, and Helm charts get built against fake DCGM metrics on kind. `make up` is the only path that touches paid cloud, and it runs as a batched 2–4 hr session, never overnight: EKS control plane $0.10/hr + NAT $0.045/hr + one t3.large spot ~$0.025/hr ≈ **$0.53 for a 3 hr session**. The Week 0 proving run held the cluster for about 40 minutes and was billed **$0.11**, so the rate table is measured, not guessed. Allow for `make up` at ~14 min and `make down` at ~10, most of it the control plane. That cluster is CPU only. GPU capacity arrives through Karpenter in Week 2, which is also when `GPU_INSTANCE_TYPE` starts being read (g4dn.xlarge default, g5.xlarge for GPU Day #2's A10G and bf16 work). `make destroy-check` runs before closing the laptop. Full breakdown in [docs/cloud.md](docs/cloud.md).

Two account guardrails, both Week 0, both `.env`-driven, both written up in [docs/cloud.md](docs/cloud.md):

- `make set-budget`: $20/mo cap with email alerts at 25/50/100%, so a node that survives `make down` arrives as an email instead of an invoice.
- `make set-quota`: new accounts sit at 0 G-family vCPUs. Approval takes days and blocks Week 1, so run this before anything else.
