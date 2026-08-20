#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$HERE/../.env}"

for b in aws curl; do
  command -v "$b" >/dev/null || { echo "missing dependency: $b" >&2; exit 1; }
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

REGION="${LAB_REGION:-us-east-1}"
TYPE="${GPU_INSTANCE_TYPE:-g4dn.xlarge}"
HOURS="${GPU_BOX_HOURS:-4}"
DISK_GB="${GPU_BOX_DISK_GB:-80}"
KEY_NAME="${GPU_BOX_KEY:-gpu-box}"
# spot by default. on-demand is the escape hatch for a region-wide spot shortage:
# it is a separate capacity pool, and for g4dn it is only ~60% more than spot was.
# the dead-man switch is what caps the bill here, not the discount.
MARKET="${GPU_BOX_MARKET:-spot}"
KEY_FILE="$HERE/../$KEY_NAME.pem"
SG_NAME="gpu-box-ssh"
TAG="gpu-box"
export AWS_PAGER=""

find_box() {
  aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:Role,Values=$TAG" \
      Name=instance-state-name,Values=pending,running \
    --query 'Reservations[].Instances[].[InstanceId,PublicIpAddress,InstanceType,Placement.AvailabilityZone]' \
    --output text
}

# re-running must not start a second meter. set-budget and set-quota are
# idempotent for the same reason: these get run twice by tired people.
existing="$(find_box)"
if [[ -n "$existing" ]]; then
  echo "a box is already running. not launching another."
  printf '%s\n' "$existing" | while read -r id ip itype az; do
    printf 'instance   %s  %s in %s\n' "$id" "$itype" "$az"
    printf 'ssh        ssh -i %s.pem ubuntu@%s\n' "$KEY_NAME" "$ip"
  done
  echo "stop       make gpu-box-down"
  exit 0
fi

