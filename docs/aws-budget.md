# AWS budget guardrail

`make set-budget` applies an AWS Budget so a node that survives `make down` shows up as an email instead of an invoice.

```bash
cp .env.sample .env    # EMAIL, AWS_PROFILE (or static keys), AWS_REGION
make set-budget
```

## Config

| Key | Default | Notes |
|---|---|---|
| `BUDGET_NAME` | `aiops-monthly` | MONTHLY / COST budget |
| `BUDGET_AMOUNT` | `20` | USD cap for the month |
| `EMAIL` | | subscribed directly; no SNS topic to confirm |
| `ACCT` | | blank resolves via `sts get-caller-identity` |

The script pins itself to us-east-1 regardless of `AWS_REGION`, because the Budgets API only answers on that endpoint. The region your cluster runs in is `LAB_REGION`, used by [gpu-quota.md](gpu-quota.md).

## Alerts

Four, all email:

| Type | Threshold | At the $20 cap |
|---|---|---|
| ACTUAL | 25% | $5 |
| ACTUAL | 50% | $10 |
| ACTUAL | 100% | $20 |
| FORECASTED | 50% | $10 projected |

$20 sits well above expected spend: a busy month is one paid session plus pennies of FIS. The 25% alert is the one that matters. $5 of actual spend means something is still running.

## Implementation

Idempotent. On an existing budget it calls `update-budget` for the limit, then adds notifications one at a time and swallows `DuplicateRecordException`, because `update-budget` ignores notifications entirely.

Adding is only half of it. `create-notification` never removes anything, so a threshold edited in `notifications.json` would leave the old alert live and firing on a rule no longer in the repo. The script closes that by diffing what AWS holds against the file and deleting the difference:

```
removed stale notification: {"NotificationType":"ACTUAL",...,"Threshold":80.0,...}
```

The comparison is on the four fields that identify a notification — type, operator, threshold, threshold type — with `NotificationState` stripped, since AWS returns it and the file does not. Re-run whenever the cap, the thresholds or the email change.

Requires `aws`, `jq`, `envsubst`. `.env` is gitignored; only `.env.sample` is committed.
