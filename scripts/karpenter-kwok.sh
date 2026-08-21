#!/usr/bin/env bash
set -euo pipefail

# Karpenter against the kwok provider: the real controller and real CRDs, with
# node provisioning simulated. Rehearses NodePool shape, scheduling, limits and
# consolidation for $0 before any of it costs money on EKS.
#
# Every step here was wrong on the first attempt. The upstream README omits two
# prerequisites, and the failure mode for one of them is silent. See
# docs/karpenter-kwok.md for what each guard is defending against.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
CLUSTER="${KWOK_CLUSTER:-karpenter-kwok}"
SRC="${KARPENTER_SRC:-$REPO/.karpenter-src}"
BIN="$REPO/.localbin"
export PATH="$BIN:$HOME/go/bin:$PATH"

for b in docker kind kubectl helm go git; do
  command -v "$b" >/dev/null || { echo "missing dependency: $b" >&2; exit 1; }
done

mkdir -p "$BIN"

# `make verify` shells out to yq. absent, it fails with a wall of "yq: not found".
if ! command -v yq >/dev/null; then
  echo "installing yq to $BIN"
  curl -sSL -o "$BIN/yq" https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64
  chmod +x "$BIN/yq"
fi

# the important one. `make build` captures ko's output with $(shell ...), so with
# ko absent the image reference is EMPTY and helm installs a pod stuck in
# InvalidImageName. No error, no non-zero exit, just a broken deployment.
if ! command -v ko >/dev/null; then
  echo "installing ko (without it the built image reference is silently empty)"
  go install github.com/google/ko@latest
fi
command -v ko >/dev/null || { echo "ko still not on PATH. add \$HOME/go/bin" >&2; exit 1; }

kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER" --wait 90s

# `make apply` installs into whatever kubectl points at. a stale EKS ARN left over
# from a previous week is how a controller lands in the wrong cluster, so refuse
# rather than trust the ambient context.
CTX="$(kubectl config current-context)"
[[ "$CTX" == "kind-$CLUSTER" ]] || {
  echo "context is '$CTX', expected 'kind-$CLUSTER'. refusing to install." >&2
  echo "  kubectl config use-context kind-$CLUSTER" >&2; exit 1; }
echo "context     $CTX"

# the chart enables a ServiceMonitor, so its CRD must exist or helm fails on an
# unknown kind. kube-prometheus-stack would also supply it, but this is one file.
kubectl apply --server-side -f \
  https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/main/example/prometheus-operator-crd/monitoring.coreos.com_servicemonitors.yaml >/dev/null
echo "crd         servicemonitors installed"

[[ -d "$SRC" ]] || git clone --depth 1 https://github.com/kubernetes-sigs/karpenter "$SRC" 2>&1 | tail -1
cd "$SRC"
export KWOK_REPO=kind.local KIND_CLUSTER_NAME="$CLUSTER"
make install-kwok >/dev/null
echo "kwok        installed"

# apply-with-kind, not apply: the plain target assumes a real registry, while this
# one has ko publish straight into the kind node.
make apply-with-kind >/dev/null
kubectl -n kube-system rollout status deploy/karpenter --timeout=180s >/dev/null
echo "karpenter   $(kubectl get pods -n kube-system -l app.kubernetes.io/name=karpenter -o jsonpath='{.items[0].status.phase}')"

kubectl apply -f "$REPO/lab/karpenter/nodepool.yaml" >/dev/null
kubectl apply -f "$REPO/lab/karpenter/inflate.yaml" >/dev/null
kubectl wait --for=condition=Ready nodepool/default --timeout=60s >/dev/null
echo "nodepool    $(kubectl get nodepool default -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
echo
echo "drills, all free:"
echo "  make karpenter-kwok-test              scale-from-zero and consolidation, timed"
echo "  kubectl scale deploy/inflate --replicas=5"
echo "  kubectl get nodeclaims -w"
echo "  kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter -f"
echo "  make karpenter-kwok-down              delete the cluster"
