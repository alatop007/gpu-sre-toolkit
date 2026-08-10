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
make set-budget      # apply the AWS Budget + alerts (see Cost notes)
make up              # provision cluster + GPU node lifecycle (paid)
make down            # tear down workloads
make destroy-check   # verify nothing billable is left running
```

Nothing is implemented yet this is Week 0 scaffolding. See `docs/runbooks/` as they're written.

## Benchmarks

| Scenario | Metric | Result |
|---|---|---|
| _pending_ | scale-from-zero (pod Pending → Running) | |

## Design decisions

_ADRs land here as they're made._

## Cost notes

Free-first. `make lab-up` is the daily driver and bills nothing dashboards, alerts, and Helm charts get built against fake DCGM metrics on kind. `make up` is the only path that touches paid cloud, and it runs as a batched 2–4 hr session, never overnight: EKS control plane $0.10/hr + one `g4dn.xlarge` spot (~$0.16/hr, the Makefile default) ≈ **$0.50–1 per session**. GPU Day #2 needs A10G and bf16, so that one runs `make up GPU_INSTANCE_TYPE=g5.xlarge` (~$0.30–0.45/hr spot) ≈ **$2–3**. NodePool GPU limits stay capped; `make destroy-check` runs before closing the laptop.

### Budget guardrail

`make set-budget` applies an AWS Budget so a node that survives `make down` shows up as an email instead of an invoice.

```bash
cp .env.sample .env    # EMAIL, AWS_PROFILE (or static keys), AWS_REGION
make set-budget
```

| Key | Default | Notes |
|---|---|---|
| `BUDGET_NAME` | `aiops-monthly` | MONTHLY / COST budget |
| `BUDGET_AMOUNT` | `20` | USD cap for the month |
| `AWS_REGION` | `us-east-1` | Budgets only answers on this endpoint |
| `EMAIL` | | subscribed directly; no SNS topic to confirm |
| `ACCT` | | blank resolves via `sts get-caller-identity` |

Four alerts, all email:

| Type | Threshold | At the $20 cap |
|---|---|---|
| ACTUAL | 25% | $5 |
| ACTUAL | 50% | $10 |
| ACTUAL | 100% | $20 |
| FORECASTED | 50% | $10 projected |

$20 sits well above expected spend a busy month is one paid session plus pennies of FIS. The 25% alert is the one that matters: $5 of actual spend means something is still running.

The script is idempotent. On an existing budget it updates the limit in place and reconciles notifications one at a time, ignoring `DuplicateRecordException`, so re-run it whenever the cap or email changes. Requires `aws`, `jq`, `envsubst`. `.env` is gitignored; only `.env.sample` is committed.
