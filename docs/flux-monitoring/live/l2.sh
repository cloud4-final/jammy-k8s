#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_l0
[[ -f "$e/L1.complete" && ! -e "$e/L4.started" ]] || die "L2 requires completed L1 and no L4"
rev=$(revision)
mutating_k -n flux-system patch kustomization monitoring --type=merge -p '{"spec":{"suspend":true}}'
[[ $(k -n flux-system get kustomization monitoring -o jsonpath='{.spec.suspend}') == true ]] ||
  die "Kustomization is not suspended"
[[ ! -e "$e/L4.started" ]] || die "L4 already started"
# Resume is a single write. The rest of L2 only observes the controller.
mutating_k -n monitoring patch hr monitoring --type=merge -p '{"spec":{"suspend":false}}'
date +%s > "$e/L2.resumed"
deadline=$((SECONDS + 180))
while :; do
  [[ ! -e "$e/L4.started" ]] || die "L2 interrupted by L4"
  h history monitoring -o json > "$e/L2.history"
  if jq -e --argjson rev "$rev" --slurpfile before "$e/L0.history" '
      .[-1] | .revision==$rev+1 and .status=="deployed" and
      (.chart|split("+")[0])==($before[0][-1].chart|split("+")[0]) and .description=="Upgrade complete"
    ' "$e/L2.history" > /dev/null; then break; fi
  status=$(jq -er '.[-1].status' "$e/L2.history")
  [[ "$status" != failed ]] || die "L2 Helm upgrade failed"
  (( SECONDS < deadline )) || die "L2 expected upgrade revision did not deploy"
  sleep 1
done
k -n monitoring wait --for=condition=Ready hr/monitoring --timeout=180s
h get manifest monitoring > "$e/L2.manifest"
for stage in L0 L2; do
  normalize < "$e/$stage.manifest" | jq -S '
    map_values(del(.metadata.labels["helm.toolkit.fluxcd.io/name"], .metadata.labels["helm.toolkit.fluxcd.io/namespace"]))
  ' > "$e/$stage.adoption"
done
compare objects "$e/L0.adoption" "$e/L2.adoption"
pods > "$e/L2.pods"
compare pods "$e/L0.pods" "$e/L2.pods"
printf 'L2 PASS: revision %s\n' "$((rev+1))"
