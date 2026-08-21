# Week 1: the GPU was already broken and nobody had noticed

The plan for Week 1 was to rent a T4, install the NVIDIA driver stack by hand, break it on purpose, and write down what each layer does. About three hours, roughly $0.75.

Two things went wrong with that plan, and both were more useful than the plan.

The first: I did not need to rent anything. The laptop this is all being written on has a **GeForce MX450**. Turing, compute capability **7.5**, the same as a T4. Nobody had checked. The roadmap called the rented box "irreplaceable" and an architecture decision record repeated the reasoning, both written without anyone running `lspci`.

The second: before I could break the driver stack deliberately, I found it had been broken for four days.

## Three failures, one apt transaction

```
$ nvidia-smi
Failed to initialize NVML: Driver/library version mismatch
NVML library version: 580.173
$ echo $?
18
```

Exit code **18**, not 1. A health check testing `-eq 1` sails straight past this.

The kernel module loaded in memory was `580.159.03`. The module on disk, and every userspace library, was `580.173.02`. An upgrade had replaced one half of the driver while the other half stayed resident, because nothing had rebooted. That is failure one, and it is ordinary.

Failure two was underneath it. A CDI spec is a snapshot of exact file paths, written once:

```
$ grep -oE '\.so\.[0-9]{3}\.[0-9.]+' /var/run/cdi/nvidia.yaml | sort -u
.so.580.159.03
$ ls /usr/lib/x86_64-linux-gnu/*.so.580.159.03 | wc -l
0
```

Every one of the 29 libraries the spec declared was gone.

Failure three was hiding failure two. The spec also mounted `/run/nvidia-persistenced/socket`, because that daemon was running when the spec was generated. It had since stopped. **Container creation aborts on the first unsatisfiable mount**, so that socket was the only error I could see. The 29 missing libraries were queued behind it. A stale spec does not tell you everything wrong with it. It tells you one thing, and you fix your way down the list.

## The part that makes this interesting

There is a systemd unit whose entire job is preventing failure two. `nvidia-cdi-refresh.service` was installed, enabled, and path-triggered on exactly the files an upgrade touches. It fired correctly.

```
21:23:21  nvidia-cdi-refresh.service: Failed with result 'exit-code'
21:23:21  sh[208317]: Failed to initialize NVML: Driver/library version mismatch
          ... restart counter is at 4 ...
21:23:27  nvidia-cdi-refresh.service: Start request repeated too quickly
```

Regenerating a CDI spec requires NVML. NVML was what the upgrade broke. **The mechanism that prevents a stale spec cannot run during the window in which the spec goes stale.** Its trigger fires at package-install time; the condition it needs is only restored by the reboot that comes later. It burned its restart limit in six seconds, gave up, and never tried again.

Nothing surfaced. It appears in `systemctl --failed` and nowhere else, and nobody reads that on a laptop.

The design is not wrong. It has a hole exactly the width of the problem it exists to solve.

## Legacy and CDI, made visible by being broken

On a healthy machine, the difference between the old hook and CDI is a claim in documentation: one rediscovers devices on every container start, the other reads a spec written once. Both work, so you take it on faith.

A broken NVML makes it visible, because the two paths fail in different places:

| Invocation | Fails at |
|---|---|
| `--device nvidia.com/gpu=all` | the stale socket mount |
| `--gpus all` | the stale socket mount, byte for byte |
| `--runtime=nvidia -e NVIDIA_VISIBLE_DEVICES=all` | **NVML init** |

Generating a spec has to talk to the driver, so a mismatch kills it instantly. *Reading* one does not, so it sails past NVML and dies later on a path that has since moved.

Note the middle row. `--gpus all` is not the legacy path on a modern setup. `mode = "auto"` routes it to the pre-generated CDI spec, and it produced an error identical to `--device`. Later, timings landed within a millisecond of each other, and when I deleted the hook binary both produced the same failure. Three independent confirmations that a flag everybody describes as "the legacy one" is not.

Reading a spec costs **+37 ms** per container start. Generating one costs **+165 ms**. Roughly 4x, about 130 ms per start, measured over 15 runs each with failures counted.

Which brings me to the number I nearly published.

## A benchmark that measured nothing

The first timing run said 8 ms. I almost wrote it down.

My shell is zsh, which does not word-split unquoted `$args`. So `--device nvidia.com/gpu=all` arrived as a single argument, docker rejected it instantly, and `2>/dev/null` ate the complaint. I was measuring how fast docker refuses a malformed flag, and calling it a cold start.

A benchmark that suppresses stderr and never checks exit codes measures failure speed. The rewrite prints `failures=0` next to every number, which is the only reason the ones above are worth anything. The same script would have behaved correctly under bash, so "works on my machine" would have hidden it too.

## The finding with nothing to do with GPUs

Reinstalling the toolkit failed:

```
E: Unable to locate package nvidia-container-toolkit
```

Four apt repositories had been silently disabled for four days, renamed so apt would ignore them:

```
nvidia-container-toolkit.list.distUpgrade
redis.list.distUpgrade
cuda-ubuntu2404-13-3-local.list.distUpgrade
antigravity.list.distUpgrade
```

