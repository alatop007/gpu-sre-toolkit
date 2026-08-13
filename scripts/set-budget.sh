#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$HERE/../.env}"

for bin in aws jq envsubst; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 1; }
done

if [[ -f "$ENV_FILE" ]]; then
  # set -a exports every key the file defines. ENV_FILE is a runtime path and
  # .env is gitignored, so there is no file to follow at lint time.
  set -a
  # shellcheck source=/dev/null
  . "$ENV_FILE"
  set +a
else
  echo "no $ENV_FILE: copy .env.sample and fill it in" >&2; exit 1
fi

# an empty AWS_PROFILE breaks credential resolution outright
if [[ -z "${AWS_PROFILE:-}" ]]; then unset AWS_PROFILE; fi

: "${EMAIL:?set EMAIL in $ENV_FILE}"

export BUDGET_NAME="${BUDGET_NAME:-aiops-monthly}"
export BUDGET_AMOUNT="${BUDGET_AMOUNT:-20}"
export AWS_REGION=us-east-1  # budgets only answers on this endpoint, whatever .env says
export AWS_PAGER=""

ACCT="${ACCT:-$(aws sts get-caller-identity --query Account --output text)}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
envsubst '$BUDGET_NAME $BUDGET_AMOUNT' < "$HERE/../aws/budget.json"               > "$TMP/budget.json"
envsubst '$EMAIL'                      < "$HERE/../aws/budget-notifications.json" > "$TMP/notifications.json"

if aws budgets describe-budget --account-id "$ACCT" --budget-name "$BUDGET_NAME" >/dev/null 2>&1; then
  aws budgets update-budget --account-id "$ACCT" --new-budget "file://$TMP/budget.json"

  # update-budget ignores notifications, so reconcile them one at a time
  for i in $(seq 0 $(($(jq length "$TMP/notifications.json") - 1))); do
    if ! err="$(aws budgets create-notification \
        --account-id "$ACCT" --budget-name "$BUDGET_NAME" \
        --notification "$(jq -c ".[$i].Notification" "$TMP/notifications.json")" \
        --subscribers  "$(jq -c ".[$i].Subscribers"  "$TMP/notifications.json")" 2>&1)"; then
      case "$err" in
        *DuplicateRecordException*) ;;
        *) echo "$err" >&2; exit 1 ;;
      esac
    fi
  done
  echo "updated $BUDGET_NAME (\$$BUDGET_AMOUNT/mo, alerts → $EMAIL)"
else
  aws budgets create-budget --account-id "$ACCT" \
    --budget "file://$TMP/budget.json" \
    --notifications-with-subscribers "file://$TMP/notifications.json"
  echo "created $BUDGET_NAME (\$$BUDGET_AMOUNT/mo, alerts → $EMAIL)"
fi

# create-notification only ever adds, so drop anything notifications.json no
# longer asks for. Without this, lowering a threshold leaves the old alert live
# and the budget quietly fires on rules that are no longer in the repo.
desired="$(jq -c '[.[].Notification | {NotificationType, ComparisonOperator, Threshold, ThresholdType}]' "$TMP/notifications.json")"
aws budgets describe-notifications-for-budget \
  --account-id "$ACCT" --budget-name "$BUDGET_NAME" \
  --query 'Notifications' --output json \
| jq -c '.[] | {NotificationType, ComparisonOperator, Threshold, ThresholdType}' \
| while read -r have; do
    if ! jq -e --argjson h "$have" 'any(.[]; . == $h)' >/dev/null <<<"$desired"; then
      aws budgets delete-notification --account-id "$ACCT" --budget-name "$BUDGET_NAME" \
        --notification "$have"
      echo "removed stale notification: $have"
    fi
  done

aws budgets describe-budget --account-id "$ACCT" --budget-name "$BUDGET_NAME" \
  --query 'Budget.{Budget:BudgetName,Limit:BudgetLimit.Amount,Actual:CalculatedSpend.ActualSpend.Amount,Forecast:CalculatedSpend.ForecastedSpend.Amount}' \
  --output table

aws budgets describe-notifications-for-budget --account-id "$ACCT" --budget-name "$BUDGET_NAME" \
  --query 'Notifications[].[NotificationType,ComparisonOperator,Threshold,ThresholdType]' \
  --output table
