# GPU stack cheatsheet: who provides what, and what breaks without each

Written from failures I caused or hit on 2026-08-17, on a GeForce MX450 (Turing, sm_75,
2 GB) with driver 580.173.02, container toolkit 1.20.0, Docker 29.7.2. Every error string
here is one I actually saw. Numbers are measured, not quoted.

## The four layers

| # | Layer | Provided by | Lives in | Check it |
|---|---|---|---|---|
| 1 | Kernel driver `nvidia.ko` | `linux-modules-nvidia-580-open-*` | kernel, `/dev/nvidia*` | `cat /proc/driver/nvidia/version` |
| 2 | Userspace driver libs (`libcuda`, `libnvidia-ml`) | `libnvidia-compute-580` | `/usr/lib/x86_64-linux-gnu/` | `readlink -f .../libnvidia-ml.so.1` |
| 3 | Container toolkit | `nvidia-container-toolkit-base` + `libnvidia-container1` | `nvidia-ctk`, `nvidia-cdi-hook`, `nvidia-container-runtime` | `docker run --rm --device nvidia.com/gpu=all ubuntu nvidia-smi -L` |
| 4 | Device plugin | `nvidia-device-plugin` / GPU Operator | in-cluster DaemonSet | `kubectl get node -o jsonpath='{..allocatable}'` |

Layers 1 and 2 must be the **same version**. Layer 3 is the only one that puts anything
inside a container. Layer 4 only tells Kubernetes a number; it injects nothing.

**The kind lab (`fake-gpu-operator`) fakes layer 4 and only layer 4.** No NVML to mismatch,
no spec to go stale. Correct for dashboards, manifests and scheduling. Useless for anything
below layer 4.

## What layer 3 actually does, in one number

Same `ubuntu` image, one flag apart:

| | no flag | `--device nvidia.com/gpu=all` |
|---|---|---|
| `/dev/nvidia*` | No such file | **5 nodes** |
| libraries | 0 | **55** desktop driver, **19** headless server driver |
| binaries | 0 | **5** |
| `nvidia-smi` | absent | `/usr/bin/nvidia-smi` |

**The library count is a property of the host driver, not the toolkit.** Measured with the
same toolkit 1.20.0 on both: 55 on a laptop running a desktop driver, **19** on an EC2 T4
running `nvidia-headless-no-dkms-595-server-open`. The desktop stack adds `libGL`, `libEGL`,
`libGLX`, Vulkan and the Wayland/GBM pieces, none of which a headless server installs. If you
are sizing an image or auditing what lands in a container, count on the host you actually
deploy to.

The 5 device nodes: `nvidia0` (the GPU), `nvidiactl` (control), `nvidia-uvm` and
`nvidia-uvm-tools` (unified memory), `nvidia-modeset` (display). The 5 binaries:
`nvidia-smi`, `nvidia-persistenced`, `nvidia-debugdump`, and the two MPS ones.

`libcuda.so.580.173.02` alone is **96 MB**, and arrives as a symlink chain:

```
libcuda.so -> libcuda.so.1 -> libcuda.so.580.173.02
```

That chain is the version matching made visible. The container links against the generic
`libcuda.so.1`; the toolkit points it at whatever the host actually runs.

**Dozens of files plus device nodes**, injected into an image containing no NVIDIA anything.
That is the whole answer to "why does the container toolkit exist." The exact count depends on
the host driver flavour, so quote it as "55 on this laptop" rather than as a constant.

## Failure catalogue: error string to layer

| Error | Layer | Cause | Fix |
|---|---|---|---|
| `Failed to initialize NVML: Driver/library version mismatch` (exit **18**) | 1 vs 2 | module in memory older than userspace libs, upgrade without reboot | reboot |
| `failed to fulfil mount request: open /run/nvidia-persistenced/socket` | 3 | spec declares a socket whose daemon has stopped | regenerate spec, or start the daemon |
| `fork/exec /usr/bin/nvidia-cdi-hook: no such file` | 3 | `nvidia-container-toolkit-base` missing | reinstall it |
| `exec: "nvidia-container-runtime": executable file not found in $PATH` | 3 | same package missing, `--runtime=nvidia` path | reinstall it |
| `failed to generate CDI spec for mode "auto": ... failed to initialize NVML` | 3 depending on 2 | generate-at-start path, broken NVML underneath | fix layer 1/2 first |
| CDI spec references `.so.<old version>`, none exist on disk | 3 | driver upgraded, spec not regenerated | `nvidia-ctk cdi generate` |
| `E: Unable to locate package nvidia-container-toolkit` | apt, not GPU | repos renamed `*.list.distUpgrade` by apt's dist-upgrade resolver | rename back to `.list`, `apt update` |
| pod `Pending`, `nvidia.com/gpu` not allocatable | 4 | device plugin absent or crashlooping | check the DaemonSet |

