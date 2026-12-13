#!/usr/bin/env bash
set -euo pipefail

die() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# == 5 ]] || die "Usage: $0 SITE KUBECONFIG API_URL MERGE_SHA EVIDENCE_DIR"
site=$1 cfg=$2 api=$3 sha=$4 e=$5
[[ "$site" == site-a || "$site" == site-b ]] || die "Invalid SITE"
[[ "$sha" == 0cbf28580ee3f73f919f8500764fcb306283ddbe ]] || die "Unexpected MERGE_SHA"
[[ -f "$cfg" && "$api" == https://* ]] || die "Expected kubeconfig file and HTTPS API URL"
umask 077
mkdir -p "$e"
e=$(cd "$e" && pwd)
[[ $(stat -c '%a' "$e" 2>/dev/null || stat -f '%Lp' "$e") == 700 ]] ||
  die "Evidence directory must have mode 700"

helm_bin=$(command -v helm-v4.3.2 || command -v helm)
version=$("$helm_bin" version --short)
printf 'Helm %s (%s)\n' "$version" "$helm_bin"
[[ "$version" == v4.3.2 || "$version" == v4.3.2+* ]] || die "Helm v4.3.2 required"

ctx=$(kubectl --kubeconfig "$cfg" config current-context)
[[ -n "$ctx" ]] || die "No kubeconfig context"
cluster_field() {
  kubectl --kubeconfig "$cfg" --context "$ctx" config view --minify -o "jsonpath={.clusters[0].cluster.$1}"
}
[[ $(cluster_field insecure-skip-tls-verify) != true ]] || die "Kubeconfig must verify TLS"
configured_api=$(cluster_field server)
k_args=() h_args=() f_args=()
if [[ "$configured_api" != "$api" ]]; then
  k_args=(--server "$api")
  h_args=(--kube-apiserver "$api")
  f_args=(--server "$api")
fi
tls_name=$(cluster_field tls-server-name)
if [[ -n "$tls_name" ]]; then
  k_args+=(--tls-server-name "$tls_name")
  h_args+=(--kube-tls-server-name "$tls_name")
  f_args+=(--tls-server-name "$tls_name")
fi
k() { kubectl --kubeconfig "$cfg" --context "$ctx" ${k_args[@]+"${k_args[@]}"} --request-timeout=20s "$@"; }
h() { "$helm_bin" --kubeconfig "$cfg" --kube-context "$ctx" ${h_args[@]+"${h_args[@]}"} -n monitoring "$@"; }
f() { flux --kubeconfig "$cfg" --context "$ctx" ${f_args[@]+"${f_args[@]}"} --timeout=90s "$@"; }
# Serialize short mutation commands with the L4 marker. A terminated process
# releases its lock automatically once any in-flight kubectl command exits.
mutation() {
  python3 - "$e" "$@" <<'PYLOCK'
import fcntl,os,sys
from pathlib import Path
root,mode,*cmd=sys.argv[1:]
root=Path(root)
with (root/".mutation.lock").open("a") as lock:
    fcntl.flock(lock,fcntl.LOCK_EX)
    marker=root/"L4.started"
    if mode=="revert":
        marker.touch()
    elif marker.exists():
        sys.exit("L4 already started")
    else:
        os.set_inheritable(lock.fileno(),True)
        os.execvp(cmd[0],cmd)
PYLOCK
}
mutating_k() {
  mutation forward kubectl --kubeconfig "$cfg" --context "$ctx" ${k_args[@]+"${k_args[@]}"} --request-timeout=20s "$@"
}
ns_uid=$(k get namespace monitoring -o jsonpath='{.metadata.uid}')
[[ -n "$ns_uid" ]] || die "API TLS/connectivity or monitoring namespace check failed"
target="$site $sha $ns_uid"
printf 'API TLS/connectivity PASS (%s)\n' "$ctx"
require_l0() {
  [[ -f "$e/L0.complete" && $(cat "$e/L0.complete") == "$target" ]] ||
    die "L0 evidence missing or belongs to a different target"
}
helm_status() { h status monitoring -o json | jq -er '.info.status'; }
revision() { jq -er '.[-1] | select(.status=="deployed") | .revision' "$e/L0.history"; }
inventory() {
  {
    k get ns flux-system --ignore-not-found -o name || return
    k get crd -o name | awk '/toolkit\.fluxcd\.io$/' || return
    k get clusterrole,clusterrolebinding -l app.kubernetes.io/part-of=flux -o name || return
    k get clusterrole,clusterrolebinding -o name | awk '/fluxcd|flux-system/' || return
    k -n monitoring get secret monitoring-secret-values --ignore-not-found -o name || return
  } | sort -u
}
pods() {
  k -n monitoring get pods -o json | jq -eS '
    def states: map({name,restartCount}) | sort_by(.name);
    [.items[] | {
      name:.metadata.name, uid:.metadata.uid, phase:.status.phase,
      terminating:(.metadata.deletionTimestamp != null),
      ready:(any(.status.conditions[]?; .type=="Ready" and .status=="True")
        and ((.status.containerStatuses // []) | length > 0 and all(.[]; .ready == true))),
      restarts:((.status.containerStatuses // []) | states),
      initRestarts:((.status.initContainerStatuses // []) | states)
    }] | sort_by(.name)
    | if length == 0 then error("No monitoring pods")
      elif all(.[]; .phase=="Running" and .ready and (.terminating|not)) then .
      else error("Monitoring pods unhealthy: " + (map(select(.phase!="Running" or (.ready|not) or .terminating).name) | join(", "))) end'
}
normalize() {
  python3 -c '
import json,sys,yaml
docs={}
for d in yaml.safe_load_all(sys.stdin):
    if d:
        m=d["metadata"]
        key="/".join((d["apiVersion"],d["kind"],m.get("namespace",""),m["name"]))
        if key in docs:
            sys.exit("Duplicate object: "+key)
        docs[key]=d
json.dump(docs,sys.stdout,sort_keys=True)
'
}
objects() {
  # Use API discovery for scope rather than a list of cluster-scoped kinds.
  python3 - "$e/L0.manifest" "$cfg" "$ctx" "$api" <<'PY' | k get -f - -o json | python3 -c '
import json,sys
d=json.load(sys.stdin)
out={}
for o in d.get("items",[d]):
    o.pop("status",None)
    m=o["metadata"]
    a=dict(m.get("annotations") or {})
    for key in ("deployment.kubernetes.io/revision","kubectl.kubernetes.io/last-applied-configuration"):
        a.pop(key,None)
    m["annotations"]=a
    m["labels"]=m.get("labels") or {}
    for key in ("uid","resourceVersion","generation","managedFields","creationTimestamp","selfLink"):
        m.pop(key,None)
    key="/".join((o["apiVersion"],o["kind"],m.get("namespace",""),m["name"]))
    out[key]=o
json.dump(out,sys.stdout,sort_keys=True)
'
import json,subprocess,sys,yaml
manifest,cfg,ctx,api=sys.argv[1:]
discovery={}
with open(manifest) as stream:
    for obj in yaml.safe_load_all(stream):
        if not obj:
            continue
        version,kind=obj["apiVersion"],obj["kind"]
        if version not in discovery:
            path=("/apis/" if "/" in version else "/api/")+version
            data=subprocess.check_output(["kubectl","--kubeconfig",cfg,"--context",ctx,
                                          "--server",api,"--request-timeout=20s","get","--raw",path])
            discovery[version]={r["kind"]:r["namespaced"] for r in json.loads(data)["resources"]
                                if "/" not in r["name"]}
        meta=obj["metadata"]
        identity={"name":meta["name"]}
        if discovery[version][kind]:
            identity["namespace"]=meta.get("namespace") or "monitoring"
        print("---")
        print(yaml.safe_dump(dict(apiVersion=version,kind=kind,metadata=identity)),end="")
PY
}
compare() {
  local mode=$1 before=$2 after=$3
  if cmp -s "$before" "$after"; then
    printf 'PASS %s\n' "${after##*/}"
    return
  fi
  python3 - "$mode" "$before" "$after" <<'PY'
import json,re,sys
mode,left,right=sys.argv[1:]
try:
    with open(left) as a, open(right) as b:
        a,b=json.load(a),json.load(b)
    if mode=="pods":
        a,b=({o["name"]:o for o in side} for side in (a,b))
    if mode in ("objects","pods"):
        for name in sorted(a.keys()|b.keys()):
            if name not in a or name not in b:
                print(f"{name}: object presence differs",file=sys.stderr)
                continue
            for field in sorted(a[name].keys()|b[name].keys()):
                if a[name].get(field)!=b[name].get(field) or (field in a[name])!=(field in b[name]):
                    print(f"{name}: {field} differs",file=sys.stderr)
    elif mode=="values":
        for field in sorted(a.keys()|b.keys()):
            if a.get(field)!=b.get(field) or (field in a)!=(field in b):
                # Keys at this level are chart fields, never values.
                if re.fullmatch(r"[A-Za-z][A-Za-z0-9]*",field):
                    print(f"monitoring values: {field} differs",file=sys.stderr)
except (OSError,ValueError,TypeError,AttributeError):
    pass
print(f"FAIL {right.rsplit('/',1)[-1]} differs",file=sys.stderr)
sys.exit(1)
PY
}
repo_setup() {
  : "${AGE_KEY_FILE:?Set AGE_KEY_FILE to the authorized site or fixture key}"
  [[ -f "$AGE_KEY_FILE" ]] || die "Missing key file"
  repo=${SOURCE_REPO:-"$e/repo"}
  if [[ ! -d "$repo/.git" && ! -f "$repo/.git" ]]; then
    [[ -z "${SOURCE_REPO:-}" ]] || die "SOURCE_REPO must be an existing checkout"
    git clone --quiet https://github.com/cloud4-final/jammy-k8s "$repo"
    git -C "$repo" checkout --quiet --detach "$sha"
  fi
  [[ $(git -C "$repo" rev-parse HEAD) == "$sha" ]] || die "Source checkout must match MERGE_SHA"
  chart="$repo/deploy/monitoring"
  fixture_sha=${FIXTURE_SHA:-}
  ciphertext="$repo/clusters/$site/monitoring/secret-values.sops.yaml"
  if [[ -n "$fixture_sha" ]]; then
    [[ "$site" == site-b && "$ctx" == k3d-* && "$configured_api" == "$api" &&
       "$api" =~ ^https://(127\.0\.0\.1|localhost):[0-9]+$ && "$fixture_sha" =~ ^[0-9a-f]{40}$ ]] ||
      die "Fixture requires a local Site B k3d context and commit"
    git -C "$repo" merge-base --is-ancestor "$sha" "$fixture_sha"
    ciphertext_type=fixture
  else
    ciphertext_type=pinned
  fi
}
