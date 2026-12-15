#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"
repo_setup
[[ ! -e "$e/L0.complete" ]] || die "Use a fresh evidence directory for L0"
inventory > "$e/L0.inventory"
[[ ! -s "$e/L0.inventory" ]] || die "Flux inventory is not empty"
k get ns -o name > "$e/L0.namespaces"
h history monitoring -o json > "$e/L0.history"
rev=$(revision)
h get manifest monitoring > "$e/L0.manifest"
h get values monitoring -o json | jq -S . > "$e/L0.values"
pods > "$e/L0.pods"
objects > "$e/L0.objects"
[[ $(jq length "$e/L0.objects") == 27 ]] || die "Expected 27 live objects"

scratch=$(mktemp -d "$e/.l0.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ "$ciphertext_type" == fixture ]]; then
  git -C "$repo" show "$fixture_sha:clusters/$site/monitoring/secret-values.sops.yaml" > "$scratch/fixture.sops.yaml"
  ciphertext="$scratch/fixture.sops.yaml"
fi
export SOPS_AGE_KEY_FILE="$AGE_KEY_FILE"
sops decrypt "$ciphertext" | python3 -c '
import base64,sys,yaml
s=yaml.safe_load(sys.stdin)
sys.stdout.write(s["stringData"]["values.yaml"] if "stringData" in s else base64.b64decode(s["data"]["values.yaml"]).decode())
' > "$scratch/site-private.yaml"
h template monitoring "$chart" -f "$chart/values.yaml" -f "$chart/values-$site.yaml" \
  -f "$scratch/site-private.yaml" | normalize > "$scratch/render"
normalize < "$e/L0.manifest" > "$scratch/baseline"
compare objects "$scratch/baseline" "$scratch/render"
date +%s > "$e/L0.epoch"
printf '%s\n' "$fixture_sha" > "$e/L0.fixture"
printf '%s\n' "$target" > "$scratch/complete"
mv "$scratch/complete" "$e/L0.complete"
printf 'L0 PASS: revision %s, 27 objects, %s Ready pods, empty Flux inventory\n' "$rev" "$(jq length "$e/L0.pods")"
