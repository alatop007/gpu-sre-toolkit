# `nvidia-smi` fails with Driver/library version mismatch

The GPU is fine. The kernel module is fine. The libraries are fine. They are simply not the same version as each other, because a package upgrade replaced one half while the other stayed loaded in memory.

Observed on the dev laptop 2026-08-17, four days after the upgrade that caused it, on a machine nobody had noticed was broken.

## Symptoms

- `nvidia-smi` prints `Failed to initialize NVML: Driver/library version mismatch` and exits **18**, not 1
- The GPU still appears in `lspci` and `/dev/nvidia*` still exists
- Containers requesting a GPU fail, but with a *different* error than the host does
- `/var/run/reboot-required` exists and nobody acted on it
- Nothing in any log says "your GPU is broken"

## Probable causes

1. **A driver upgrade landed and the machine was never rebooted.** The only real cause. The on-disk module and every userspace library moved to the new version; the module in memory is still the old one and cannot be swapped while in use.
2. **A partial upgrade.** `libnvidia-compute-*` upgraded while the matching `linux-modules-nvidia-*` for the running kernel did not, or vice versa. Same symptom, and a reboot alone will not fix it.
3. **Multiple kernels installed, booted into the older one.** The module exists for the running kernel but at a stale version.

## Diagnostics

Three commands, and the first two must agree:

```bash
cat /proc/driver/nvidia/version | head -1   # module loaded in memory
modinfo -F version nvidia                   # module on disk for the running kernel
readlink -f /usr/lib/x86_64-linux-gnu/libnvidia-ml.so.1   # userspace half
```

The one-liner worth keeping:

```bash
[ "$(modinfo -F version nvidia)" = "$(grep -oE '[0-9]{3}\.[0-9]+\.[0-9]+' /proc/driver/nvidia/version | head -1)" ] \
  && echo "driver ok" || echo "MISMATCH: reboot pending"
```

Then find out when it happened and what else the same transaction did:

```bash
stat -c '%y' /var/run/reboot-required
uptime -s
ls /var/log/dist-upgrade/                   # if this exists, the resolver ran
```

## Fix

**Reboot.** That is the whole fix for cause 1. Then verify each layer independently rather than assuming one reboot fixed everything:

```bash
nvidia-smi ; echo "exit=$?"                 # expect 0
cat /proc/driver/nvidia/version | head -1   # now matches modinfo
sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml   # only if you manage a spec by hand
docker run --rm --device nvidia.com/gpu=all ubuntu nvidia-smi -L
```

For cause 2, install the matching module package for the running kernel first, then reboot:

```bash
sudo apt-get install --reinstall "linux-modules-nvidia-${BRANCH}-open-$(uname -r)"
```

## Prevention

**Reboot promptly after a driver upgrade, or gate on the check above.** There is no clever alternative: the loaded module cannot be swapped while the display is using it.

Three things this failure teaches that are worth carrying:

- **Exit code 18, not 1.** A health check testing `-eq 1` misses this entirely. Test `-ne 0`.
- **It cascades.** The same broken NVML stops `nvidia-cdi-refresh.service` from regenerating a CDI spec, so a second, independent failure appears at layer 3 while you are looking at layer 1. See [cdi-spec-stale.md](cdi-spec-stale.md).
- **Check what else the upgrade did.** If apt's dist-upgrade resolver ran to untangle a broken dependency, it renames third-party repos to `*.list.distUpgrade`, which apt silently ignores. Ours were dark for four days:

  ```bash
  ls /etc/apt/sources.list.d/*.distUpgrade 2>/dev/null && echo "repos disabled, rename them back"
  ```
