# AWS calls fail before you've spent anything

Every failure here is free. That is the point of doing all of it in Week 0. The expensive version is discovering it mid-GPU-Day with the meter running.

## Symptoms

- `aws: [ERROR]: Your session has expired. Please reauthenticate using 'aws login'.`
- `could not read quota L-DB2E81BA in us-east-1: check credentials and region`
- `Unable to locate credentials` from a script that works in your shell
- `make set-quota` prints `0.0 vCPU` for a quota you believe was approved
- `make set-budget` fails on an endpoint or region error
- A quota shows `APPROVED` in the console but instances still won't launch

## Probable causes

| Symptom | Cause |
|---|---|
| session expired | SSO token aged out. Sessions are hours, not days |
| unable to locate credentials | `AWS_PROFILE=` set but empty in `.env`. An empty profile is worse than none, it breaks resolution outright |
| quota reads 0.0 | reading a different region than the one you filed in. Quotas are per-region |
| budget endpoint error | Budgets is global and answers only on us-east-1 |
| approved but won't launch | reading the request history instead of the applied value |

The last one costs people a whole session. `list-requested-service-quota-change-history` shows what you *asked for*. `get-service-quota` shows what is *in force*. Only the second decides whether EC2 hands you a node.

`CASE_CLOSED` in the history table means the case was resolved, not necessarily granted. Confirm against the applied value.

## Diagnostics

```bash
# who am I, and is the session alive?
aws sts get-caller-identity

# what the scripts will actually read
cd gpu-sre-toolkit && sed -E 's/=.*/=<set>/' .env

# applied quota values, the only numbers that matter
for c in L-DB2E81BA L-3819A6DF; do
  aws service-quotas get-service-quota --service-code ec2 --quota-code "$c" \
    --region us-east-1 --query 'Quota.[QuotaName,Value]' --output text
done

# does the region actually offer the card?
aws ec2 describe-instance-type-offerings --location-type availability-zone \
  --region us-east-1 --filters Name=instance-type,Values=g4dn.xlarge \
  --query 'InstanceTypeOfferings[].Location' --output text
```

Healthy:

```
ok         Running On-Demand G and VT instances = 8.0 vCPU
ok         All G and VT Spot Instance Requests = 8.0 vCPU
g4dn.xlarge    offered in: us-east-1a us-east-1f us-east-1d us-east-1c us-east-1b
```

Both codes matter. On-demand and spot are separate buckets, and a spot-first NodePool with on-demand fallback needs both. Raise only spot and the fallback path is fiction. It works right up until spot capacity dries up, which is the moment you needed it.

## Fix

**Expired session.** It is an interactive browser login, so run it yourself rather than from a script:

```bash
aws login          # or: aws sso login --profile <name>
aws sts get-caller-identity
```

**Empty `AWS_PROFILE`.** Either set it to a real profile in `.env` or comment the line out. Both scripts already guard this (`[[ -z "${AWS_PROFILE:-}" ]] && unset AWS_PROFILE`), so an empty value is handled, but a *wrong* value is not.

**Wrong region.** `.env` deliberately carries two:

- `LAB_REGION`: where nodes launch, what quotas apply to
- `AWS_REGION`: general default

`scripts/set-budget.sh` pins itself to us-east-1 whatever `.env` says, because Budgets has no other endpoint. `scripts/set-quota.sh` uses `LAB_REGION`. If you move the lab, change `LAB_REGION` and re-file the quota. Requests do not follow you.

**Quota still 0 after approval.** Re-read with `get-service-quota`, not the history. If it is genuinely 0 and the case is closed, it was closed without being granted. Check Support Center for the reason. `scripts/set-quota.sh` deliberately does not skip `DENIED` requests, so a re-run files a fresh one; add justification to the case first or you will collect a second denial.

**Approved, right region, still Pending on EKS.** Check the AZ. An approved quota will not launch in an AZ that does not offer the type, and Karpenter reports that as a Pending pod, not an error. `make set-quota` prints the offering AZs at the end for exactly this reason.

## Prevention

- File quotas in Week 0, before anything else. Approval runs minutes to days and blocks Week 1 outright. Nothing else in the plan has that lead time.
- Re-run `make set-quota` as the status check. It is idempotent: it skips a quota that already meets target, and skips one with a request already open, since AWS rejects a second request while one is in flight.
- Check `aws sts get-caller-identity` before any 💰 session. Ten seconds, and it converts a mid-session auth failure into a pre-session one.
- Keep `LAB_REGION` and the Terraform `region` variable in agreement. They are set independently and nothing enforces it.
