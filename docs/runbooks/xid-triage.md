# Triaging an Xid error

An Xid is the GPU's equivalent of a kernel oops: the driver detected a fault and
logged a numbered reason. The number is the whole diagnosis, and the numbers do not
mean similar things. Xid 13 is usually a bug in your kernel, Xid 48 means the card
is damaged, and treating them the same way either recycles healthy hardware or keeps
running work on a GPU that is corrupting it.

Nothing in the free lab emits a real Xid. This runbook is written from the NVIDIA Xid
reference plus the alert built in Week 3, and the diagnostic path was rehearsed against
`DCGM_FI_DEV_XID_ERRORS` in promtool. The Xid text below is documentation, not a
measurement, and it is the one runbook here that has not been fully proven on hardware.

## Symptoms

- `GPUXidError` fires: `increase(DCGM_FI_DEV_XID_ERRORS[5m]) > 0`
- `dmesg` carries `NVRM: Xid (PCI:0000:01:00): <number>, ...`
- A training or inference process dies with `CUDA error: unknown error`, `an illegal
  memory access was encountered`, or `unspecified launch failure`
- `nvidia-smi` hangs, returns `ERR!` in a field, or reports the GPU as fallen off the bus
- Pods on one node crashloop while identical pods elsewhere are healthy

## The numbers that matter

| Xid | Meaning | Whose fault | Action |
|---|---|---|---|
| **13** | Graphics engine exception. Illegal memory access from a kernel | Almost always the application | Do not recycle the node. Fix the kernel, run under `compute-sanitizer` |
| **31** | GPU memory page fault. Bad address from a kernel | Application, same class as 13 | Same as 13. Suspect the newest code that touched memory |
| **48** | **Double-bit ECC error.** Uncorrectable, data was corrupted | Hardware | Drain the node. Results computed on this card are suspect. RMA candidate |
| **63** | ECC page retirement or row remapping event recorded | Hardware, recoverable | Drain and reboot to apply. Watch the retired page count |
| **64** | ECC page retirement or row remap **failed** | Hardware, not recoverable | Drain permanently. The card is out of spare rows |
| **79** | **GPU has fallen off the bus.** Driver lost PCIe contact | Hardware, thermal, or power | Node is dead until reboot. Repeats mean replace it |

The split to hold onto: **13 and 31 are software, 48/63/64/79 are hardware.** A cloud
provider will replace an instance for the second group and will rightly not for the first.

## Diagnostics

```bash
# 1. what actually happened, with the number
dmesg -T | grep -i xid
journalctl -k --since "1 hour ago" | grep -i xid

# 2. which physical GPU. the PCI address in the Xid line maps to a card
nvidia-smi --query-gpu=index,pci.bus_id,uuid,serial --format=csv

# 3. ECC history: is this a first event or an accumulating card?
nvidia-smi -q -d ECC | grep -A3 -E 'Volatile|Aggregate'
nvidia-smi --query-gpu=retired_pages.single_bit_ecc.count,retired_pages.double_bit_ecc.count,retired_pages.pending --format=csv

# 4. row remap status on Ampere and later, which replaced page retirement
nvidia-smi --query-gpu=remapped_rows.correctable,remapped_rows.uncorrectable,remapped_rows.pending,remapped_rows.failure --format=csv

# 5. is the card still on the bus at all?
lspci | grep -i nvidia
nvidia-smi -L

# 6. what the exporter recorded, and on which node
#    (DCGM_FI_DEV_XID_ERRORS is the last Xid seen, not a running total)
curl -s localhost:9400/metrics | grep -E 'XID|ECC_DBE'

# 7. which pod was on that GPU when it happened
kubectl get pods -A --field-selector spec.nodeName=<node> -o wide
```

Step 7 is the one people skip. For Xid 13 and 31 the answer *is* the fix, and if the
pod has already been rescheduled elsewhere the fault travels with it.

## Fix

**Xid 13 or 31, application fault.** Do not drain the node, the hardware is fine.
Identify the workload from step 7, then reproduce under `compute-sanitizer`:

```bash
compute-sanitizer --tool memcheck python train.py
```

An out-of-bounds index in a custom kernel or a mismatched shape in a fused op is the
usual answer. If the workload is a stock framework at a stock version, suspect the
driver/CUDA pairing instead and check `docs/runbooks/driver-library-mismatch.md`.

**Xid 48, 63 or 64, ECC.** Drain the node first, argue later:

```bash
kubectl cordon <node>
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data
```

For 48, anything computed on that card since the last clean run is suspect, including
checkpoints. For 63, a reboot applies the retirement and the card may return to
service. For 64 the card has exhausted its spare rows and does not come back. On
cloud, terminate the instance and let the pool replace it. `nvidia-smi -r` (GPU reset)
only helps when no process holds the device and is not a fix for ECC.

**Xid 79, fallen off the bus.** The driver cannot reach the card, so nothing
software-side will recover it. Reboot the node. If it recurs on the same physical host,
it is thermal, power delivery, or a seating problem, and it needs the hardware replaced
rather than another reboot. On cloud, terminate.

## Prevention

- **Alert on the counter, not on symptoms.** `GPUXidError` in
  `lab/monitoring/gpu-alerts.yaml` fires on any Xid at `for: 0m`, deliberately: by the
  time a pod crashloops you have lost the number.
- **Alert separately on double-bit ECC.** `GPUUncorrectableECC` exists because Xid 48
  is a data-integrity event, not an availability one, and the workload often keeps running.
- **Do not alert on single-bit ECC.** Correctable errors are normal and expected.
  Paging on them trains people to ignore ECC alerts, which is how a real Xid 48 gets missed.
- **Record `nvidia-smi -q -d ECC` output before recycling a node**, or the aggregate
  count dies with the instance and you lose the evidence that a host is repeatedly bad.
- **Keep `dmesg` off the node.** Ship kernel logs somewhere central. Xid 79 means the
  node is gone, and with it the only record of why.
