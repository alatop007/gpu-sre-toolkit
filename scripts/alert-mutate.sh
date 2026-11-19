#!/usr/bin/env bash
set -uo pipefail

# Mutation-test the GPU alert rules: break each rule on purpose and confirm the
# promtool suite goes red. A green suite only says the rules agree with the
# tests. This says the tests would notice if the rules were wrong.
#
# 28 promtool runs, about 15s. Part of `make test`, so CI refuses a change that
# weakens the suite as well as one that breaks a rule.
#
# TEST_FILE points it at another suite, which is how you measure what an older
# version of the tests would have let through:
#   git show HEAD~1:lab/monitoring/gpu-alerts.test.yaml > /tmp/old.yaml
#   TEST_FILE=/tmp/old.yaml make alert-mutate

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MON="$HERE/../lab/monitoring"
RULES="$MON/gpu-alerts.yaml"
TEST_FILE="${TEST_FILE:-$MON/gpu-alerts.test.yaml}"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:v3.7.3}"

# skipped loudly, never silently, the same way alert-test is. CI has docker, so
# the mutations always run there.
if ! command -v docker >/dev/null || ! docker info >/dev/null 2>&1; then
  echo "alert mutants docker unavailable, skipped (CI runs these)"
  exit 0
fi

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cp "$TEST_FILE" "$WORK/test.yaml"

# expectation | label | python applied to the extracted groups
#   killed:   the suite must go red
#   accepted: survives, and the reason is written down in docs/testing.md
MUTATIONS=(
  "killed|delete GPUXidError|drop('GPUXidError')"
  "killed|delete GPUUncorrectableECC|drop('GPUUncorrectableECC')"
  "killed|delete GPUHot|drop('GPUHot')"
  "killed|delete GPUThermalThrottling|drop('GPUThermalThrottling')"
  "killed|delete GPUPowerThrottling|drop('GPUPowerThrottling')"
  "killed|delete GPUZombie|drop('GPUZombie')"
  "killed|delete DCGMExporterDown|drop('DCGMExporterDown')"
  "killed|delete GPUMonitoringBlind|drop('GPUMonitoringBlind')"
  "killed|Xid: back to increase(), the original bug|expr('GPUXidError', 'increase(DCGM_FI_DEV_XID_ERRORS[5m]) > 0')"
  "killed|Xid: > 0 becomes > 50|expr('GPUXidError', 'DCGM_FI_DEV_XID_ERRORS > 50')"
  "killed|ECC: single-bit metric instead of double-bit|expr('GPUUncorrectableECC', 'increase(DCGM_FI_DEV_ECC_SBE_VOL_TOTAL[10m]) > 0')"
  "killed|Hot: threshold 83 becomes 95|expr('GPUHot', 'DCGM_FI_DEV_GPU_TEMP > 95')"
  "killed|Hot: for 5m becomes 0m|dur('GPUHot', '0m')"
  "killed|Thermal: sampled clock instead of the counter|expr('GPUThermalThrottling', 'DCGM_FI_DEV_SM_CLOCK < 1500')"
  "killed|Thermal: power metric by copy-paste|expr('GPUThermalThrottling', 'increase(DCGM_FI_DEV_POWER_VIOLATION[10m]) > 0')"
  "killed|Thermal: for 5m becomes 0m|dur('GPUThermalThrottling', '0m')"
  "killed|Power: sampled clock instead of the counter|expr('GPUPowerThrottling', 'DCGM_FI_DEV_SM_CLOCK < 1500')"
  "killed|Power: thermal metric by copy-paste|expr('GPUPowerThrottling', 'increase(DCGM_FI_DEV_THERMAL_VIOLATION[10m]) > 0')"
  "killed|Power: counter level instead of growth|expr('GPUPowerThrottling', 'DCGM_FI_DEV_POWER_VIOLATION > 0')"
  "killed|Power: for 5m becomes 0m|dur('GPUPowerThrottling', '0m')"
  "killed|Zombie: == 0 becomes < 5|expr('GPUZombie', 'avg_over_time(DCGM_FI_DEV_GPU_UTIL[30m]) < 5')"
  "killed|Zombie: 30m window becomes 5m|expr('GPUZombie', 'avg_over_time(DCGM_FI_DEV_GPU_UTIL[5m]) == 0')"
  "killed|Zombie: for 30m becomes 0m|dur('GPUZombie', '0m')"
  "killed|ExporterDown: for 15m becomes 30s|dur('DCGMExporterDown', '30s')"
  "accepted|ExporterDown: for 15m becomes 5m|dur('DCGMExporterDown', '5m')"
  "killed|Blind: absent() becomes sum(up) == 0|expr('GPUMonitoringBlind', 'sum(up{job=\"nvidia-dcgm-exporter\"}) == 0')"
  "killed|Blind: absent() becomes up == 0|expr('GPUMonitoringBlind', 'up{job=\"nvidia-dcgm-exporter\"} == 0')"
  "killed|Blind: for 10m becomes 0m|dur('GPUMonitoringBlind', '0m')"
)

# returns 0 when the suite passes against the mutated rules
run_suite() {
  python3 - "$RULES" "$WORK/extracted.yaml" "$1" <<'PY' || return 2
import sys, yaml
groups = yaml.safe_load(open(sys.argv[1]))["spec"]["groups"]

def rule(name):
    for g in groups:
        for r in g["rules"]:
            if r["alert"] == name:
                return r
    raise SystemExit(f"no rule named {name}: the mutation list is out of date")

def drop(name):
    rule(name)
    for g in groups:
        g["rules"] = [r for r in g["rules"] if r["alert"] != name]

def expr(name, e): rule(name)["expr"] = e
def dur(name, d):  rule(name)["for"] = d

exec(sys.argv[3])
# promtool rejects a group with no rules, which would read as a kill
groups[:] = [g for g in groups if g["rules"]]
yaml.safe_dump({"groups": groups}, open(sys.argv[2], "w"), sort_keys=False)
PY
  docker run --rm --entrypoint promtool --user "$(id -u):$(id -g)" \
    -v "$WORK:/rules:ro" "$PROM_IMAGE" test rules /rules/test.yaml >/dev/null 2>&1
}

# the control first. if the unmutated rules do not pass, every "kill" below
# would be the suite failing for its own reasons
if ! run_suite "pass"; then
  echo "control failed: the suite is red before any mutation. fix make alert-test first." >&2
  exit 1
fi

killed=0; accepted=0; escaped=0
for m in "${MUTATIONS[@]}"; do
  IFS='|' read -r want label code <<<"$m"
  run_suite "$code"; rc=$?
  if [ "$rc" -eq 2 ]; then
    printf '  ?         %s\n' "$label"; escaped=$((escaped+1)); continue
  fi
  if [ "$rc" -ne 0 ]; then
    if [ "$want" = accepted ]; then
      printf '  killed    %s   (listed as accepted: promote it)\n' "$label"
    else
      printf '  killed    %s\n' "$label"
    fi
    killed=$((killed+1))
  elif [ "$want" = accepted ]; then
    printf '  accepted  %s\n' "$label"; accepted=$((accepted+1))
  else
    printf '  SURVIVED  %s\n' "$label"; escaped=$((escaped+1))
  fi
done

echo
echo "  ${#MUTATIONS[@]} mutations: $killed killed, $accepted accepted, $escaped escaped"
if [ "$escaped" -gt 0 ]; then
  echo "  an escaped mutation means the tests are weak, not that the mutation is harmless"
  exit 1
fi
