#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$HERE/../.env}"

command -v aws >/dev/null || { echo "missing dependency: aws" >&2; exit 1; }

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

# quotas are per-region and this is the region nodes launch in, which is not
# necessarily where budgets.sh talks (Budgets answers on us-east-1 only)
LAB_REGION="${LAB_REGION:-us-east-1}"
GPU_VCPUS="${GPU_VCPUS:-8}"
export AWS_PAGER=""

# G and VT share one family-wide bucket denominated in vCPUs; spot is a separate
# quota from on-demand, and a spot-first NodePool with on-demand fallback needs both
QUOTA_CODES=(L-DB2E81BA L-3819A6DF)

for code in "${QUOTA_CODES[@]}"; do
  # a failed call yields no output, and read then exits non-zero under set -e
  # having printed nothing at all, the one failure mode worse than a traceback
  if ! IFS=$'\t' read -r current name < <(aws service-quotas get-service-quota \
    --service-code ec2 --quota-code "$code" --region "$LAB_REGION" \
    --query 'Quota.[Value,QuotaName]' --output text); then
    echo "could not read quota $code in $LAB_REGION: check credentials and region" >&2
    exit 1
  fi

  if awk -v a="$current" -v b="$GPU_VCPUS" 'BEGIN{exit !(a+0 >= b+0)}'; then
    printf 'ok         %s = %s vCPU\n' "$name" "$current"
    continue
  fi

  # AWS rejects a second request while one is open, so check before asking
  open="$(aws service-quotas list-requested-service-quota-change-history-by-quota \
    --service-code ec2 --quota-code "$code" --region "$LAB_REGION" \
    --query "RequestedQuotas[?Status=='PENDING'||Status=='CASE_OPENED'].DesiredValue | [0]" \
    --output text)"

  if [[ -n "$open" && "$open" != "None" ]]; then
    printf 'pending    %s: %s → %s vCPU already requested\n' "$name" "$current" "$open"
    continue
  fi

  aws service-quotas request-service-quota-increase \
    --service-code ec2 --quota-code "$code" --desired-value "$GPU_VCPUS" \
    --region "$LAB_REGION" >/dev/null
  printf 'requested  %s: %s → %s vCPU\n' "$name" "$current" "$GPU_VCPUS"
done

aws service-quotas list-requested-service-quota-change-history \
  --service-code ec2 --region "$LAB_REGION" \
  --query 'RequestedQuotas[].[QuotaName,Status,DesiredValue]' --output table

# an approved quota still won't launch in an AZ that doesn't offer the type, and
# Karpenter reports that as a Pending pod rather than an error
for t in g4dn.xlarge g5.xlarge; do
  azs="$(aws ec2 describe-instance-type-offerings --location-type availability-zone \
    --region "$LAB_REGION" --filters "Name=instance-type,Values=$t" \
    --query 'InstanceTypeOfferings[].Location' --output text)"
  printf '%-14s offered in: %s\n' "$t" "${azs:-NONE IN $LAB_REGION}"
done
