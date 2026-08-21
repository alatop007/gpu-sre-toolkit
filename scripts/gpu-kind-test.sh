#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
CLUSTER="${GPU_KIND_CLUSTER:-gpu-real}"

CTX="$(kubectl config current-context 2>/dev/null || echo none)"
[[ "$CTX" == "kind-$CLUSTER" ]] || { echo "context is '$CTX', run make gpu-kind first" >&2; exit 1; }

kubectl delete -f "$REPO/lab/gpu-kind/gpu-smoke.yaml" --ignore-not-found >/dev/null 2>&1
kubectl apply -f "$REPO/lab/gpu-kind/gpu-smoke.yaml" >/dev/null
kubectl wait --for=condition=Ready pod/gpu-smoke-real --timeout=180s >/dev/null 2>&1 \
  || kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/gpu-smoke-real --timeout=180s >/dev/null 2>&1 || true

echo "what the pod saw:"
kubectl logs gpu-smoke-real 2>&1 | sed 's/^/  /'
echo
echo "node allocatable: nvidia.com/gpu = $(kubectl get node "${CLUSTER}-control-plane" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')"
# the fake operator would happily schedule this and print nothing, which is the
# whole difference between rehearsing layer 4 and rehearsing the GPU.
kubectl logs gpu-smoke-real 2>/dev/null | grep -q "GPU 0" \
  && echo "PASS: a pod requested a GPU and ran real CUDA on it" \
  || { echo "FAIL: no GPU listed in the pod. the resource was advertised but not usable" >&2; exit 1; }
kubectl delete -f "$REPO/lab/gpu-kind/gpu-smoke.yaml" --ignore-not-found >/dev/null
