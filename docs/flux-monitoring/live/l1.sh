#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require_l0
repo_setup
[[ $(cat "$e/L0.fixture") == "$fixture_sha" ]] || die "Fixture commit differs from L0"
[[ ! -e "$e/L4.started" ]] || die "L4 already started"
mkdir "$e/controllers"
cp -R "$repo/clusters/$site/flux-system/." "$e/controllers/"
python3 - "$e/controllers" "$e/sync.yaml" "$sha" "$fixture_sha" <<'PY'
from copy import deepcopy
from pathlib import Path
import sys,yaml
controllers,dest,sha,fixture_sha=sys.argv[1:]
root=Path(controllers)
kfile=root/"kustomization.yaml"
cfg=yaml.safe_load(kfile.read_text())
cfg["resources"].remove("gotk-sync.yaml")
kfile.write_text(yaml.safe_dump(cfg))
source,ks=yaml.safe_load_all((root/"gotk-sync.yaml").read_text())
source["spec"]["ref"]={"commit":sha}
docs=[source,ks]
if fixture_sha:
    fixture=deepcopy(source)
    fixture["metadata"]["name"]="rehearsal-fixture"
    fixture["spec"]["ref"]={"commit":fixture_sha}
    ks["spec"]["sourceRef"]["name"]="rehearsal-fixture"
    docs.insert(1,fixture)
Path(dest).write_text(yaml.safe_dump_all(docs))
PY
mutating_k apply -k "$e/controllers"
echo 'L1 controllers applied'
# Optional local rehearsal stop point, before sync resources are created.
if [[ -n "${FIXTURE_STOP_AFTER_CONTROLLERS:-}" ]]; then
  [[ -n "$fixture_sha" && "$FIXTURE_STOP_AFTER_CONTROLLERS" == 1 ]] || die "Invalid fixture stop point"
  kill -STOP "$$"
fi
k wait --for=condition=Established --timeout=90s crd/gitrepositories.source.toolkit.fluxcd.io \
  crd/kustomizations.kustomize.toolkit.fluxcd.io crd/helmreleases.helm.toolkit.fluxcd.io
mutating_k -n flux-system create secret generic sops-age --from-file="age.agekey=$AGE_KEY_FILE"
mutating_k apply -f "$e/sync.yaml"
k -n flux-system wait --for=condition=Available deployments --all --timeout=180s
for source in flux-system ${fixture_sha:+rehearsal-fixture}; do
  expected=$sha
  [[ "$source" != rehearsal-fixture ]] || expected=$fixture_sha
  k -n flux-system wait --for=condition=Ready "gitrepository/$source" --timeout=180s
  k -n flux-system get gitrepository "$source" -o json |
    jq -e --arg sha "$expected" '.status.artifact.revision | endswith($sha)' > /dev/null
done
k -n flux-system wait --for=condition=Ready kustomization/monitoring --timeout=180s
[[ $(k -n monitoring get hr monitoring -o jsonpath='{.spec.suspend}') == true ]] || die "HelmRelease is not suspended"
h history monitoring -o json > "$e/L1.history"
compare history "$e/L0.history" "$e/L1.history"
touch "$e/L1.complete"
