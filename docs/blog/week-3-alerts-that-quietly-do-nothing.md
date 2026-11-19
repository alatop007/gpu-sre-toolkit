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

## Update: then I ran it on a real T4

*Run 2026-08-26. Written up 2026-11-15, with two corrections to what I first recorded.*

That last paragraph is half right, and the half that is wrong is the interesting one.

One `g4dn.xlarge`, a Tesla T4, 62 minutes on the meter, **$0.58** billed. Time-slicing behaved exactly as rehearsed: four pods, one UUID, each reporting the full 15360 MiB. Same lie, bigger card. I had called the run a diff and not a discovery, and for time-slicing it was.

Everything around it was not.

### Four of six rules could not fire

The one question I thought needed real hardware was alert coverage. On kind, 3 of 8 metrics have data. I expected a real card to make it 8 of 8 and the check to be a formality.

```
DCGM_FI_DEV_ECC_DBE_VOL_TOTAL    0    alerts              <-- NO DATA
DCGM_FI_DEV_FB_FREE              1    dashboard
DCGM_FI_DEV_FB_USED              1    dashboard
DCGM_FI_DEV_GPU_TEMP             1    dashboard + alerts
DCGM_FI_DEV_GPU_UTIL             1    dashboard + alerts
DCGM_FI_DEV_POWER_VIOLATION      0    dashboard + alerts  <-- NO DATA
DCGM_FI_DEV_THERMAL_VIOLATION    0    dashboard + alerts  <-- NO DATA
DCGM_FI_DEV_XID_ERRORS           0    dashboard + alerts  <-- NO DATA
```

**4 of 8.** One better than a simulator. The exporter was healthy and emitting 20 DCGM metrics. So on a real cluster, with a stock GPU Operator install, the Xid, ECC, thermal and power rules were deployed, valid, selected by Prometheus, and incapable of firing.

Two different causes hide behind those four identical lines.

Three of them, double-bit ECC and both violation counters, are **commented out of the exporter's default field list**. The card has them: Week 1 read every one off a T4 with `dcgmi`. The exporter was never asked. A ConfigMap fixes it, and [`lab/eks/dcgm-metrics.yaml`](../../lab/eks/dcgm-metrics.yaml) takes coverage to **7 of 8**.

The fourth, Xid, **is in the default list**, and stayed empty after I enabled everything. More on that below.

The part that stings is which rules were in the dead column. Week 1's headline lesson was to alert on the throttle counters and never on sampled clocks, measured across three cards and right about all three. Both rules that lesson produced were inert, because `SM_CLOCK` ships by default and `THERMAL_VIOLATION` does not. **The advice was right about the hardware and useless as deployed.** What a GPU can tell you and what your monitoring actually receives are different questions, and I had only asked the first.

The moment `POWER_VIOLATION` started being exported, `GPUPowerThrottling` went `pending`. The counter already read 10,686,883,296 and was climbing. The card had been power capped and nothing had ever said so, because the rule that would have said so had no metric.

### The Xid rule was wrong twice

```
expr: increase(DCGM_FI_DEV_XID_ERRORS[5m]) > 0
```

**The metric is not a counter.** It holds the value of the last Xid, an error code. Xid 13 then Xid 31 "increases" by 18. Xid 31 then Xid 13 reads as a counter reset. Neither number means anything.

**And a healthy card exports no series at all.** The exporter drops fields DCGM returns blank, so the series springs into existence at the fault, already holding its code. `increase()` needs two samples in its window. At the moment that matters it has one, and by the time it has two they are equal.

The promtool suite passed the whole time. I had written the input, `0 0 0 1 1 1`, a series sitting at zero and stepping to one. No card produces that shape. **A test whose input you invented can only check the rule against your own belief about the metric**, and mine was wrong.

It is `DCGM_FI_DEV_XID_ERRORS > 0` now, with a case in the shape the card produces, using promtool's missing-sample marker:

```yaml
values: '_ _ _ 31 31 31 31 31'
```

Restore `increase()` and exactly that case fails with `got:[]`. That empty result is the bug, printed.

One honest limit. The eighth metric cannot be verified without inducing a real Xid, so this rule is correct by construction and by test and has **never been seen firing against live data**. I will not call that Xid coverage.

### The test that never ran its experiment

First run on the T4: all four oversubscription pods **Succeeded**, at what the manifest called 138%. The same manifest killed 4 of 4 on the laptop.

The logs said `ALLOC 5300 MiB OK`, and every pod's free memory dropped by exactly **1204 MiB**.

```
5300 MiB               = 5,557,452,800 bytes
5,557,452,800 mod 2^32 = 1,262,485,504 bytes = 1204 MiB
```

