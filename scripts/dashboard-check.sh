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

# Is anything actually being scraped? Without this, a run made too early prints
# "0 with data, 8 with none", which is indistinguishable from an exporter that is
# genuinely broken. Measured 2026-08-26: the dcgm ServiceMonitor takes 2 to 3 min
# after `make lab-up` returns to become a live target, and the whole window looks
# identical to total failure. On a paid cluster that is a wrong answer to the one
# question this script exists to answer.
TARGETS="$(curl -sf "$PROM/api/v1/targets?state=any" 2>/dev/null || echo '{}')"
up="$(jq '[.data.activeTargets[]? | select(.scrapePool // "" | test("dcgm";"i")) | select(.health=="up")] | length' <<<"$TARGETS" 2>/dev/null || echo 0)"
notup="$(jq -r '[.data.activeTargets[]? | select(.scrapePool // "" | test("dcgm";"i")) | select(.health!="up") | "\(.scrapeUrl) \(.health) \(.lastError)"] | .[]' <<<"$TARGETS" 2>/dev/null || true)"

printf 'exporter targets up: %s\n' "${up:-0}"
[[ -n "$notup" ]] && printf '  unhealthy: %s\n' "$notup"
echo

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

if [[ "${up:-0}" -eq 0 ]]; then
  cat <<'MSG'

  NOTHING IS BEING SCRAPED. No DCGM exporter target is up, so every NO DATA above
  is a statement about the scrape, not about your rules. This run answers nothing.

  Most often it is simply too early: give the ServiceMonitor 2 to 3 minutes after
  make lab-up and run this again. If it persists, the ServiceMonitor is present,
  valid and ignored, which needs the release label and the exporter's port name:

    kubectl get servicemonitor -A -l release=kps
    curl -s localhost:9090/api/v1/scrape_pools | jq -r '.data.scrapePools[]' | grep -i dcgm
MSG
  exit 1
fi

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
