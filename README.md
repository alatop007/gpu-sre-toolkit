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
make set-quota       # request G-instance vCPUs (do this first, approval takes days)
make set-budget      # apply the AWS Budget + alerts
make up              # provision cluster + GPU node lifecycle (paid)
make down            # tear down workloads
make destroy-check   # verify nothing billable is left running
```

The kind lab is real and documented in [docs/lab.md](docs/lab.md). `up` / `down` / `destroy-check` are still stubs. See `docs/runbooks/` as they're written.

## Benchmarks

| Scenario | Metric | Result |
|---|---|---|
| _pending_ | scale-from-zero (pod Pending → Running) | |

## Design decisions

_ADRs land here as they're made._

## Cost notes

Free-first. `make lab-up` is the daily driver and bills nothing dashboards, alerts, and Helm charts get built against fake DCGM metrics on kind. `make up` is the only path that touches paid cloud, and it runs as a batched 2–4 hr session, never overnight: EKS control plane $0.10/hr + one `g4dn.xlarge` spot (~$0.16/hr, the Makefile default) ≈ **$0.50–1 per session**. GPU Day #2 needs A10G and bf16, so that one runs `make up GPU_INSTANCE_TYPE=g5.xlarge` (~$0.30–0.45/hr spot) ≈ **$2–3**. NodePool GPU limits stay capped; `make destroy-check` runs before closing the laptop.

Two account guardrails, both Week 0, both `.env`-driven:

- [AWS budget](docs/aws-budget.md): $20/mo cap with email alerts at 25/50/100%, so a node that survives `make down` arrives as an email instead of an invoice.
- [GPU quota](docs/gpu-quota.md): new accounts sit at 0 G-family vCPUs. Approval takes days and blocks Week 1, so run `make set-quota` before anything else.
