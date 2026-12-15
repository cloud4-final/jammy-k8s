#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_l0
rev=$(revision)
mutation revert

ns=$(k get ns flux-system --ignore-not-found -o name)
if [[ -n "$ns" ]]; then
  # Absence is expected after partial L1. If suspend cannot be verified,
  # proceed directly to scaling instead of waiting on Helm.
  ks=$(k -n flux-system get kustomization monitoring -o name 2>/dev/null) || ks=
  hr=$(k -n monitoring get hr monitoring -o name 2>/dev/null) || hr=
  if [[ -n "$ks" ]]; then
    f suspend kustomization monitoring -n flux-system || echo 'Kustomization suspend unconfirmed' >&2
  fi
  if [[ -n "$hr" ]]; then
    f suspend helmrelease monitoring -n monitoring || echo 'HelmRelease suspend unconfirmed' >&2
  fi
  ks_suspended=$(k -n flux-system get kustomization monitoring -o jsonpath='{.spec.suspend}' 2>/dev/null) || ks_suspended=unknown
  hr_suspended=$(k -n monitoring get hr monitoring -o jsonpath='{.spec.suspend}' 2>/dev/null) || hr_suspended=unknown
  if [[ "$ks_suspended" == true && "$hr_suspended" == true ]]; then
    deadline=$((SECONDS + 300))
    while (( SECONDS < deadline )); do
      status=$(helm_status) || break
      [[ "$status" == pending-* ]] || break
      sleep 3
    done
  fi
  deployments=$(k -n flux-system get deployment -o name)
  if [[ -n "$deployments" ]]; then
    k -n flux-system scale deployment --all --replicas=0
  fi
  deadline=$((SECONDS + 90))
  while :; do
    flux_pods=$(k -n flux-system get pods -o name)
    [[ -n "$flux_pods" ]] || break
    if (( SECONDS >= deadline )); then
      printf 'Flux pods still present after scale-to-zero:\n%s\n' "$flux_pods" >&2
      die "Inspect Flux pod/node termination and retry L4 after all controller pods stop"
    fi
    sleep 2
  done
fi
inventory > "$e/L4.before-uninstall.inventory"
if awk '/^namespace\/flux-system$|^customresourcedefinition\.|^clusterrole(binding)?\./ { found=1 } END { exit !found }' \
  "$e/L4.before-uninstall.inventory"; then
  f uninstall --silent
fi
ns=$(k get ns flux-system --ignore-not-found -o name)
if [[ -n "$ns" ]]; then
  k wait --for=delete ns/flux-system --timeout=90s ||
    [[ -z $(k get ns flux-system --ignore-not-found -o name) ]] ||
    die "Flux namespace deletion incomplete"
fi
k -n monitoring delete secret monitoring-secret-values --ignore-not-found

status=$(helm_status) || status=unknown
rollback=false
if [[ "$status" != deployed ]]; then
  printf 'L4 rollback required: Helm status %s\n' "$status"
  rollback=true
fi
if ! objects > "$e/L4.pre-rollback.objects"; then
  printf 'L4 rollback required: live object snapshot failed\n' >&2
  rollback=true
elif ! cmp -s "$e/L0.objects" "$e/L4.pre-rollback.objects"; then
  compare objects "$e/L0.objects" "$e/L4.pre-rollback.objects" || true
  rollback=true
fi
if ! h get manifest monitoring > "$e/L4.pre-rollback.manifest" ||
   ! cmp -s "$e/L0.manifest" "$e/L4.pre-rollback.manifest"; then
  echo 'L4 rollback required: Helm manifest unavailable or differs'
  rollback=true
fi
if ! h get values monitoring -o json | jq -S . > "$e/L4.pre-rollback.values" ||
   ! cmp -s "$e/L0.values" "$e/L4.pre-rollback.values"; then
  compare values "$e/L0.values" "$e/L4.pre-rollback.values" || true
  rollback=true
fi
if "$rollback"; then
  h rollback monitoring "$rev" --server-side=false --wait=watcher --timeout 180s
fi

h history monitoring -o json > "$e/L4.history"
h list --filter '^monitoring$' -o json > "$e/L4.list"
jq -e 'length==1 and .[0].status=="deployed"' "$e/L4.list" > /dev/null
h get manifest monitoring > "$e/L4.manifest"
h get values monitoring -o json | jq -S . > "$e/L4.values"
objects > "$e/L4.objects"
pods > "$e/L4.pods"
inventory > "$e/L4.inventory"

failed=0
if ! cmp -s "$e/L0.manifest" "$e/L4.manifest"; then
  normalize < "$e/L0.manifest" > "$e/L0.manifest.json"
  normalize < "$e/L4.manifest" > "$e/L4.manifest.json"
  compare objects "$e/L0.manifest.json" "$e/L4.manifest.json" || true
  echo 'FAIL L4.manifest byte equality' >&2
  failed=1
else
  echo 'PASS L4.manifest'
fi
for field in values objects pods inventory; do
  compare "$field" "$e/L0.$field" "$e/L4.$field" || failed=1
done
(( failed == 0 )) || die "L4 equality checks failed"
jq -e 'length > 0' "$e/L4.pods" > /dev/null
touch "$e/L4.cluster-restored"
if [[ "$site" == site-a ]]; then
  "$(dirname "$0")/l3-vm.sh" "$@"
fi
jq -r '.[-1] | "L4 PASS: revision \(.revision), \(.status), \(.description)"' "$e/L4.history"
