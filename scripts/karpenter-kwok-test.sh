#!/usr/bin/env bash
set -euo pipefail

# The two numbers Week 2 exists to produce, measured where they are free. Run the
# same drill on EKS afterwards: kwok removes the EC2 launch, so the difference
# between the two totals IS the instance provisioning time, isolated.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER="${KWOK_CLUSTER:-karpenter-kwok}"
REPLICAS="${REPLICAS:-5}"
export PATH="$HERE/../.localbin:$HOME/go/bin:$PATH"

CTX="$(kubectl config current-context 2>/dev/null || echo none)"
[[ "$CTX" == "kind-$CLUSTER" ]] || {
  echo "context is '$CTX', expected 'kind-$CLUSTER'. run make karpenter-kwok first" >&2; exit 1; }

kubectl scale deploy/inflate --replicas=0 >/dev/null
kubectl wait --for=delete nodeclaims --all --timeout=120s >/dev/null 2>&1 || true

echo "scale-from-zero: 0 -> $REPLICAS pods, each requesting 1 cpu"
t0=$(date +%s)
kubectl scale deploy/inflate --replicas="$REPLICAS" >/dev/null
ready=0
for _ in $(seq 90); do
  ready=$(kubectl get pods -l app=inflate --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  [ "$ready" -ge "$REPLICAS" ] && break
  sleep 2
done
up=$(( $(date +%s) - t0 ))
[ "$ready" -ge "$REPLICAS" ] || { echo "  only $ready/$REPLICAS Running after ${up}s" >&2; exit 1; }
nc=$(kubectl get nodeclaims --no-headers 2>/dev/null | wc -l)
printf '  %s/%s Running in %ss, %s NodeClaim(s)\n' "$ready" "$REPLICAS" "$up" "$nc"
kubectl get nodeclaims -o custom-columns=NAME:.metadata.name,TYPE:.status.capacity.cpu,CAPACITY:.metadata.labels.karpenter\\.sh/capacity-type --no-headers 2>/dev/null | sed 's/^/    /'

echo "consolidation: back to 0, consolidateAfter is 10s"
t0=$(date +%s)
kubectl scale deploy/inflate --replicas=0 >/dev/null
gone=0
for _ in $(seq 90); do
  [ "$(kubectl get nodeclaims --no-headers 2>/dev/null | wc -l)" -eq 0 ] && { gone=1; break; }
  sleep 2
done
down=$(( $(date +%s) - t0 ))
[ "$gone" = 1 ] || { echo "  nodes still present after ${down}s" >&2; exit 1; }
printf '  all NodeClaims gone in %ss\n' "$down"

echo "disruption lifecycle, from the controller:"
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter --tail=200 2>/dev/null \
  | grep -oE '"message":"[^"]*"' | sed 's/"message":"//;s/"$//' \
  | grep -iE 'consolidat|disrupt|tainted|deleted node|launched|registered' | tail -6 | sed 's/^/    /'

echo
echo "scale-from-zero ${up}s   consolidation ${down}s   (kwok: EC2 launch simulated)"