**Container creation aborts on the first unsatisfiable mount.** A stale spec reports one
problem at a time, so fixing one error just reveals the next. Do not assume the first error
is the only one.

## Diagnose bottom up, always

```bash
cat /proc/driver/nvidia/version          # 1: loaded module
modinfo -F version nvidia                # 1: module on disk. must match the above
nvidia-smi                               # 1+2: exit 0, or 18 for a mismatch
nvidia-ctk cdi list                      # 3: spec parses, devices enumerate
docker run --rm --device nvidia.com/gpu=all ubuntu nvidia-smi -L   # 3: injection works
docker run --rm ubuntu true              # control: is docker itself fine?
kubectl describe node | grep nvidia.com  # 4: does k8s see any
```

The control matters. When containers fail, prove docker is not the problem before blaming
the GPU stack.

## Two paths, and why `--gpus all` is not the legacy one

`mode = "auto"` in `/etc/nvidia-container-runtime/config.toml` resolves `--gpus all` to the
**pre-generated CDI spec**, not the legacy hook. Confirmed three independent ways: identical
success output, timings within 1 ms, and byte-identical error text when the hook was
deleted. `NVIDIA_CONTAINER_RUNTIME_MODE=legacy` as an env var does **not** override it.

The genuinely different pair is read-a-spec against generate-a-spec:

| Invocation | Mechanism | Median cold start | vs plain container |
|---|---|---|---|
| (no GPU) | control | 207 ms | baseline |
| `--device nvidia.com/gpu=all` | reads existing spec | 244 ms | **+37 ms** |
| `--gpus all` | reads existing spec | 245 ms | +38 ms |
| `--runtime=nvidia -e NVIDIA_VISIBLE_DEVICES=all` | generates spec now | 372 ms | **+165 ms** |

15 runs each, image already local, failures counted. Generating costs **3 to 5x** what reading
costs, on the order of 130 ms per container start. Re-measured a second time as +48 and
+170 ms, so the ordering is solid and the exact ratio moves.

The mechanism difference shows up as more than latency: generating needs NVML at every
container start, so a driver mismatch kills it immediately. Reading does not, so it gets
past NVML and fails later on a path that has since moved.

## The spec is a snapshot, and that is the whole risk

`nvidia-ctk cdi generate` writes exact versioned paths (`libcuda.so.580.159.03`) and mounts
for whatever exists at that moment, including `/run/nvidia-persistenced/socket`. Anything
that changes underneath invalidates it silently.

**`nvidia-cdi-refresh.service` exists to prevent this, and has a hole exactly the width of
the problem.** It is path-triggered on `/lib/modules/%v/modules.dep` and `/usr/bin/nvidia-ctk`.
On a driver upgrade it fires at package-install time, tries to regenerate, and fails, because
regenerating requires NVML and NVML is what the upgrade just broke. Five restarts in six
seconds, then systemd gives up. Silent for as long as you go without rebooting.

- `/var/run/cdi/` is tmpfs, so it dies at reboot and gets regenerated. Self-healing.
- `/etc/cdi/` persists, which sounds better and is worse: it **outlives the reboot that
  would have fixed it**. Do not hand-write a spec there and leave it unmanaged.
- Check after any driver upgrade: does the spec's version match `modinfo -F version nvidia`?

## Things that look like tests and are not

- **`nvidia-smi` inside a container tests the host, twice.** The binary is the host's,
  injected by layer 3. It tells you nothing about the image's CUDA version.
- **`NVIDIA_REQUIRE_CUDA` is not enforced** on a CDI-era setup. A `cuda>=13.3` image ran on
  a driver offering 13.0, on all three paths, with `disable-require = false`. That guard is
  gone and nothing warns you.
- **A clock dip is not throttling.** 60s at 99% SM util went 48 C to 71 C against a 94 C
  slowdown threshold, clock wobbling 1170 to 1515 MHz, and `SW Thermal Slowdown` counted
  **0 us**. Alert on the counters, which are cumulative and unambiguous, never on sampled
  clocks, which cannot distinguish throttling from boost.
