#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER="${KWOK_CLUSTER:-karpenter-kwok}"
kind delete cluster --name "$CLUSTER"
# the clone is a build cache, not source. KARPENTER_KEEP_SRC=1 keeps it so the
# next run skips a fetch and a Go build.
if [[ -z "${KARPENTER_KEEP_SRC:-}" ]]; then
  rm -rf "$HERE/../.karpenter-src"
  echo "removed .karpenter-src (KARPENTER_KEEP_SRC=1 to keep it)"
fi
