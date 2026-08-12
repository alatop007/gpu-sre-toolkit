# Runbooks

Symptom first. Find the row that matches what you're seeing, not the component you think is broken. The whole point is that the symptom rarely names the cause.

| Symptom | Runbook |
|---|---|
| `make lab-up` fails, hangs, or the cluster never goes Ready | [kind-lab-wont-start.md](kind-lab-wont-start.md) |
| Pod requesting `nvidia.com/gpu` sits `Pending`; `make lab-test` times out | [gpu-pod-pending.md](gpu-pod-pending.md) |
| Prometheus has no DCGM series; Grafana GPU panels empty | [no-gpu-metrics.md](no-gpu-metrics.md) |
| `aws` calls fail; quota reads 0; budget script errors | [aws-preflight.md](aws-preflight.md) |
| `make destroy-check` exits non-zero, or the bill says otherwise | [destroy-check-fails.md](destroy-check-fails.md) |

Each follows the same five beats: symptoms → probable causes → diagnostics → fix → prevention.

Two conventions worth knowing before you use any of them.

**Everything here is the $0 kind lab unless a step is marked 💰.** You can run the diagnostics as often as you like. The only runbook that touches billable resources is `destroy-check-fails.md`, and its whole job is to make things stop billing.

**Versions matter.** These were written against kind v0.32.0 (Kubernetes v1.36.1), fake-gpu-operator `0.0.59`, and kube-prometheus-stack `88.2.0`, the versions pinned in the Makefile. Chart resource names and label keys move between releases. If a selector below matches nothing, check the pin before assuming the runbook is wrong.
