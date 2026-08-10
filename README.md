# gpu-sre-toolkit

GPU operations on Kubernetes: driver stack, GPU Operator, Karpenter autoscaling, DCGM monitoring, and the runbooks for what breaks. Built by an SRE learning the GPU layer the way you learn any other piece of infrastructure — by breaking it on purpose and writing down what happened.

## Architecture

```mermaid
flowchart LR
    subgraph EKS Cluster
        Karpenter --> NodePool[gpu-spot NodePool]
        NodePool --> Node[g5/g6 GPU node]
        Node --> Operator[GPU Operator]
        Operator --> DCGM[dcgm-exporter]
    end
    DCGM --> Prometheus --> Grafana
    Prometheus --> Alertmanager
```

_Diagram is a placeholder — replace as the cluster takes shape._

## Quickstart

```bash
make up      # provision cluster + GPU node lifecycle
make down    # tear down workloads
make destroy-check   # verify nothing billable is left running
```

Nothing is implemented yet — this is Week 0 scaffolding. See `docs/runbooks/` as they're written.

## Benchmarks

| Scenario | Metric | Result |
|---|---|---|
| _pending_ | scale-from-zero (pod Pending → Running) | — |

## Design decisions

_ADRs land here as they're made._

## Cost notes

Everything under `make up` is 💰. Nothing runs overnight; NodePool GPU limits stay capped; `make destroy-check` runs before closing the laptop.