- **Memory utilisation is not "GPU busy".** A register-resident kernel pins the SMs at 99%
  and leaves memory util at **0%**. A panel keyed on memory util shows an idle GPU.
- **A benchmark that hides stderr measures failure speed.** Mine reported 8 ms cold starts
  until I noticed zsh does not word-split unquoted `$args`, so docker was rejecting a
  malformed flag instantly and `2>/dev/null` ate the message. Count failures next to every
  timing.

## CUDA version rules

Driver 580.173.02 reports a ceiling of **CUDA 13.0** in the `nvidia-smi` header.

- **Minor-version compatibility:** any CUDA 12.x runtime runs on any driver supporting 12.0.
  Same within 13.x. This is the normal case and needs nothing special.
- **Forward compatibility:** images ship `cuda-compat-<ver>` providing a `libcuda` *newer
  than the installed kernel driver*, and `cuda-compat-mode = "ldconfig"` puts it ahead of the
  injected host library:
  ```
  libcuda.so.1 => /usr/local/cuda-13.3/compat/libcuda.so.1   <- wins
  libcuda.so.1 => /lib/x86_64-linux-gnu/libcuda.so.1         <- host 580.173.02
  ```
  Measured: CUDA **13.3** on a **580** driver gave `cudaDriverGetVersion=13030` and
  `cudaGetDeviceCount err=0`, and a hand-written PTX kernel JITed and ran. On a **GeForce**,
  which NVIDIA does not support for this. Unsupported is not the same as non-functional, so
  do not rely on it and do not claim it fails.
- To test properly, call the image's own `libcudart`, not `nvidia-smi`:
  ```bash
  python3 -c "
  import ctypes,glob; rt=ctypes.CDLL(glob.glob('/usr/local/cuda/lib64/libcudart.so.1*')[0])
  v=ctypes.c_int(); rt.cudaDriverGetVersion(ctypes.byref(v))
  n=ctypes.c_int(); print('driver',v.value,'err',rt.cudaGetDeviceCount(ctypes.byref(n)))"
  ```
  `err=0` works, `err=35` is `cudaErrorInsufficientDriver`.

## Generating load with no toolchain

No `nvcc`, and a CUDA devel image is several GB. Not needed: the driver API JITs PTX, so
`ctypes` plus `libcuda.so.1` is enough. Hand-write PTX for `sm_75`, `cuModuleLoadData` to
JIT, `cuLaunchKernel` on repeat. 256x256 threads of unrolled FMA gave 99% SM util and 122
launches in 60s. Script: `scripts/gpu-burn.py`, run with `make gpu-burn`.

## What this card cannot tell you

`power.draw`, `power.limit` and `temperature.memory` all return **N/A** on the MX450, and
`nvidia-smi dmon` shows `-` for `pwr` and `mtemp`. ECC and MIG are `N/A`. The power cap
renders as a nonsense `5001W`. So any power or memory-thermal panel is unbuildable on
consumer kit, and anything alerting on power here alerts on noise.

DCGM is a datacenter tool and needs both a datacenter card and privileges. Kaggle looked
like the free answer and was not: its API assigns a **P100**, not the T4 the notebook UI
offers, and `nv-hostengine` starts and then cannot serve inside an unprivileged container,
so all nine fields read `NOT SUPPORTED` for permission reasons. With root on a real T4
(`make gpu-box`) the same sweep returned **9 of 9**, including tensor-core activity.


## Prove it: break each layer on purpose

Every claim above came from a failure, but a reader has only my word for that. `docs/testing.md`
mutation-tests the Terraform guardrails for the same reason: an assertion you have never seen
fail is decoration. These are the equivalent for the driver stack.

Each one is reversible and none costs money. Do them on a machine you can afford to reboot.

### Layer 1 against layer 2, without breaking anything

The mismatch itself cannot be faked safely, because the loaded module cannot be swapped while
the display is using it. So watch for it rather than stage it:

```bash
[ "$(modinfo -F version nvidia)" = "$(grep -oE '[0-9]{3}\.[0-9]+\.[0-9]+' /proc/driver/nvidia/version | head -1)" ] \
  && echo "driver ok" || echo "MISMATCH: reboot pending"
```

Run it after any driver upgrade. That one line is the whole of the mismatch failure, and it is
the check that would have caught ours four days earlier.

### Layer 3: make the spec stale

`/var/run/cdi/` is tmpfs, so a reboot undoes anything here.

