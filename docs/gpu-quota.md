# GPU quota

```bash
make set-quota
```

Requests 8 vCPUs on both G-family quotas in `LAB_REGION`. Raising a quota bills nothing, but a new account usually sits at **0 vCPUs** for the G family, and `make up` cannot launch anything until that changes. Approval runs from minutes to a few days, so this is a Week 0 task, not a GPU Day task.

## Why both codes

| Quota code | Name | Why |
|---|---|---|
| `L-DB2E81BA` | Running On-Demand G and VT instances | the NodePool's on-demand fallback path |
| `L-3819A6DF` | All G and VT Spot Instance Requests | every GPU Day node |

Both are family-wide (g4dn, g5, g6, VT1 all draw from one bucket) and counted in vCPUs, not instances. Spot and on-demand are separate buckets: raise only spot, and when g5 spot capacity dries up in your AZ the fallback path is fiction.

## Why 8

g4dn.xlarge and g5.xlarge are 4 vCPU each, so 8 buys two concurrent nodes. Two is the floor for scale-from-zero to 2 replicas and for the FIS interruption drill, where one node dies and requests have to reroute to a survivor. Asking for 8 instead of 4 costs nothing and saves a second multi-day round trip. Don't ask for 64: large asks on GPU families get routed to a human and can be denied.

## Why it blocks Week 1

At 0 spot quota, `RunInstances` fails outright with `MaxSpotInstanceCountExceeded`. Karpenter's version is worse, because there is no error at the CLI: the pod sits `Pending` and the limit shows up only in the NodeClaim, which reads exactly like a taint or toleration bug. Same symptom, different fix, discovered mid-session with the meter running.

Quotas are per-region. `LAB_REGION` is deliberately separate from `AWS_REGION`, since `make set-budget` is pinned to us-east-1 wherever the cluster runs. Request in the wrong region and you find out on GPU Day.

## Implementation

Idempotent. Skips a quota that already meets the target, and skips one that has a `PENDING` or `CASE_OPENED` request open, since AWS rejects a second request while one is in flight. Re-run it as the status check:

| Line | Meaning |
|---|---|
| `requested ... 0.0 → 8` | just filed |
| `pending ... already requested` | waiting; the left number is the applied quota, still 0.0 |
| `ok ... = 8.0 vCPU` | approved and live, `make up` can launch |

The left number is the applied value and the only one that decides whether EC2 hands over a node. The history table underneath shows what was asked for, not what is in force.

Request status is `PENDING` briefly, then either `APPROVED` (auto-approved, minutes) or `CASE_OPENED` (a human is reviewing, days). Both satisfy the Phase 0 exit criterion. Case correspondence goes to the account contact address, not the `EMAIL` in `.env`, which only feeds budget alerts.

A `DENIED` request is not in the skip filter, so the next run files a fresh one. Denials usually need justification added to the case, so check Support Center before re-running into a second denial.

It finishes by listing which AZs actually offer each instance type. An approved quota still won't launch in an AZ that doesn't carry the card, and Karpenter reports that as a Pending pod rather than an error.

Requires `aws`.
