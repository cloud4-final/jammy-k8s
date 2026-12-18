#!/bin/sh
# Run from any directory. All mutations are confined to a new disposable k3d cluster.
set -eu

for tool in docker k3d kubectl helm jq python3; do
    command -v "$tool" >/dev/null || { echo "Required locally: $tool" >&2; exit 2; }
done
docker info >/dev/null

dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
out=${1:?Supply a new local evidence directory}
umask 077
mkdir "$out"
out=$(CDPATH= cd -- "$out" && pwd)
credentials=$(mktemp -d "${TMPDIR:-/tmp}/jammy-rebalance.XXXXXXXX")
cluster="jammy-rebalance-$(basename "$credentials" | sed 's/.*\.//' | tr '[:upper:]' '[:lower:]')"
export KUBECONFIG="$credentials/kubeconfig"
created=false
cleanup() {
    if [ "$created" = true ]; then
        k3d cluster delete "$cluster"
    fi
    if [ -f "$KUBECONFIG" ]; then
        unlink "$KUBECONFIG"
    fi
    rmdir "$credentials"
}
trap cleanup EXIT

port=$(python3 -c 'import socket; sock = socket.socket(); sock.bind(("127.0.0.1", 0)); print(sock.getsockname()[1])')
k3d cluster create "$cluster" --api-port "127.0.0.1:$port" --servers 1 --agents 3 \
    --image rancher/k3s:v1.37.2-k3s1 --timeout 3m \
    --kubeconfig-update-default=false --kubeconfig-switch-context=false
created=true
k3d kubeconfig get "$cluster" > "$KUBECONFIG"
main="k3d-$cluster-agent-0"
kubectl wait --for=condition=Ready --all nodes --timeout=120s
for pair in "0:app-main" "1:app-a1" "2:app-a2"; do
    kubectl label "node/k3d-$cluster-agent-${pair%:*}" "jammy.io/role=app" \
        "kubernetes.io/hostname=${pair#*:}" --overwrite
done
kubectl taint nodes "$main" rehearsal=absent:NoSchedule
kubectl create namespace jammy
kubectl -n jammy apply -f - <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: jammy-platform-processor
spec:
  replicas: 4
  selector:
    matchLabels: &labels
      app.kubernetes.io/name: jammy-platform
      app.kubernetes.io/instance: jammy-platform
      app.kubernetes.io/component: processor
  template:
    metadata:
      labels: *labels
    spec:
      nodeSelector:
        jammy.io/role: app
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: DoNotSchedule
          matchLabelKeys: [pod-template-hash]
          nodeTaintsPolicy: Honor
          labelSelector:
            matchLabels: *labels
      containers:
        - name: processor
          image: registry.k8s.io/pause:3.10
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: jammy-platform-processor
spec:
  maxUnavailable: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: jammy-platform
      app.kubernetes.io/instance: jammy-platform
      app.kubernetes.io/component: processor
YAML
kubectl -n jammy rollout status deployment/jammy-platform-processor --timeout=120s
kubectl taint nodes "$main" rehearsal-

snapshot() {
    kubectl -n jammy get pods -l app.kubernetes.io/component=processor -o json
}
snapshot > "$out/before.json"
kubectl get nodes -l jammy.io/role=app -o json > "$out/nodes.json"
jq -e --arg main "$main" '
    [.items[].spec.nodeName] | all(. != $main) and (group_by(.) | map(length)) == [2,2]
' "$out/before.json" >/dev/null

release=site-a-processor-rebalance
helm upgrade --install "$release" descheduler --repo https://kubernetes-sigs.github.io/descheduler/ \
    --version 0.37.0 --namespace jammy -f "$dir/values.yaml" --set cmdOptions.v=5
kubectl apply -f "$dir/readonly-rbac.yaml"
kubectl -n jammy get pdb -o json > "$out/pdb.json"
jq -e '.items | length == 1 and .[0].status.disruptionsAllowed == 1' "$out/pdb.json" >/dev/null
test "$(kubectl -n jammy auth can-i create pods --subresource=eviction \
    --as="system:serviceaccount:jammy:$release" || true)" = no

# Exercise the algorithm without waiting ten minutes for this synthetic workload.
policy=$(kubectl -n jammy get configmap "$release" -o 'jsonpath={.data.policy\.yaml}')
local_policy=$(printf '%s\n' "$policy" | sed 's/minPodAge: 10m/minPodAge: 0s/')
test "$policy" != "$local_policy"
kubectl -n jammy patch configmap "$release" --type merge \
    -p "$(jq -nc --arg config "$local_policy" '{data:{"policy.yaml":$config}}')"

kubectl -n jammy create job probe --from="cronjob/$release"
if ! kubectl -n jammy wait --for=condition=Complete job/probe --timeout=120s; then
    kubectl -n jammy describe job probe > "$out/probe-status.txt"
    kubectl -n jammy logs job/probe > "$out/dry-run.log" || true
    exit 1
fi
kubectl -n jammy logs job/probe > "$out/dry-run.log"
snapshot > "$out/after-dry-run.json"
test "$(grep -c 'Evicted pod in dry run mode' "$out/dry-run.log")" -eq 1
uids() {
    jq -c '[.items[].metadata.uid] | sort' "$1"
}
test "$(uids "$out/before.json")" = "$(uids "$out/after-dry-run.json")"

# Give the disposable job permission to run just this one Eviction API test.
kubectl -n jammy create role processor-rehearsal-evict --verb=create --resource=pods/eviction
kubectl -n jammy create rolebinding processor-rehearsal-evict --role=processor-rehearsal-evict \
    --serviceaccount="jammy:$release"
test "$(kubectl -n jammy auth can-i create pods --subresource=eviction \
    --as="system:serviceaccount:jammy:$release")" = yes
kubectl -n jammy create job replace-one --from="cronjob/$release" --dry-run=client -o json |
    jq '.spec.template.spec.containers[0].args |= map(select(. != "--dry-run=true"))' |
    kubectl -n jammy create -f -
if ! kubectl -n jammy wait --for=condition=Complete job/replace-one --timeout=120s; then
    kubectl -n jammy describe job replace-one > "$out/replacement-status.txt"
    kubectl -n jammy logs job/replace-one > "$out/replacement.log" || true
    exit 1
fi
kubectl -n jammy logs job/replace-one > "$out/replacement.log"
test "$(grep -c '"Evicted pod"' "$out/replacement.log")" -eq 1

for attempt in $(seq 1 60); do
    snapshot > "$out/after.json"
    if jq -e '
        [.items[] | select(.metadata.deletionTimestamp == null)
         | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
         | .spec.nodeName] | group_by(.) | map(length) | sort | . == [1,1,2]
    ' "$out/after.json" >/dev/null; then
        break
    fi
    sleep 2
done
jq -e -s '
    (.[0].items | map(.metadata.uid)) as $before |
    (.[1].items | map(.metadata.uid)) as $after |
    ($before - $after | length) == 1 and ($after - $before | length) == 1 and
    ([.[1].items[] | select(.metadata.deletionTimestamp == null)
      | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
      | .spec.nodeName] | group_by(.) | map(length) | sort) == [1,1,2]
' "$out/before.json" "$out/after.json" >/dev/null
kubectl -n jammy get pods -o wide > "$out/pods-wide.txt"
echo "PASS: one dry-run candidate, one real replacement in the disposable cluster, three populated nodes"