```bash
sudo cp /var/run/cdi/nvidia.yaml /tmp/spec.bak
sudo sed -i "s/$(modinfo -F version nvidia)/000.000.00/g" /var/run/cdi/nvidia.yaml
docker run --rm --device nvidia.com/gpu=all ubuntu nvidia-smi -L     # read the error
sudo cp /tmp/spec.bak /var/run/cdi/nvidia.yaml                       # recover
```

**Expect:** a failure naming one path that no longer exists, not a list of them. Container
creation aborts on the first unsatisfiable mount, which is why a stale spec reports its
problems one at a time.

### Layer 3: break a mount the spec depends on

```bash
grep -c persistenced /var/run/cdi/nvidia.yaml        # 4 references on this machine
sudo systemctl stop nvidia-persistenced
docker run --rm --device nvidia.com/gpu=all ubuntu nvidia-smi -L
sudo systemctl start nvidia-persistenced             # recover
```

**Expect:** `open /run/nvidia-persistenced/socket: no such file or directory`. The spec mounts
that socket because the daemon was alive when the spec was generated. This is the clearest
demonstration that a spec is a **snapshot**, not a description.

### Layer 3: find out which package actually matters

Predict before you run. Most people, including me, guess wrong.

```bash
dpkg -L nvidia-container-toolkit          # how many files do you expect?
```

**One.** `/usr/bin/nvidia-container-runtime-hook`, the legacy hook. Everything the working
paths need is in `nvidia-container-toolkit-base`.

```bash
ls /etc/apt/sources.list.d/*.distUpgrade   # CHECK FIRST or you cannot reinstall
sudo apt purge -y nvidia-container-toolkit
docker run --rm --device nvidia.com/gpu=all ubuntu nvidia-smi -L   # still works

sudo apt purge -y nvidia-container-toolkit-base
docker run --rm --device nvidia.com/gpu=all ubuntu nvidia-smi -L   # now it does not
docker run --rm ubuntu true                                        # control: docker is fine
sudo apt install -y nvidia-container-toolkit                       # pulls -base back
```

**Expect:** purging `nvidia-container-toolkit` breaks nothing on a CDI setup, and purging
`-base` gives `fork/exec /usr/bin/nvidia-cdi-hook: no such file or directory`. `--gpus all`
gives the **identical** error, which is the third proof that it is not the legacy path.

The control matters. Without it you cannot tell a GPU failure from a broken docker.

### Reproduce the timings

Run it under **bash**. zsh does not word-split unquoted `$args`, so the flags arrive as one
argument, docker rejects them instantly, and with stderr hidden you measure how fast docker
refuses a malformed flag. Mine read 8 ms that way, which is nonsense. Count failures next to
every number:

```bash
bash -c '
bench() { local n="$1"; shift; local -a t=(); local f=0
  for _ in $(seq 15); do s=$(date +%s%N)
    docker run --rm "$@" ubuntu true >/dev/null 2>&1 || f=$((f+1))
    e=$(date +%s%N); t+=( $(( (e-s)/1000000 )) ); done
  printf "%s\n" "${t[@]}" | sort -n | awk -v n="$n" -v f="$f" "{a[NR]=\$1}
    END{printf \"  %-20s median %4d ms  failures=%s\n\", n, a[int((NR+1)/2)], f}"; }
bench "control"
bench "cdi --device" --device nvidia.com/gpu=all
bench "--gpus all"   --gpus all
bench "generate now" --runtime=nvidia -e NVIDIA_VISIBLE_DEVICES=all
'
```

**Expect** `--device` and `--gpus all` within a few ms of each other, and the generate path
**3 to 5x** the overhead of the read path. Two runs on the same machine gave +37/+165 ms and
+48/+170 ms, so treat the ratio as a shape rather than a constant. What is stable is the
ordering and the size of the gap, not the third digit. If the first two differ meaningfully, check
`grep '^mode' /etc/nvidia-container-runtime/config.toml`: they are only the same path because
`mode = "auto"` makes them so.

### Load and throttling

```bash
make gpu-burn BURN_SECONDS=60 &
nvidia-smi dmon -s puct -c 65
nvidia-smi -q -d PERFORMANCE | sed -n '/Clocks Event Reasons/,/^$/p'
```

**Expect** the clock to move and the throttle counters to stay at 0 us on a card with thermal
headroom. That combination is the point: the clock trace looks like throttling and the counters
say it is not.

