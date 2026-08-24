# Week 3: sharing a GPU, and the alerts that quietly do nothing

The plan for Week 3 was four pods on one GPU, metrics in Grafana, and alerts that would page.

All of it happened for **$0**. Half of what it taught was not about GPU sharing at all.

## Making one GPU look like four

Kubernetes hands out GPUs whole. There is no `0.25`, because extended resources are integers. So a small model serving occasional requests books an entire card and you pay for all of it.

Time-slicing fixes that, and the mechanism is smaller than it sounds:

```yaml
sharing:
  timeSlicing:
    resources:
      - name: nvidia.com/gpu
        replicas: 4
```

**Nothing changes on the GPU.** NVIDIA cards have always time-shared between processes, the same way a CPU switches between threads. The blocker was purely that the device plugin reported "1 GPU" and the scheduler refused to place a second pod. Setting `replicas: 4` makes it report four. It is a scheduling permission, not a hardware feature, which is why the whole lesson runs on a 2 GB laptop GPU.

Four pods, each requesting a whole `nvidia.com/gpu`:

```
GPU-0254fbce-f0d1-a7e6-23db-6b49a0613bfa, 2048 MiB, 5 MiB   (x4)
distinct physical GPUs: 1
```

The identical UUID is the obvious half. The half I did not expect is that **each pod reports the full 2048 MiB**. Not 512. Nobody tells a pod it is sharing.

## So they fight, and all four lose

Four pods, 700 MiB each, on a card with 2048 MiB. The scheduler had already approved all four, because it counted four GPUs and nothing enforces a memory budget.

```
before: free 65 MiB of 1681 MiB
ALLOC 700 MiB FAILED: rc=2 out of memory
pods failed: 4 of 4
```

**Time-slicing partitions time, not memory.** It also provides no fault isolation: a pod that wedges the GPU wedges it for everyone.

Two details from that run are worth more than the failure itself.

**Total reads 1681 MiB, not 2048.** The desktop is using the rest. On a shared card your budget is whatever is left, never the spec sheet.

**One pod saw 1465 MiB free and still failed to allocate 700.** Two reasons, both operational. The free-memory reading is stale the instant you take it, because nothing coordinates between pods. And every CUDA context costs VRAM before it allocates anything, so four contexts on a 2 GB card consume a real fraction before the workload starts.

A 16 GB T4 would need pods ten times larger to teach the same thing. The small card is the better teacher.

## MPS: four times faster, or not at all

If time-slicing is taking turns, MPS is driving at the same time. A daemon runs one shared CUDA context and clients submit into it, so their kernels genuinely run concurrently instead of context-switching.

Whether that helps depends on one question: can a single process already fill the GPU?

With a 2-block kernel on a 14-SM card, where one process uses 2 lanes and leaves 12 empty:

| | launches | vs one client |
|---|---|---|
| 1 client alone | 4823 | reference |
| 4 clients, time-sliced | 4727 | **0.98x** |
| 4 clients, MPS | 19257 | **3.99x** |

The single-client reference is what makes this readable. **Four time-sliced clients achieved the throughput of one.** The driver interleaved their contexts; it never ran them together.

Then the same test with a 256-block kernel that fills the card:

| 4 clients, MPS | 1171 | **1.03x** |
|---|---|---|

MPS bought 9%, not 300%. That is not a failure. **MPS converts idle SMs into throughput, so if you have none, it converts nothing.**

Which is worth stating plainly: a benchmark showing MPS is transformative and a benchmark showing it is pointless are the same benchmark at two kernel sizes. That is exactly how vendor numbers get chosen, and it is why the tooling here runs both.

## Then the week changed subject

With sharing understood, I wrote six alert rules: Xid errors, uncorrectable ECC, temperature, thermal and power throttling, and idle-but-allocated GPUs. Unit-tested them with `promtool`, which needs no cluster, no Prometheus and no GPU. Nine cases, each rule with a positive and a negative.

Then I mutation-tested them, the way the Terraform guardrails in this repo are tested.

Mutation one, making the Xid rule impossible to trigger: caught immediately.

Mutation two: swap the throttle counter for `DCGM_FI_DEV_SM_CLOCK < 1500`. This is **precisely the mistake Week 1 exists to warn about**: alerting on clock speed instead of the violation counter.

It passed the entire suite.

Both throttling tests agreed with the broken rule, for the wrong reasons. On the flat-clock P100 case the bad rule fired and the card really was throttling. On the swinging-clock case, `for: 5m` never held, because the clock kept touching its maximum and resetting the timer.

The case that kills it is an **idle** GPU. A measured idle card sits at **300 MHz** against a 1515 MHz maximum, so `SM_CLOCK < threshold` fires continuously on every idle GPU in the fleet while the violation counter stays flat.

**A surviving mutation means the test suite is weak, not that the mutation is harmless.** Two passing tests that agree with a broken rule are worth less than one that disagrees. I would not have found this by rereading the rules; I found it by trying to break them and failing.

## The thing I was not looking for

Building the dashboard, I checked which DCGM metrics actually exist on the kind lab:

```
3 with data, 5 with none, in this environment
```

Only utilisation and framebuffer. Temperature, Xid, ECC and both throttle counters return **zero series**.

**Five of the six rules I had just written are inert there.** Not broken, not misconfigured. Inert.

And this is the part worth carrying anywhere, GPUs or not:

- a **panel** on a missing metric draws empty axes, which is indistinguishable from a healthy resource reading zero
- an **alert** on a missing metric never fires, which is indistinguishable from a rule with nothing to report

Neither appears as an error in Grafana, Prometheus or Alertmanager. Everything is green. You find out during the incident the rule was written for.

So the dashboard rung produced a check rather than a dashboard. It reads every metric identifier out of both the dashboard and the alert rules, queries Prometheus for each, and prints which have data. On kind, three of eight. **Run it against a real cluster and anything still reading NO DATA is coverage you believe you have and do not.**

## Loaded is not firing, firing is not delivered

Rules being accepted by Kubernetes proves nothing. A short-window copy of the idle-GPU rule:

```
[80s] state=firing
GPUZombieFireDrill  status=active   (x4, one per fake GPU)
```

Reached `firing` in Prometheus, then arrived in Alertmanager, four times, once per simulated GPU. Three separate things verified rather than assumed.

One more trap on the way: the **`release: kps` label is load-bearing**. Without it the PrometheusRule object exists, `kubectl get prometheusrule` lists it happily, and Prometheus ignores it entirely. Present, valid, ignored, which turned out to be this week's recurring shape.

## Which one should you use

| | Partitions | Isolation | Needs |
|---|---|---|---|
| **Time-slicing** | time | none | any GPU, a ConfigMap |
| **MPS** | time, concurrent kernels | none by default | any GPU, a daemon |
| **MIG** | memory **and** SMs | hardware-enforced | A100/H100 |

**Time-slicing buys utilisation, MPS buys throughput, only MIG buys isolation.** If what you actually need is one tenant not hurting another, the first two are the wrong tool no matter how good their numbers look.

MIG I have not run and cannot: no free tier offers an A100 or H100. I can describe the isolation model, and in an interview I will say I have reasoned about it rather than used it. That costs nothing; a bluff costs everything.

## What it cost

**$0.00.** A laptop GPU, a kind cluster, and a Prometheus that has never seen real hardware.

The one paid task left is diffing time-slicing on a real T4, and it is genuinely optional: time-slicing behaves identically there, only the memory wall moves further away.
