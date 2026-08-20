#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$HERE/../.env}"

command -v aws >/dev/null || { echo "missing dependency: aws" >&2; exit 1; }

if [[ -f "$ENV_FILE" ]]; then
  # set -a exports every key the file defines. ENV_FILE is a runtime path and
  set -a
  # shellcheck source=/dev/null
  . "$ENV_FILE"
  set +a
else
  echo "no $ENV_FILE: copy .env.sample and fill it in" >&2; exit 1
fi

if [[ -z "${AWS_PROFILE:-}" ]]; then unset AWS_PROFILE; fi

REGION="${LAB_REGION:-us-east-1}"
KEY_NAME="${GPU_BOX_KEY:-gpu-box}"
KEY_FILE="$HERE/../$KEY_NAME.pem"
SG_NAME="gpu-box-ssh"
TAG="gpu-box"
export AWS_PAGER=""

# stopped is included deliberately: a stopped instance stops charging compute
# and keeps charging for the root volume, which is the leak nobody notices
ids="$(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Role,Values=$TAG" \
    Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text)"

if [[ -n "$ids" ]]; then
  # shellcheck disable=SC2086
  aws ec2 terminate-instances --region "$REGION" --instance-ids $ids >/dev/null
  printf 'terminating   %s\n' "$ids"
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated --region "$REGION" --instance-ids $ids
  printf 'terminated    ok\n'
else
  printf 'instances     none running\n'
fi

# free, so destroy-check will never flag them. that is exactly why they get left
# behind, and a stale /32 rule from a cafe IP three weeks ago is not a good look
# in a public repo's account.
VPC="$(aws ec2 describe-vpcs --region "$REGION" --filters Name=isDefault,Values=true \
  --query 'Vpcs[0].VpcId' --output text)"
SG="$(aws ec2 describe-security-groups --region "$REGION" \
  --filters "Name=group-name,Values=$SG_NAME" "Name=vpc-id,Values=$VPC" \
  --query 'SecurityGroups[0].GroupId' --output text)"

if [[ "$SG" != "None" && -n "$SG" ]]; then
  # the ENI can outlive the instance by a few seconds and the group will not
  # delete while it is attached
  for _ in 1 2 3 4 5 6; do
    if aws ec2 delete-security-group --region "$REGION" --group-id "$SG" >/dev/null 2>&1; then
      printf 'security grp  %s deleted\n' "$SG"; SG=""; break
    fi
    sleep 5
  done
  [[ -z "$SG" ]] || printf 'security grp  %s still in use, delete it by hand\n' "$SG"
else
  printf 'security grp  none\n'
fi

if aws ec2 describe-key-pairs --region "$REGION" --key-names "$KEY_NAME" >/dev/null 2>&1; then
  aws ec2 delete-key-pair --region "$REGION" --key-name "$KEY_NAME" >/dev/null
  printf 'key pair      %s deleted\n' "$KEY_NAME"
else
  printf 'key pair      none\n'
fi
rm -f "$KEY_FILE"

echo
exec bash "$HERE/destroy-check.sh"
