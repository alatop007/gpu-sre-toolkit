#!/usr/bin/env bash
set -euo pipefail

# Unit-test the GPU alert rules. No cluster, no Prometheus, no exporter, no GPU.
#
# The rules live in a PrometheusRule CRD, which promtool cannot read. Rather than
# keep a second copy that drifts, .spec.groups is extracted from the CRD at test
# time, so what is tested is exactly what gets deployed.
#
# This is the only way to prove GPUXidError at all: the kind lab's fake exporter
# emits no Xid metric, so no free environment can make that rule fire against live
# data. A rule you have never seen fire is decoration.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
MON="$REPO/lab/monitoring"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:v3.7.3}"

# Skipped loudly, never silently, matching how lint treats shellcheck and tflint.
# CI has docker, so the rules always get tested there; a laptop without it still
# gets a green `make test` but is told exactly what did not run.
if ! command -v docker >/dev/null || ! docker info >/dev/null 2>&1; then
  echo "alert rules   docker unavailable, skipped (CI runs these)"
  exit 0
fi

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

python3 - "$MON/gpu-alerts.yaml" "$WORK/extracted.yaml" <<'PY'
import sys, yaml
crd = yaml.safe_load(open(sys.argv[1]))
assert crd.get("kind") == "PrometheusRule", f"expected a PrometheusRule, got {crd.get('kind')}"
groups = crd["spec"]["groups"]
yaml.safe_dump({"groups": groups}, open(sys.argv[2], "w"), sort_keys=False)
n = sum(len(g["rules"]) for g in groups)
print(f"  extracted {n} rules from {len(groups)} groups")
PY

cp "$MON/gpu-alerts.test.yaml" "$WORK/test.yaml"

# `check rules` is the syntax pass; `test rules` actually evaluates the series.
# Both, because a rule can be valid PromQL and still never fire.
# --user: mktemp -d is 0700 and the prometheus image runs as nobody, so without
# this the container cannot read its own mounted rules and reports a bare
# "permission denied" that looks like a promtool problem.
DOCKER_RUN=(docker run --rm --entrypoint promtool --user "$(id -u):$(id -g)"
            -v "$WORK:/rules:ro" "$PROM_IMAGE")

# `check rules` is the syntax pass; `test rules` actually evaluates the series.
# Both, because a rule can be valid PromQL and still never fire.
"${DOCKER_RUN[@]}" check rules /rules/extracted.yaml | sed 's/^/  /'
"${DOCKER_RUN[@]}" test rules /rules/test.yaml | sed 's/^/  /'