# never fall back to 0.0.0.0/0. a GPU box with open SSH is found by scanners in
# minutes, and it is someone else's crypto miner on your bill by morning.
MYIP="$(curl -fsS --max-time 5 https://checkip.amazonaws.com | tr -d '[:space:]')" || MYIP=""
[[ "$MYIP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "could not determine your public IP, refusing to open SSH to the world" >&2; exit 1; }

# spot capacity and price are per-AZ, and the spread is real: 0.305 vs 0.343 was
# 12% on the same card. pick at launch time rather than pinning an AZ that may
# have no capacity today. us-east-1e offers no g4dn at all, hence the intersect.
offered="$(aws ec2 describe-instance-type-offerings --location-type availability-zone \
  --region "$REGION" --filters "Name=instance-type,Values=$TYPE" \
  --query 'InstanceTypeOfferings[].Location' --output text)"
[[ -n "$offered" ]] || { echo "$TYPE is not offered anywhere in $REGION" >&2; exit 1; }

prices="$(aws ec2 describe-spot-price-history --region "$REGION" \
  --instance-types "$TYPE" --product-descriptions "Linux/UNIX" \
  --start-time "$(date -u +%Y-%m-%dT%H:%M:%S)" \
  --query 'SpotPriceHistory[].[AvailabilityZone,SpotPrice]' --output text)"

# price-sorted candidate list, not a single winner. a cheap AZ can have no
# capacity at all: RunInstances returns InsufficientInstanceCapacity and
# describe-spot-price-history will still quote you a price for it.
CANDIDATES="$(printf '%s\n' "$prices" | awk -v ok="$offered" '
    BEGIN { n = split(ok, a, /[ \t\n]+/); for (i = 1; i <= n; i++) allowed[a[i]] = 1 }
    ($1 in allowed) && $2 + 0 > 0 { print $2, $1 }' | sort -n)"
[[ -n "$CANDIDATES" ]] || { echo "no spot price for $TYPE in any AZ of $REGION that offers it" >&2; exit 1; }
printf 'candidate AZs, cheapest first:\n'
printf '%s\n' "$CANDIDATES" | awk '{printf "  %-12s $%s/hr\n", $2, $1}'

# canonical publishes no gp3 parameter for 22.04, only gp2. the root volume is
# overridden to gp3 below anyway, so the AMI's own volume type does not survive.
AMI="$(aws ssm get-parameter --region "$REGION" \
  --name /aws/service/canonical/ubuntu/server/22.04/stable/current/amd64/hvm/ebs-gp2/ami-id \
  --query 'Parameter.Value' --output text)"
ROOT_DEV="$(aws ec2 describe-images --region "$REGION" --image-ids "$AMI" \
  --query 'Images[0].RootDeviceName' --output text)"

VPC="$(aws ec2 describe-vpcs --region "$REGION" --filters Name=isDefault,Values=true \
  --query 'Vpcs[0].VpcId' --output text)"
SG="$(aws ec2 describe-security-groups --region "$REGION" \
  --filters "Name=group-name,Values=$SG_NAME" "Name=vpc-id,Values=$VPC" \
  --query 'SecurityGroups[0].GroupId' --output text)"
if [[ "$SG" == "None" || -z "$SG" ]]; then
  SG="$(aws ec2 create-security-group --region "$REGION" --group-name "$SG_NAME" \
    --description "ssh to the throwaway gpu box" --vpc-id "$VPC" \
    --query 'GroupId' --output text)"
fi

# your IP changes between sessions and stale /32s are the kind of thing nobody
# ever prunes, so the rule set is rebuilt from scratch every launch
old="$(aws ec2 describe-security-groups --region "$REGION" --group-ids "$SG" \
  --query 'SecurityGroups[0].IpPermissions' --output json)"
if [[ "$old" != "[]" ]]; then
  aws ec2 revoke-security-group-ingress --region "$REGION" --group-id "$SG" \
    --ip-permissions "$old" >/dev/null
fi
aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$SG" \
  --protocol tcp --port 22 --cidr "$MYIP/32" >/dev/null

# a key in AWS without the local .pem is a box you cannot log into. it is a
# throwaway either way, so rebuild the pair rather than trying to reconcile.
if [[ ! -f "$KEY_FILE" ]] || ! aws ec2 describe-key-pairs --region "$REGION" \
    --key-names "$KEY_NAME" >/dev/null 2>&1; then
  aws ec2 delete-key-pair --region "$REGION" --key-name "$KEY_NAME" >/dev/null 2>&1 || true
  rm -f "$KEY_FILE"
  aws ec2 create-key-pair --region "$REGION" --key-name "$KEY_NAME" \
    --query 'KeyMaterial' --output text > "$KEY_FILE"
  chmod 600 "$KEY_FILE"
fi

MINUTES=$(( HOURS * 60 ))
DIES_AT="$(date -u -d "+$MINUTES minutes" '+%F %H:%M UTC')"

# the dead-man switch, and the whole reason this box is safe to leave. it runs
# inside the guest, so it survives a dead laptop, a dropped VPN and a forgotten
# session. shutdown behaviour is terminate, so poweroff stops the EBS bill too:
# a merely stopped instance keeps charging for its root volume.
#
# it is armed from a DEADLINE FILE re-read on every boot, not a one-shot
# `shutdown -P +240`. measured 2026-08-20: a reboot silently cancels a scheduled
# shutdown, and user-data only runs on first boot, so the plain version leaves the
# box unprotected from the first reboot onward. installing an NVIDIA driver
# requires a reboot, so that is the normal case, not an edge case.
DEADLINE="$(date -u -d "+$MINUTES minutes" +%s)"
read -r -d '' USER_DATA <<EOF || true
#!/bin/bash
echo $DEADLINE > /etc/gpu-box-deadline
cat > /usr/local/sbin/gpu-box-arm <<'ARM'
#!/bin/bash
d=\$(cat /etc/gpu-box-deadline 2>/dev/null) || exit 0
now=\$(date +%s)
if [ "\$now" -ge "\$d" ]; then shutdown -P +1; exit 0; fi
shutdown -P "\$(date -d "@\$d" +%H:%M)"
ARM
chmod +x /usr/local/sbin/gpu-box-arm
cat > /etc/systemd/system/gpu-box-deadline.service <<'UNIT'
[Unit]
Description=Re-arm the throwaway GPU box self-terminate after a reboot
After=multi-user.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/gpu-box-arm
[Install]
WantedBy=multi-user.target
UNIT
systemctl enable gpu-box-deadline.service
/usr/local/sbin/gpu-box-arm
cat > /etc/motd <<'MOTD'

throwaway gpu box. self-terminates at $DIES_AT, and re-arms after a reboot.
  cat /run/systemd/shutdown/scheduled   confirm it is armed
  sudo rm /etc/gpu-box-deadline         disarm permanently (then the bill is on you)
nothing here is backed up. notes go in lab-notes, code goes in a repo.

MOTD
EOF

IID=""
while read -r PRICE AZ; do
  SUBNET="$(aws ec2 describe-subnets --region "$REGION" \
    --filters Name=default-for-az,Values=true "Name=availability-zone,Values=$AZ" \
    --query 'Subnets[0].SubnetId' --output text)"
  if [[ "$SUBNET" == "None" || -z "$SUBNET" ]]; then
    printf '  %-12s no default subnet, skipping\n' "$AZ"; continue
  fi
  if [[ "$MARKET" == spot ]]; then
    MARKET_OPTS=(--instance-market-options '{"MarketType":"spot","SpotOptions":{"SpotInstanceType":"one-time","InstanceInterruptionBehavior":"terminate"}}')
    printf '  %-12s trying spot at $%s/hr ... ' "$AZ" "$PRICE"
  else
    MARKET_OPTS=()
    printf '  %-12s trying on-demand ... ' "$AZ"
  fi
  if IID="$(aws ec2 run-instances --region "$REGION" \
      --image-id "$AMI" --instance-type "$TYPE" \
      --subnet-id "$SUBNET" --security-group-ids "$SG" --key-name "$KEY_NAME" \
      --instance-initiated-shutdown-behavior terminate \
      "${MARKET_OPTS[@]}" \
      --block-device-mappings "[{\"DeviceName\":\"$ROOT_DEV\",\"Ebs\":{\"VolumeSize\":$DISK_GB,\"VolumeType\":\"gp3\",\"DeleteOnTermination\":true}}]" \
      --user-data "$USER_DATA" \
      --tag-specifications \
        "ResourceType=instance,Tags=[{Key=Name,Value=$TAG},{Key=Role,Value=$TAG},{Key=Project,Value=gpu-sre-toolkit},{Key=SelfTerminatesAt,Value=$DIES_AT}]" \
        "ResourceType=volume,Tags=[{Key=Name,Value=$TAG},{Key=Role,Value=$TAG},{Key=Project,Value=gpu-sre-toolkit}]" \
      --query 'Instances[0].InstanceId' --output text 2>/tmp/gpu-box-launch.err)"; then
    echo "ok"; break
  fi
  IID=""
  if grep -q InsufficientInstanceCapacity /tmp/gpu-box-launch.err; then echo "no capacity"
  else echo "failed"; sed 's/^/    /' /tmp/gpu-box-launch.err >&2; break; fi
done <<< "$CANDIDATES"

[[ -n "$IID" ]] || { echo "no AZ in $REGION had $TYPE $MARKET capacity." >&2
  [[ "$MARKET" == spot ]] && echo "spot is a separate pool from on-demand: try GPU_BOX_MARKET=on-demand, or GPU_INSTANCE_TYPE=g5.xlarge" >&2
  exit 1; }

echo "launching $IID, waiting for it to come up"
aws ec2 wait instance-running --region "$REGION" --instance-ids "$IID"
IP="$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)"

# EBS is billed whether or not the GPU is busy, so it belongs in the rate
EBS_HR="$(awk -v gb="$DISK_GB" 'BEGIN{printf "%.4f", gb * 0.08 / 730}')"
echo
printf 'instance   %s  %s %s in %s\n' "$IID" "$TYPE" "$MARKET" "$AZ"
printf 'rate       $%s/hr spot + $%s/hr for %s GB gp3\n' "$PRICE" "$EBS_HR" "$DISK_GB"
printf '3 hrs      ~$%s\n' "$(awk -v p="$PRICE" -v e="$EBS_HR" 'BEGIN{printf "%.2f", (p + e) * 3}')"
printf 'self-kill  %s  (sudo shutdown -c cancels it)\n' "$DIES_AT"
printf 'ssh        ssh -i %s.pem ubuntu@%s\n' "$KEY_NAME" "$IP"
printf 'stop       make gpu-box-down\n'