On a datacenter card the reverse happens, and it reproduces. Two independent runs of
`make kaggle-probe` on a P100, hours apart:

| | run 1 | run 2 |
|---|---|---|
| launches in 60s | 373 | 373 |
| SM clock under load | **1328, zero variation** | **1328, zero variation** |
| GPU temp | 41 to 52 C | 43 to 54 C |
| `SW Power Capping` | **468,799 us** | **548,337 us** |

The clock was perfectly flat both times and told you nothing both times. The counter caught it
both times, at magnitudes 17% apart. That is the argument for alerting on counters in one
table: the metric that looks stable is the one that is blind, and the metric that varies is the
one that is measuring.

## The exit criterion, answered

Three questions, said out loud with no notes. These are the answers, in the form worth
saying in an interview.

### Why does the container toolkit exist?

An NVIDIA driver is **two halves that must be the same version**: the kernel module
`nvidia.ko` on the host, and the userspace libraries (`libcuda`, `libnvidia-ml`) that
programs actually link against. A container gets its own `/usr/lib`, so it cannot see the
host's userspace half. It cannot ship its own either, because the image has no idea which
driver the host will be running, and a mismatch is a hard failure.

So the toolkit injects **the host's own driver userspace into the container at start**:
5 device nodes, 55 libraries, 5 binaries. They come from the same install as the loaded
kernel module, so they match by construction rather than by luck.

**The architectural split that makes it make sense:** the CUDA **driver** (`libcuda`) comes
from the host and is version-locked to the kernel module. The CUDA **runtime** (`libcudart`,
`nvcc`) lives in the image, and that is what `nvidia/cuda:13.3.1` actually ships. That split
is why a CUDA 13.3 image runs on a 580 driver, and why `nvidia-smi` inside a container tells
you nothing about the image: it is one of the 5 injected host binaries.

One sentence: containers are meant to be host independent, GPU drivers are inherently host
coupled, and the toolkit is the adapter that resolves the contradiction.

### Name two things that break without it

**No device nodes.** `ls /dev/nvidia*` returns No such file. Every CUDA call ultimately opens
`/dev/nvidiactl` and `/dev/nvidia0`, and the cgroup device controller would deny it even if
the paths existed. Not degraded, absent.

**No driver libraries.** Zero of the 55. Anything linked against CUDA dies at **load time**,
before `main()`, with `libcuda.so.1: cannot open shared object file`. A dynamic linker
failure, not a runtime error you can catch.

Worth distinguishing a third, which we caused by purging `nvidia-container-toolkit-base`:
`fork/exec /usr/bin/nvidia-cdi-hook: no such file`. The first two are *no GPU inside a
running container*. That one is *no container at all*. The control (`docker run ubuntu true`)
kept working, which is what proved the breakage was GPU specific rather than docker being
broken.

### What does CDI change, and what does that stop breaking?

Legacy: `nvidia-container-runtime` calls `nvidia-container-cli` on **every container start**,
which inits NVML to discover devices, decides which of the 55 libraries to mount, mounts
them, and pokes the cgroup allow list. Vendor specific code in the critical path.

CDI: a spec written **once** declares every node, mount and hook as **data**. The runtime
reads it and applies it. It is a CNCF standard, so one generic mechanism serves docker,
containerd, podman and cri-o, and any vendor.

What changes, measured:

- **Discovery moves from per start to once.** Read a spec +37 ms, generate one +165 ms.
  4.5x, about 128 ms per container start.
- **Start stops depending on a healthy driver.** Proved by accident: with NVML broken, the
  generate path died at `failed to initialize NVML`, and the read path got past NVML entirely
  and failed later on a stale path.
- **It becomes inspectable.** `less /var/run/cdi/nvidia.yaml` shows exactly what will be
  injected before anything runs. Legacy behaviour lived in compiled code.

**And the honest other half.** CDI does not remove the failure, it **moves** it. The spec is
a snapshot, and it rots: a driver upgrade left it pinning 0 of 29 libraries that still
existed, a stopped `nvidia-persistenced` left it mounting a socket that was gone, and
`nvidia-cdi-refresh.service` could not fix either because regenerating needs the NVML the
upgrade had just broken.

So CDI trades *rediscovery cost plus an NVML dependency on every start* for *a cached
snapshot that can go stale*. It stops things breaking at **start time** and starts them
breaking at **upgrade time**. A better trade, because start time is continuous while upgrade
time is occasional and schedulable, but a trade and not a free win.