apt reads `*.list` and `*.sources`. A `.distUpgrade` suffix is invisible to it. That rename is what Ubuntu's release-upgrader does to third-party repos, and `/var/log/dist-upgrade/` had logs from the same minute.

It was not a release upgrade. Still 24.04. The log shows the real trigger: the driver upgrade created a broken dependency against the installed kernel-module packages, apt invoked the dist-upgrade problem resolver to untangle it, and **that machinery disabled every third-party repo as a side effect**. It never put them back.

No warning. No complaint from `apt update`. I found out by accident, four days later, because an unrelated experiment needed to install from one of them. On a fleet that is a patching and supply-chain gap triggered by a routine driver upgrade, and no dashboard would show it.

It is the most portable thing I learned this week and it is not a GPU problem.

## What the paid box was actually for

I still rented the T4, and it earned its place, just not for the reason planned.

Layers 1 to 3 behave identically on any Turing card, so all of that happened on the laptop for **$0**. What a datacenter card has that a laptop does not is DCGM. On Kaggle's free tier, `nv-hostengine` starts and then cannot serve inside an unprivileged container, so **all nine field IDs report NOT SUPPORTED for permission reasons rather than hardware ones**. That is the same constraint that makes `dcgm-exporter` need explicit privileges as a DaemonSet, met early and free.

With root on a real T4, the same sweep returned **9 of 9**, including tensor-core activity, which cannot exist on an MX450 at all.

The session cost **$0.66** for 75 minutes, and **31 of those minutes were `apt` installing a driver**. On a three-hour GPU Day that is 17% of the meter gone before anything interesting happens. `ubuntu-drivers install --gpgpu` also chose a driver branch nobody asked for, pulled a kernel the box was not running, and installed a package that ships no `nvidia-smi`. Name your packages explicitly.

Spot capacity was unavailable in **every** availability zone that day, for two instance sizes, while the pricing API cheerfully quoted prices for all five. A price is not an offer. It ran on-demand instead, a separate capacity pool, for about 4% more than spot had been quoting anyway.

## Clocks lie about throttling, in both directions

The plan said: run a load test, watch the card thermally throttle, record the clock drop.

On the laptop, 60 seconds at 99% SM utilisation took the GPU from 48 C to 71 C against a 94 C threshold. The clock swung between 1170 and 1515 MHz, which is exactly the shape people screenshot as throttling.

```
SW Thermal Slowdown : 0 us
SW Power Capping    : 0 us
```

Zero. Not throttled at all. The variance is ordinary boost behaviour.

On a Kaggle P100, the opposite. The clock sat at **1328 MHz with no variation whatsoever**, across two separate runs, and the counters read **468,799 µs** and **548,337 µs** of power capping.

A dashboard built on sampled clocks gives a false positive on one card and a false negative on the other. **Alert on the throttle counters.** They are cumulative microsecond counters and unambiguous; a clock trace cannot distinguish throttling from boost.

The T4 later added a third behaviour: 0 µs, like the laptop. So "flat clock plus heavy capping" is a P100 property, not a datacenter one. Three cards, three behaviours, and the counters were right every time.

## The claims I got wrong

Four things I believed at the start turned out to be false, and three of them were mine:

**The paid box was irreplaceable.** It was not. Compute capability 7.5 is 7.5.

**`cuda-compat` forward compatibility is datacenter-only.** I wrote that into the plan. Then CUDA 13.3 ran on a 580 driver whose ceiling is 13.0, on a GeForce, with `cudaDriverGetVersion` reporting 13030 and device enumeration succeeding. NVIDIA does not *support* it there. Unsupported turned out not to mean non-functional.

**Purging `nvidia-container-toolkit` demonstrates what breaks without the toolkit.** That package contains exactly one file, the legacy hook, and nothing on a CDI-era machine calls it. Purging it broke nothing. The real dependency is `nvidia-container-toolkit-base`.

**`nvidia-smi` in a container tells you about the image.** It does not. It is the host's binary, one of five injected at container start. Testing CUDA compatibility with it tests the driver twice.

## The number that answers the question

The exit criterion for the week was to explain out loud why the container toolkit exists. Here is the version with evidence in it.

Same `ubuntu` image, one flag apart:

| | no flag | `--device nvidia.com/gpu=all` |
|---|---|---|
| `/dev/nvidia*` | No such file | **5 device nodes** |
| nvidia libraries | 0 | **55** |
| binaries | 0 | **5** |

Fifty-five libraries and five device nodes, appearing inside an image that contains no NVIDIA anything.

A driver is two halves that must match exactly: a kernel module on the host, and userspace libraries that programs link against. A container gets its own `/usr/lib`, so it cannot see the host's half. It cannot ship its own either, because the image has no idea which driver the host will run, and a mismatch is the failure this post opens with. So the toolkit injects the host's own driver userspace at container start. They match by construction rather than by luck.

The split worth remembering: **the CUDA driver comes from the host, the CUDA runtime lives in the image.** That is why a CUDA 13.3 image runs on a 580 driver, and why `nvidia-smi` inside a container answers a question you did not ask.

## What it cost

**$0.66.** Everything else was free: a laptop GPU nobody had checked for, and 30 GPU-hours a week from Kaggle.

The reference, every failure with its real error string, and reproductions for each claim: [docs/driver-stack.md](../driver-stack.md).
