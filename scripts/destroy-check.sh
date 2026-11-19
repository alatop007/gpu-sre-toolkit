#!/usr/bin/env bash
# no -e: every check runs even when an earlier one fails
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$HERE/../.env}"
if [[ -f "$ENV_FILE" ]]; then
  # set -a exports every key the file defines. ENV_FILE is a runtime path and
  # .env is gitignored, so there is no file to follow at lint time.
  set -a
  # shellcheck source=/dev/null
  . "$ENV_FILE"
  set +a
fi
if [[ -z "${AWS_PROFILE:-}" ]]; then unset AWS_PROFILE; fi

REGION="${LAB_REGION:-${AWS_REGION:-us-east-1}}"
export AWS_PAGER=""
fail=0
unknown=0
checks=0

# Deliberately account-wide, not filtered to Project=gpu-sre-toolkit. Karpenter
# nodes, orphaned ELBs and PVC-created EBS volumes are born without this repo's
# tags, and those are exactly the leaks worth catching. The cost is noise if the
# account holds unrelated resources, so failures print IDs. One glance tells you
# whether a survivor is yours.
q() {
  # a failed call and a clean region both return nothing; __ERR__ keeps them apart
  local out
  if ! out="$("$@" 2>/dev/null)"; then echo __ERR__; return; fi
  echo "$out"
}

check() {
  local label="$1" ids="$2"
  checks=$((checks+1))

  if [[ "$ids" == __ERR__ ]]; then
    printf '? %-16s lookup failed\n' "$label"
    fail=1
    unknown=$((unknown+1))
    return
  fi

  # shellcheck disable=SC2086
  set -- $ids
  if [ "$#" -gt 0 ]; then
    printf '✗ %-16s %s remaining\n' "$label" "$#"
    printf '    %s\n' "$@"
    fail=1
  else
    printf '✓ %-16s clean\n' "$label"
  fi
}

echo "region $REGION"

check "EKS clusters" "$(q aws eks list-clusters --region "$REGION" \
  --query 'clusters' --output text)"

check "EC2 instances" "$(q aws ec2 describe-instances --region "$REGION" \
  --filters Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text)"

check "NAT gateways" "$(q aws ec2 describe-nat-gateways --region "$REGION" \
  --filter Name=state,Values=pending,available \
  --query 'NatGateways[].NatGatewayId' --output text)"

check "Load balancers" "$(q aws elbv2 describe-load-balancers --region "$REGION" \
  --query 'LoadBalancers[].LoadBalancerName' --output text)"

check "EBS volumes" "$(q aws ec2 describe-volumes --region "$REGION" \
  --query 'Volumes[].VolumeId' --output text)"

check "Elastic IPs" "$(q aws ec2 describe-addresses --region "$REGION" \
  --query 'Addresses[].AllocationId' --output text)"

# two different instructions. a failed lookup says nothing about what is running,
# and telling someone to terraform destroy on an expired session sends them the
# wrong way. still a failure either way: unknown is not clean.
if [ "$unknown" -eq "$checks" ]; then
  echo
  echo "every lookup failed, so this run knows nothing. that is credentials or"
  echo "network, not a clean account. aws login, then re-run."
elif [ "$fail" -ne 0 ]; then
  echo
  echo "something is still billable. terraform destroy, then re-run."
  echo "not from this repo? confirm before deleting:"
  echo "  aws ec2 describe-tags --region $REGION --filters Name=resource-id,Values=<id>"
  if [ "$unknown" -gt 0 ]; then
    echo "$unknown lookup(s) also failed. those are unknown, not clean."
  fi
fi

exit $fail
