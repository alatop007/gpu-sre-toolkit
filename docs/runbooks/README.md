# Runbooks

Symptom first. Find the row that matches what you're seeing, not the component you think is broken. The whole point is that the symptom rarely names the cause.

| Symptom | Runbook |
|---|---|
| `make lab-up` fails, hangs, or the cluster never goes Ready | [kind-lab-wont-start.md](kind-lab-wont-start.md) |
| Pod requesting `nvidia.com/gpu` sits `Pending`; `make lab-test` times out | [gpu-pod-pending.md](gpu-pod-pending.md) |
| Prometheus has no DCGM series; Grafana GPU panels empty | [no-gpu-metrics.md](no-gpu-metrics.md) |
| `aws` calls fail; quota reads 0; budget script errors | [aws-preflight.md](aws-preflight.md) |
| `make destroy-check` exits non-zero, or the bill says otherwise | [destroy-check-fails.md](destroy-check-fails.md) |
| `nvidia-smi` says `Driver/library version mismatch` | [driver-library-mismatch.md](driver-library-mismatch.md) |
| GPU container will not start, but host `nvidia-smi` is fine | [cdi-spec-stale.md](cdi-spec-stale.md) |
| `make gpu-box` fails with `InsufficientInstanceCapacity` or a quota error | [gpu-box-wont-launch.md](gpu-box-wont-launch.md) |
| Node advertises a GPU, pod schedules, container cannot see it | [gpu-allocatable-but-unusable.md](gpu-allocatable-but-unusable.md) |
| `Xid` in dmesg, or `GPUXidError` fired | [xid-triage.md](xid-triage.md) |
| Node `NotReady`, cordoned, or advertising GPUs nothing can use | [gpu-node-notready.md](gpu-node-notready.md) |
| "It OOMed": CUDA out of memory, or exit code 137 | [cuda-oom-vs-host-oom.md](cuda-oom-vs-host-oom.md) |
| Spot node reclaimed, or no GPU capacity ever arrives | [spot-interruption-gpu-workload.md](spot-interruption-gpu-workload.md) |

Each follows the same five beats: symptoms → probable causes → diagnostics → fix → prevention.

Four things worth knowing before you use any of them.

**One runbook is not proven on hardware.** [xid-triage.md](xid-triage.md) is written
from the NVIDIA Xid reference and the Week 3 alert rules. No free environment emits a
real Xid and a healthy T4 did not either, so its numbers table is documentation rather
than measurement, and it says so at the top. Its section on how the metric behaves *is*
measured. Everything else here was reproduced, most of it at $0, and each runbook says
which parts were not.

**Three runbooks need a real GPU on the host, not the fake one.**
`driver-library-mismatch`, `cdi-spec-stale` and `gpu-allocatable-but-unusable` live in
layers 1 to 3, which `make lab-up` does not have. Use the laptop's own card or
`make gpu-kind`.

**Most diagnostics are free.** Anything against kind costs nothing and can be run as
often as you like. Four runbooks deal with AWS: `aws-preflight`, `gpu-box-wont-launch`,
`spot-interruption-gpu-workload` and `destroy-check-fails`. Their diagnostics are
read-only API calls, and the last one exists to make things stop billing.

**Versions matter.** These were written against kind v0.32.0 (Kubernetes v1.36.1), fake-gpu-operator `0.0.59`, and kube-prometheus-stack `88.2.0`, the versions pinned in the Makefile. Chart resource names and label keys move between releases. If a selector below matches nothing, check the pin before assuming the runbook is wrong.