`cuMemAlloc_v2` called through `ctypes` with no `argtypes`, so the size crossed as a 32-bit integer. The job asked for 5300 MiB, got 1204, and the call returned success. Four of those is **32% of the card**, not 138%. The test passed because it never ran the experiment.

It could not have failed on the laptop. 700 MiB is under 4 GiB, so nothing wraps. **The small card was not a smaller version of the big one. It was below the threshold where the defect exists.** That is a different thing from a rehearsal being unlucky, and it is the limit I would now check for first: not "is this rig smaller" but "is there a number this rig cannot reach".

Fixed, and the job now prints what the card gave up rather than what it was asked for. The real result is **2 of 4 dead**: 15095 MiB usable, two allocations fit, the third and fourth cannot.

Which also corrects the laptop's 4 of 4. A CUDA context costs about 102 MiB on the T4, under 1% of the card. On a 2 GB card four contexts eat a real fraction before any allocation is attempted, so I could not tell "oversubscribed" from "context overhead ate the card". Right verdict, partly the wrong evidence.

### A label that changes when you turn sharing on

```
GPU=4   PRODUCT=Tesla-T4-SHARED   STRATEGY=time-slicing   REPLICAS=4
```

The GPU Operator renames `nvidia.com/gpu.product` under time-slicing. The hand-patched plugin on kind does not. So a `nodeSelector` on `Tesla-T4` stops matching the moment sharing is enabled, and the symptom is a Pending pod with no useful event. I had written down, as settled, that matching the fake GPU's product string to a real T4 means selectors survive the move to real hardware. They survive the move. They do not survive time-slicing.

### A good rehearsal and a bad oracle

The free rung earned its keep twice inside the paid hour. That morning `make dashboard-check` had printed a confident `0 with data, 8 with none` on a cluster where nothing was being scraped yet, which is exactly what a broken exporter prints. I added a guard that checks target health first and refuses to answer. It then fired **on the paid cluster**, in the window after an operator restart, and stopped me concluding the metrics fix had failed. And none of Week 2's four install failures came back.

What the rehearsal could not do was tell me the answer. It predicted time-slicing correctly and was wrong, or silent, about coverage, the Xid rule, the allocator and the label. Rehearse so that the paid hour is spent on findings instead of typos. Do not rehearse instead of looking.

### Two things I recorded wrong, and one more hole

**The exporter does not omit Xid.** My notes said the default field list leaves out all four missing metrics. Three, yes. `DCGM_FI_DEV_XID_ERRORS` is in the default list at the version I ran (dcgm-exporter 4.6.0-4.8.3). It had no data for the other reason, the blank value, and I had filed two causes under one because they printed the same line. Which is the finding of this whole post, committed by its author while writing it up.

**The power counter is in nanoseconds.** I wrote 10.7e9 us. nvidia-smi prints these counters in microseconds; DCGM exports them in nanoseconds, and the exporter's own help text says so. In microseconds that reading is three hours of throttling on a node that had existed for 45 minutes. It is 10.7 seconds. The sanity check that would have caught it is one division.

It also leaves a loose end rather than tying one off. Week 1's T4, a different instance, read 0 us through a 60 second burn at 69 W of its 70 W limit. Two T4s, two tools, two answers, and I do not yet know which difference matters.

**And the suite was still weak.** Mutation testing the rules by hand had found one escape, and I trusted the suite afterwards. Turning the exercise into a target, `make alert-mutate`, found that **9 of 28** mutations survived. The worst: deleting `GPUPowerThrottling` outright passed every test, because the one rule that went pending on real hardware was the one rule with no test case. It runs in CI now, at 27 killed and 1 accepted with a written reason.

One for whoever runs this next. dcgm-exporter 4.9.0, released 2026-11-06, renames seven of these eight metrics and changes their units. The GPU Operator is pinned here for that reason. Unpinned, the next upgrade installs cleanly and leaves every one of these rules matching nothing, green.

### What the update cost

**$0.58**, billed, before tax. On-demand, because spot had no capacity again: three paid sessions, three different answers on spot. None, some, none.

The bill had one more thing to say. The GPU node was up for **16 minutes** across three launches and cost $0.14. Pulling the GPU Operator, CUDA and Prometheus images through the NAT gateway cost **$0.18** in data processing, plus $0.05 to cross from the node's availability zone to the NAT's. The largest line on the session was not the GPU. My estimate had priced every hour and not a single byte, and came out within two cents anyway, because it also guessed the GPU was up for 45 minutes. Two errors that cancel are still two errors.
