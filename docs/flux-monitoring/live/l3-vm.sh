#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_l0
if [[ "$site" != site-a ]]; then
  echo 'VM check applies to Site A'
  exit 0
fi
: "${VM_QUERY_BASE:?Set the approved read-only VictoriaMetrics query URL}"
base=$VM_QUERY_BASE
while [[ "$base" == */ ]]; do base=${base%/}; done
[[ "$base" == http://* || "$base" == https://* ]] || die "Invalid VictoriaMetrics URL"
start=$(cat "$e/L0.epoch")
end=$(date +%s)
phase=L3
[[ ! -f "$e/L4.cluster-restored" ]] || phase=L4
out="$e/$phase.vm.$end.json"
curl --fail --silent --show-error --max-time 20 --get "$base/api/v1/query_range" \
  --data-urlencode 'query=min_over_time(up{site="jammy-a",job="vm",target=~"vmagent-a[12]"}[30s])' \
  --data-urlencode "start=$start" --data-urlencode "end=$end" \
  --data-urlencode 'step=30s' > "$out"
jq -e --argjson start "$start" --argjson end "$end" '
  def good:
    .values | length > 0 and .[0][0] >= $start and .[0][0] - $start <= 60
      and .[-1][0] <= $end and $end - .[-1][0] <= 60
      and all(.[]; (.[1]|tonumber) > 0);
  def gaps:
    .values as $v | all(range(1; $v|length); . as $i |
      ($v[$i][0]-$v[$i-1][0]) > 0 and ($v[$i][0]-$v[$i-1][0]) <= 60);
  .status=="success" and .data.resultType=="matrix" and
    (.data.result | (map(.metric.target) | unique)==["vmagent-a1","vmagent-a2"]
      and all(.[]; good and gaps))
' "$out" > /dev/null || die "VictoriaMetrics: vmagent-a1/a2 coverage or sample value failed ($phase)"
printf '%s VM PASS: vmagent-a1 and vmagent-a2, maximum gap 60s\n' "$phase"
