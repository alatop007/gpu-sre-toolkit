# gpu-sre-toolkit

GPU operations on Kubernetes: the driver stack, GPU Operator, Karpenter, DCGM alerting, and runbooks for what breaks. I'm an SRE learning the GPU layer by breaking it on purpose and writing down what happened.

Almost all of it runs for $0 on a laptop GPU and a kind cluster. Four paid AWS sessions cost $2.27 in total, and that's where the rehearsals turned out wrong: [four of six alert rules couldn't fire on a real T4](docs/blog/week-3-alerts-that-quietly-do-nothing.md#update-then-i-ran-it-on-a-real-t4).

## How it fits together

```mermaid
flowchart TB
    subgraph L4["layer 4 · Kubernetes"]
        DP["nvidia-device-plugin"]
        KARP["Karpenter, spot first"]
        DCGM["dcgm-exporter"]
    end
    subgraph L3["layer 3 · container runtime"]
        CT["nvidia-container-toolkit, CDI"]
    end
    subgraph L2["layer 2 · userspace"]
        LIB["libcuda / NVML"]
    end
    subgraph L1["layer 1 · kernel"]
        DRV["nvidia.ko + the GPU"]
    end
    L4 --> L3 --> L2 --> L1
    DCGM --> PROM["Prometheus, 8 alert rules"] --> GRAF["Grafana"]
```

A failure at any layer looks the same from `kubectl`: a pod stuck `Pending`. That's why the runbooks start from the symptom.

| Layer | `make lab-up` | `make gpu-kind` | AWS |
|---|---|---|---|
| 4 device plugin, scheduling | simulated | real | real |
| 3 container toolkit, CDI | no | real | real |
| 1–2 driver and the card | no | real (MX450, 2 GB) | real (T4, 16 GB) |
| Karpenter, spot, multi-node | `make karpenter-kwok` | no | only here |

The laptop's MX450 has the same compute capability as a T4 (7.5), so layers 1 to 3 behave the same on both.

## Quickstart

No AWS account needed:

```bash
make lab-up && make lab-test          # kind + fake GPUs + Prometheus
make gpu-kind && make gpu-kind-test   # a real GPU in kind, running real CUDA
make test                             # lint, cost guardrails, alert rules. offline
```

`make gpu-kind` needs an NVIDIA GPU and docker's default runtime set to `nvidia`. It prints the sudo commands rather than running them.

<details>
<summary>Every target</summary>

Run any of these as `make <target>`.

```text
lab-up  lab-test  lab-down         kind + fake-gpu-operator + Prometheus
karpenter-kwok  karpenter-kwok-test real Karpenter, simulated nodes
gpu-kind  gpu-kind-test            real device plugin, real GPU in kind
gpu-kind-timeslice  gpu-mps        GPU sharing, measured
gpu-burn  cuda-probe               load and version probes on a local GPU
kaggle-probe                       the same probes on Kaggle's free GPU
test                               lint, docs-check, tf-test, alert-test, alert-mutate
dashboard-check                    which referenced metrics actually have data
set-quota  set-budget              AWS account setup, once
plan  up  down                     EKS (paid)
gpu-box  gpu-box-down              one throwaway T4 box (paid)
destroy-check                      confirm nothing is still billing
```

</details>

## What it found

1. **An alert on a missing metric stays green forever.** On a real T4 with a stock GPU Operator, 4 of the 6 hardware rules had no data. Three of the metrics aren't in the exporter's default list. [`lab/eks/dcgm-metrics.yaml`](lab/eks/dcgm-metrics.yaml) adds them.
2. **The Xid alert could never fire.** `DCGM_FI_DEV_XID_ERRORS` holds the last Xid code, not a count, and the series doesn't exist until the fault. `increase()` on it returns nothing. The rule is `> 0` now.
3. **`sum(up) == 0` doesn't fire when the exporter is deleted.** An empty vector isn't zero. Only `absent()` catches it.
4. **A memory test said 138% oversubscription and did 32%.** ctypes without `argtypes` cut the size to 32 bits. It can't happen below 4 GiB, so the 2 GB laptop never showed it.
5. **`capacity` lies during a device plugin outage.** It stayed at 1 the whole time. `allocatable` dropped to 0 in about 20s.
6. **The cost estimate priced hours, not bytes.** In one session the NAT gateway's $0.045/GB cost more than the GPU node.

## Numbers

| | Result |
|---|---|
| Scale-from-zero, Karpenter on EKS, g4dn.xlarge | **91 to 125s** (kwok: 2 to 7s) |
| Time-slicing, 4 pods at 5300 MiB on a T4 | **2 of 4 survive** |
| MPS vs time-slicing, 4 clients, small kernel | **3.99x vs 0.98x** |
| MPS, kernel that already fills the GPU | **1.03x** |
| DCGM metrics with data: kind / stock T4 / fixed T4 | **3 / 4 / 7 of 8** |
| Alert rule mutations the tests catch | **27 of 28**, one accepted on purpose |
| AWS bill, all four sessions | **$2.27** |

## The dashboard

![GPU dashboard on the kind lab](docs/img/gpu-dashboard.png)

From the kind lab. The empty panels are the point: the fake exporter doesn't emit those metrics, and an empty panel looks just like a healthy GPU. `make dashboard-check` tells you which metrics really have data.

## When something breaks

| Symptom | Runbook |
|---|---|
| GPU pod stuck `Pending` | [gpu-pod-pending](docs/runbooks/gpu-pod-pending.md) |
| Node advertises a GPU the container never gets | [gpu-allocatable-but-unusable](docs/runbooks/gpu-allocatable-but-unusable.md) |
| `Driver/library version mismatch` | [driver-library-mismatch](docs/runbooks/driver-library-mismatch.md) |
| GPU container won't start, host `nvidia-smi` is fine | [cdi-spec-stale](docs/runbooks/cdi-spec-stale.md) |
| `Xid` in dmesg | [xid-triage](docs/runbooks/xid-triage.md) |
| Node `NotReady`, or advertising GPUs nothing can use | [gpu-node-notready](docs/runbooks/gpu-node-notready.md) |
| "It OOMed" | [cuda-oom-vs-host-oom](docs/runbooks/cuda-oom-vs-host-oom.md) |
| Spot node reclaimed, or no GPU capacity | [spot-interruption-gpu-workload](docs/runbooks/spot-interruption-gpu-workload.md) |
| Empty GPU panels, no DCGM series | [no-gpu-metrics](docs/runbooks/no-gpu-metrics.md) |

Four more cover the lab and the AWS account: [docs/runbooks/](docs/runbooks/).

## Docs

- [driver-stack.md](docs/driver-stack.md): the four layers, and every failure with its real error string
- [lab.md](docs/lab.md): the $0 kind lab
- [gpu-kind.md](docs/gpu-kind.md): a real GPU in kind, time-slicing and MPS
- [karpenter-kwok.md](docs/karpenter-kwok.md): real Karpenter against simulated nodes
- [cloud.md](docs/cloud.md): AWS setup, the GPU Day sequence, what bills, teardown
- [testing.md](docs/testing.md): what `make test` checks, and how the tests were broken on purpose
- [chaos-findings.md](docs/chaos-findings.md): killing the device plugin and dcgm-exporter, draining a GPU node
- [ADR 001](docs/adr/001-gpu-box-is-a-script.md): why the GPU box is a script and not Terraform
- Write-ups: [week 0](docs/blog/week-0-a-gpu-lab-that-bills-nothing.md), [1](docs/blog/week-1-the-gpu-was-already-broken.md), [2](docs/blog/week-2-ninety-one-seconds.md), [3](docs/blog/week-3-alerts-that-quietly-do-nothing.md)

## Cost

Everything under `lab/` except `lab/eks/` is free. Two things bill:

- `make up`: EKS at about $0.18/hr, plus $0.045 per GB pulled through the NAT gateway, plus GPU nodes ($0.526/hr on-demand for a `g4dn.xlarge`).
- `make gpu-box`: one T4 at about $0.53/hr on-demand. It terminates itself after 4 hours, even across reboots.

Run `make destroy-check` before closing the laptop. `make set-quota` and `make set-budget` set the account up once. Details in [cloud.md](docs/cloud.md).
