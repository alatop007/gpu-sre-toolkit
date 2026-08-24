#!/usr/bin/env bash
set -euo pipefail

# Cross-check every metric the dashboard AND the alert rules depend on against
# what Prometheus is actually scraping.
#
# This catches a failure that is invisible from the UI: a panel querying a metric
# nobody emits draws empty axes, which looks exactly like a healthy GPU reading
# zero. An ALERT on a metric nobody emits is worse: it never fires, and a rule that
# never fires is indistinguishable from a rule with nothing to report.
#
# Neither shows up as an error anywhere. You find out during an incident.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MON="$HERE/../lab/monitoring"
PROM="${PROM_URL:-http://localhost:9090}"

command -v jq >/dev/null || { echo "missing dependency: jq" >&2; exit 1; }
curl -sf "$PROM/-/ready" >/dev/null 2>&1 || {
  echo "no Prometheus at $PROM. run: make lab-up" >&2; exit 1; }

# every DCGM_* identifier referenced by either artifact
METRICS="$(
  { grep -ohE 'DCGM_FI_[A-Z0-9_]+' "$MON/gpu-dashboard.json" 2>/dev/null || true
    grep -ohE 'DCGM_FI_[A-Z0-9_]+' "$MON/gpu-alerts.yaml"    2>/dev/null || true
  } | sort -u
)"
[[ -n "$METRICS" ]] || { echo "no DCGM metrics referenced anywhere, which is itself suspicious" >&2; exit 1; }

printf '%-34s %-8s %s\n' "METRIC" "SERIES" "REFERENCED BY"
live=0; dead=0
while read -r m; do
  [[ -n "$m" ]] || continue
  n="$(curl -sf --get "$PROM/api/v1/query" --data-urlencode "query=$m" 2>/dev/null \
        | jq -r '.data.result | length' 2>/dev/null || echo 0)"
  where=""
  grep -q "$m" "$MON/gpu-dashboard.json" 2>/dev/null && where="dashboard"
  grep -q "$m" "$MON/gpu-alerts.yaml" 2>/dev/null && where="${where:+$where + }alerts"
  if [[ "${n:-0}" -gt 0 ]]; then
    printf '  %-32s %-8s %s\n' "$m" "$n" "$where"; live=$((live+1))
  else
    printf '  %-32s %-8s %s   <-- NO DATA\n' "$m" "0" "$where"; dead=$((dead+1))
  fi
done <<< "$METRICS"

echo
echo "  $live with data, $dead with none, in this environment"
if [[ "$dead" -gt 0 ]]; then
  cat <<'MSG'

  Metrics with no data are not a failure here. The fake exporter emits only
  utilisation and framebuffer, by design, and that is what makes the kind lab
  free. What matters is knowing WHICH panels and rules are therefore inert:

    - a panel on a missing metric draws empty axes, not an error
    - an ALERT on a missing metric never fires, and looks healthy forever

  Run this against a real cluster before believing your alert coverage. Anything
  still reading NO DATA there is a rule you think you have and do not.
MSG
fi
