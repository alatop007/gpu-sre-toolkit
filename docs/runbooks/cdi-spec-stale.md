# GPU container fails to start, host `nvidia-smi` is fine

The giveaway is the asymmetry: the host sees the GPU perfectly and the container cannot start at all. That splits the problem to layer 3 immediately, because layers 1 and 2 have already proven themselves.

A CDI spec is a **snapshot** of exact paths at the moment it was generated. It has no version stamp, no self-check, and nothing warns you when it stops matching reality.

## Symptoms

Any of these, from `docker run --rm --device nvidia.com/gpu=all ...`:

- `failed to fulfil mount request: open /run/nvidia-persistenced/socket: no such file or directory`
- `error running createContainer hook #0: fork/exec /usr/bin/nvidia-cdi-hook: no such file or directory`
- a mount error naming a versioned library path such as `libcuda.so.580.159.03`
- `failed to generate CDI spec for mode "auto": ... failed to initialize NVML`

Meanwhile `nvidia-smi` on the host works and exits 0, and `docker run --rm ubuntu true` works fine.

## Probable causes

1. **Driver upgraded, spec not regenerated.** The spec pins exact versioned filenames. After an upgrade every one of them is gone. Measured on the dev laptop: **0 of 29** declared library paths still existed.
2. **A daemon the spec depends on has stopped.** `nvidia-ctk cdi generate` records `/run/nvidia-persistenced/socket` if `nvidia-persistenced` was running at generation time. Stop the daemon and every GPU container breaks.
3. **`nvidia-container-toolkit-base` is missing.** The spec's `createContainer` hooks call `/usr/bin/nvidia-cdi-hook`, which lives in that package. Note the package named `nvidia-container-toolkit` contains only the legacy hook and removing it breaks nothing on a CDI setup.
4. **A hand-written spec in `/etc/cdi/` has gone stale** while the managed one in `/var/run/cdi/` is fine.
5. **NVML is broken underneath**, so the generate-at-start path cannot run. That is really a layer 1/2 problem wearing a layer 3 error. See [driver-library-mismatch.md](driver-library-mismatch.md).

## Diagnostics

```bash
# what does the spec pin, and does any of it still exist?
grep -oE '\.so\.[0-9]{3}\.[0-9.]+' /var/run/cdi/nvidia.yaml | sort -u
modinfo -F version nvidia                 # these two must match

# does every declared host path exist?
for p in $(grep -oE '/usr/lib/x86_64-linux-gnu/lib[a-z0-9_-]*\.so\.[0-9.]+' /var/run/cdi/nvidia.yaml | sort -u); do
  [ -e "$p" ] || echo "MISSING $p"
done

# the hook binary the spec calls
grep -c nvidia-cdi-hook /var/run/cdi/nvidia.yaml ; command -v nvidia-cdi-hook

# daemons the spec depends on
grep -c persistenced /var/run/cdi/nvidia.yaml ; systemctl is-active nvidia-persistenced

# two specs that disagree?
ls -la /etc/cdi/ /var/run/cdi/ 2>/dev/null

# control: is docker itself fine?
docker run --rm ubuntu true
```

**Container creation aborts on the first unsatisfiable mount**, so the error names one problem even when there are several. Fixing one reveals the next. Do not stop at the first.

## Fix

Regenerate, which resolves causes 1 and 2:

```bash
sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml
grep -oE '\.so\.[0-9]{3}\.[0-9.]+' /etc/cdi/nvidia.yaml | sort -u   # confirm it matches the driver
docker run --rm --device nvidia.com/gpu=all ubuntu nvidia-smi -L
```

For cause 3:

```bash
sudo apt-get install -y nvidia-container-toolkit    # pulls -base back as a dependency
```

For cause 5, fix the driver first. Regenerating cannot work while NVML is broken, which is the whole trap described below.

## Prevention

**Prefer the managed spec in `/var/run/cdi/` and do not hand-write one in `/etc/cdi/`.**

`/var/run/` is tmpfs, so the spec dies at every reboot and gets regenerated. That looks like a weakness and is the opposite: it means the spec self-heals on the same reboot that fixes a driver upgrade. A spec in `/etc/cdi/` persists, which sounds better and means it **outlives the reboot that would have fixed it**. If both exist, the hand-written one is the one that rots.

**Do not assume `nvidia-cdi-refresh.service` has you covered.** It is installed and enabled by default, path-triggered on `/lib/modules/%v/modules.dep` and `/usr/bin/nvidia-ctk`, and it does exactly this job. It also cannot do it at the one moment that matters:

```
nvidia-cdi-refresh.service: Failed with result 'exit-code'
sh[208317]: Failed to initialize NVML: Driver/library version mismatch
... restart counter is at 4 ...
nvidia-cdi-refresh.service: Start request repeated too quickly
```

Regenerating a spec requires NVML. A driver upgrade breaks NVML until reboot. So the refresh fires at package-install time, fails five times in six seconds, exhausts its restart limit, and gives up. It surfaces nowhere except `systemctl --failed`.

**The check that actually works**, run after any driver upgrade:

```bash
[ "$(grep -oE '[0-9]{3}\.[0-9]+\.[0-9]+' /var/run/cdi/nvidia.yaml | sort -u | head -1)" = "$(modinfo -F version nvidia)" ] \
  && echo "spec matches driver" || echo "STALE SPEC: nvidia-ctk cdi generate"
```
