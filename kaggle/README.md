# Free datacenter GPU probe, via Kaggle

The free half of the Week 1 T4 comparison. Kaggle gives 30 GPU-hrs/week on 2x T4 16 GB, so
everything here costs nothing and runs before the paid EC2 box.

## What this covers, and what it cannot

**Covers:** the DCGM field set, the `nvidia-smi` fields the MX450 returns `N/A` for (power
draw, power limit, memory temperature, ECC, MIG), throttling behaviour under sustained load,
and CUDA forward compatibility on a datacenter card.

**Cannot cover:** anything involving containers. Kaggle notebooks have no Docker, so the CDI
cold-start measurements (+37 ms to read a spec, +165 ms to generate one), the legacy vs CDI
comparison, and the toolkit purge experiments only exist on the EC2 box. Do not treat a
green run here as covering Week 1's container work.

## One-time setup

The API token is per-account, not per-machine:

1. https://www.kaggle.com/settings, API section, **Create New Token**. Downloads `kaggle.json`.
   If yours arrived as a bare token rather than JSON, wrap it:
   `python3 -c 'import json;print(json.dumps({"username":"YOU","key":open("access_token").read().strip()}))' > ~/.kaggle/kaggle.json`
2. Install it:
   ```bash
   mkdir -p ~/.kaggle && mv ~/Downloads/kaggle.json ~/.kaggle/kaggle.json
   chmod 600 ~/.kaggle/kaggle.json          # the CLI refuses to run on looser perms
   ```
3. GPU quota needs a **phone-verified** account. Without it the kernel runs on CPU, `libcuda`
   is absent, and the script dies at `cuInit`.

## Run it

```bash
make kaggle-probe
```

One target does the whole cycle: renders the metadata template with your username, pushes a
**private** kernel, polls until it reaches a terminal state, fetches the log, and prints the
diff block. Expect 5 to 8 minutes: the DCGM install pulls packages and the burn kernel alone
is 60s.

`kernel-metadata.json.tmpl` carries `__KAGGLE_USER__` rather than a real name, because the id
must match the pushing account and a username does not belong in a tracked file. The target
resolves it from `~/.kaggle/kaggle.json`, or from `KAGGLE_USER` if you set it, which is also
how you point it at a second account.

Two details that cost me time and are now handled in the script:

- Status strings look like `KernelWorkerStatus.ERROR`. Matching lowercase against that is how
  you poll for ten minutes on a run that already failed.
- The log comes back as a JSON array of `{stream, data}` records, not plain text. The target
  writes a readable `.txt` alongside it.

## What to do with the output

The script ends with a **DIFF BLOCK** that pairs every T4 number against the measured MX450
value. Paste it into `week1-t4-session.md`.

Local baseline it is being compared against, measured 2026-08-17:

| | MX450 |
|---|---|
| compute cap / VRAM | 7.5 / 2048 MiB |
| driver / CUDA ceiling | 580.173.02 / 13.0 |
| power draw, power limit, memory temp | all **N/A** |
| ECC, MIG | **N/A** |
| max SM clock | 1515 MHz |
| 60s burn | 122 launches, 99% SM util, 48C to 71C |
| throttling | **none**, counters 0 us, threshold 94C |
| memory util under a register-resident kernel | **0%** |

## Things worth watching for

- **Does `nv-hostengine` start in an unprivileged container?** DCGM normally wants a host
  engine, and Kaggle's notebook is a container without full privileges. If it refuses, that
  is a real result and directly relevant to running `dcgm-exporter` on Kubernetes, where the
  DaemonSet needs specific privileges for the same reason.
- **Which DCGM fields come back `NOT SUPPORTED` even on a T4.** Tensor core activity (1004)
  is the interesting one, since it exists on T4 and cannot exist on the MX450 at all.
- **Whether the T4 throttles where the MX450 did not.** It is a 70 W passively cooled card in
  server airflow, a completely different thermal system. Read the counters
  (`SW Thermal Slowdown`, `SW Power Capping`), never the clock trace.
- **`sm_75` on both.** The same PTX JITs unchanged on T4 and MX450, which is the concrete
  demonstration that compute capability, not card tier, is what portability depends on.
