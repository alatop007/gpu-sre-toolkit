#!/usr/bin/env bash
set -euo pipefail

# A kind cluster with the REAL nvidia-device-plugin against the host's real GPU,
# so nvidia.com/gpu is genuinely allocatable and a pod requesting one actually
# computes. `make lab-up` fakes layer 4; this is layer 4 for real.
#
# Separate cluster on purpose: fake-gpu-operator and the real plugin both claim
# nvidia.com/gpu and will disagree about how many exist.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
CLUSTER="${GPU_KIND_CLUSTER:-gpu-real}"
PLUGIN_VERSION="${NVIDIA_PLUGIN_VERSION:-v0.17.1}"

for b in docker kind kubectl nvidia-smi; do
  command -v "$b" >/dev/null || { echo "missing dependency: $b" >&2; exit 1; }
done

nvidia-smi -L >/dev/null 2>&1 || {
  echo "nvidia-smi cannot see a GPU. this rung needs a real one on the host." >&2
  echo "see docs/runbooks/driver-library-mismatch.md if it used to work" >&2; exit 1; }
echo "gpu         $(nvidia-smi --query-gpu=name,compute_cap,memory.total --format=csv,noheader)"

# kind has no --gpus flag, so the node container inherits GPU access only if the
# nvidia runtime is docker's DEFAULT. this is a host change and needs your sudo,
# so print the exact commands rather than half-applying them.
RT="$(docker info --format '{{.DefaultRuntime}}' 2>/dev/null || echo unknown)"
if [[ "$RT" != "nvidia" ]]; then
  cat >&2 <<MSG
docker's default runtime is '$RT', and kind gives the node container no GPU unless
it is 'nvidia'. kind has no --gpus flag, which is why this is a host setting.

Run these, then re-run make gpu-kind:

  sudo nvidia-ctk runtime configure --runtime=docker --set-as-default
  sudo nvidia-ctk config --in-place --set accept-nvidia-visible-devices-as-volume-mounts=true
  sudo systemctl restart docker

The second line matters: without it the plugin inside the kind node cannot claim
devices, and you get a node advertising 0 GPUs with no error anywhere.

To undo later:
  sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker
MSG
  exit 1
fi
echo "runtime     nvidia is docker's default"

kind get clusters 2>/dev/null | grep -qx "$CLUSTER" \
  || kind create cluster --name "$CLUSTER" --config "$REPO/lab/gpu-kind/kind.yaml" --wait 120s

CTX="$(kubectl config current-context)"
[[ "$CTX" == "kind-$CLUSTER" ]] || {
  echo "context is '$CTX', expected 'kind-$CLUSTER'" >&2; exit 1; }
echo "context     $CTX"

# does the node container itself see the GPU? if this fails the plugin never had a
# chance, and the error is far clearer here than three layers up.
docker exec "${CLUSTER}-control-plane" nvidia-smi -L >/dev/null 2>&1 \
  && echo "node        sees the GPU" \
  || { echo "the kind node container cannot see the GPU. re-check the two nvidia-ctk commands above." >&2; exit 1; }

# Layer 3 inside kind. The node has the driver (55 libs, every /dev/nvidia* node,
# working nvidia-smi) because the OUTER docker nvidia runtime injected it. But pods
# are started by the INNER containerd, which knows nothing about NVIDIA, so without
# this the plugin advertises a GPU that never reaches any container.
#
# That state is the trap: allocatable=1, pod Scheduled, nvidia-smi not found inside
# it. The device plugin only publishes a number and device IDs; injection is the
# runtime's job. Exactly what fake-gpu-operator simulates permanently.
if ! docker exec "${CLUSTER}-control-plane" sh -c 'command -v nvidia-ctk' >/dev/null 2>&1; then
  echo "toolkit     installing inside the node (layer 3 for the inner containerd)"
  docker exec "${CLUSTER}-control-plane" bash -c '
    set -e
    # no gpg in the kind image, so take the ascii key and mark the repo trusted
    curl -fsSL -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg https://nvidia.github.io/libnvidia-container/gpgkey
    curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
      | sed "s#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg trusted=yes] https://#g" \
      > /etc/apt/sources.list.d/nvidia-container-toolkit.list
    apt-get update -qq >/dev/null 2>&1
    apt-get install -y -qq nvidia-container-toolkit >/dev/null 2>&1
  ' || { echo "toolkit install inside the node failed" >&2; exit 1; }
fi

# writes a drop-in to /etc/containerd/conf.d/99-nvidia.toml, NOT config.toml, which
# imports conf.d/*.toml. grepping config.toml shows 0 matches and looks like a
# failure. `containerd config dump` is what tells the truth.
docker exec "${CLUSTER}-control-plane" nvidia-ctk runtime configure --runtime=containerd --set-as-default >/dev/null 2>&1
docker exec "${CLUSTER}-control-plane" systemctl restart containerd
RT_IN="$(docker exec "${CLUSTER}-control-plane" sh -c "containerd config dump 2>/dev/null | grep -m1 default_runtime_name" | tr -d " '\"" | cut -d= -f2)"
[[ "$RT_IN" == "nvidia" ]] || { echo "inner containerd default runtime is '$RT_IN', expected nvidia" >&2; exit 1; }
echo "containerd  inner runtime is nvidia (drop-in at conf.d/99-nvidia.toml)"

for _ in $(seq 24); do
  kubectl get node "${CLUSTER}-control-plane" --no-headers 2>/dev/null | grep -q " Ready" && break
  sleep 5
done

kubectl apply -f "https://raw.githubusercontent.com/NVIDIA/k8s-device-plugin/${PLUGIN_VERSION}/deployments/static/nvidia-device-plugin.yml" >/dev/null
# our delta from upstream, kept as a reviewable file rather than inline json
kubectl patch ds -n kube-system nvidia-device-plugin-daemonset --type=strategic \
  --patch-file "$REPO/lab/gpu-kind/device-plugin-patch.yaml" >/dev/null
kubectl -n kube-system rollout status ds/nvidia-device-plugin-daemonset --timeout=180s >/dev/null
echo "plugin      $PLUGIN_VERSION patched and running"

for _ in $(seq 30); do
  GPUS="$(kubectl get node "${CLUSTER}-control-plane" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}' 2>/dev/null || true)"
  [[ -n "$GPUS" && "$GPUS" != "0" ]] && break
  sleep 2
done
[[ -n "${GPUS:-}" && "$GPUS" != "0" ]] || {
  echo "node still advertises 0 GPUs. kubectl logs -n kube-system ds/nvidia-device-plugin-daemonset" >&2; exit 1; }
echo "allocatable nvidia.com/gpu = $GPUS   (real, not simulated)"
echo "            allocatable is NOT proof. make gpu-kind-test runs actual CUDA."
echo
echo "  make gpu-kind-test    run actual CUDA in a pod that requested a GPU"
echo "  make gpu-kind-down    delete the cluster"
