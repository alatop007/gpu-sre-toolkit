#!/usr/bin/env bash
set -euo pipefail

# Time-slicing on a real GPU, for $0. It is a DEVICE PLUGIN setting, not a
# hardware feature, which is why a 2 GB laptop card teaches it as well as a T4
# and reaches the memory wall sooner.
#
# Three things get demonstrated, in order:
#   1. one physical GPU advertises as four
#   2. four pods schedule and all report the SAME UUID and the FULL VRAM
#   3. they then fight over that VRAM and lose, because nothing partitions it

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
CLUSTER="${GPU_KIND_CLUSTER:-gpu-real}"
REPLICAS="${TIMESLICE_REPLICAS:-4}"
ALLOC_MB="${ALLOC_MB:-700}"
IMG="cudatest:13.0.3-base-ubuntu24.04"

CTX="$(kubectl config current-context 2>/dev/null || echo none)"
[[ "$CTX" == "kind-$CLUSTER" ]] || { echo "context is '$CTX', run make gpu-kind first" >&2; exit 1; }

BEFORE="$(kubectl get node "${CLUSTER}-control-plane" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')"
echo "allocatable before: $BEFORE"

kubectl apply -f "$REPO/lab/gpu-kind/time-slicing.yaml" >/dev/null
# CONFIG_FILE and the configmap mount are the only additions over the Week 2 patch
kubectl patch ds -n kube-system nvidia-device-plugin-daemonset --type=strategic \
  --patch-file "$REPO/lab/gpu-kind/device-plugin-timeslice-patch.yaml" >/dev/null
kubectl -n kube-system rollout status ds/nvidia-device-plugin-daemonset --timeout=150s >/dev/null

for _ in $(seq 20); do
  AFTER="$(kubectl get node "${CLUSTER}-control-plane" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}' 2>/dev/null)"
  [[ "$AFTER" == "$REPLICAS" ]] && break
  sleep 4
done
[[ "${AFTER:-}" == "$REPLICAS" ]] || { echo "expected $REPLICAS allocatable, got ${AFTER:-none}" >&2; exit 1; }
echo "allocatable after:  $AFTER   (still ONE physical GPU)"

echo
echo "== 1. four pods, one card. watch the UUID =="
kubectl delete job timeslice-share --ignore-not-found >/dev/null 2>&1
kubectl apply -f "$REPO/lab/gpu-kind/timeslice-share.yaml" >/dev/null
kubectl wait --for=condition=complete job/timeslice-share --timeout=180s >/dev/null 2>&1 || true
kubectl logs -l job-name=timeslice-share --tail=1 2>/dev/null | sed 's/^/  /'
UNIQ="$(kubectl logs -l job-name=timeslice-share --tail=1 2>/dev/null | cut -d, -f1 | sort -u | wc -l)"
echo "  distinct physical GPUs: $UNIQ"
kubectl delete job timeslice-share --ignore-not-found >/dev/null 2>&1

echo
echo "== 2. now make them fight for the VRAM nobody partitioned =="
if ! docker exec "${CLUSTER}-control-plane" crictl images 2>/dev/null | grep -q cudatest; then
  echo "  loading $IMG into the cluster"
  kind load docker-image "$IMG" --name "$CLUSTER" >/dev/null 2>&1 \
    || { echo "  build it first: make cuda-probe" >&2; exit 1; }
fi
kubectl delete job timeslice-oom --ignore-not-found >/dev/null 2>&1
sed "s/value: \"700\"/value: \"$ALLOC_MB\"/" "$REPO/lab/gpu-kind/timeslice-oom.yaml" | kubectl apply -f - >/dev/null
sleep 50
kubectl logs -l job-name=timeslice-oom --tail=3 --prefix 2>/dev/null | sed 's/^/  /'
FAILED="$(kubectl get job timeslice-oom -o jsonpath='{.status.failed}' 2>/dev/null || echo 0)"
echo
echo "  pods failed: ${FAILED:-0} of 4, each asking for ${ALLOC_MB} MiB"
echo "  the scheduler allowed all four because it counted four GPUs."
echo "  nothing enforces a memory budget. time-slicing partitions TIME, not MEMORY."
kubectl delete job timeslice-oom --ignore-not-found >/dev/null 2>&1
