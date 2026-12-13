# Monitoring Flux 운영 런북

Site A와 Site B에서 `monitoring/monitoring` Helm 릴리스를 Flux로 관리하거나 수동 운영으로 복구하는 절차다. 컨트롤러는 Flux v2.10.2, helm-controller v1.7.3이고 수동 조작은 Helm v4.3.x client-side apply를 사용한다. 모든 명령에 대상 kubeconfig와 context를 명시한다.

## 사이트별 설치와 기존 릴리스 인수

1. Site B를 먼저 작업한다. B의 검증과 완전 복구가 끝난 뒤 A로 넘어간다. B kubeconfig는 `~/.kube/site-b/kubeconfig`, A는 `~/jammy-handover-secrets/site-A-kubeconfig.yaml`을 사용한다. API 포워딩은 접속 절차(README)를 따른다.
2. **L0**. `helm history`와 `helm get manifest`, `helm get values`, 네임스페이스, Pod 이름·UID·컨테이너별 restartCount, Helm manifest에 포함된 27개 객체의 labels·annotations·spec을 mode 600 파일로 보관한다. manifest의 명시적 `jammy` namespace도 포함한다. Flux CRD, `flux-system` namespace, `app.kubernetes.io/part-of=flux` 또는 이름에 `fluxcd`·`flux-system`이 있는 ClusterRole/Binding, `monitoring/monitoring-secret-values`가 발견되면 중단한다. 승인된 Task 3 merge SHA에서 site values와 해당 site ciphertext를 복호화해 렌더한 뒤, YAML 객체 단위로 비교하여 차이가 0인지 확인한다.
3. **L1**. 해당 SHA의 `clusters/site-{a,b}/flux-system`을 임시 디렉터리로 복사한다. 첫 적용에서 `kustomization.yaml`의 `gotk-sync.yaml` 참조를 빼고 `kubectl apply -k`로 컨트롤러와 CRD를 설치한다. GitRepository·Kustomization·HelmRelease CRD가 Established가 된 뒤 별도 복사한 `gotk-sync.yaml`을 적용한다. GitRepository `spec.ref`에는 승인된 SHA를 `commit`으로 지정한다. `flux-system`을 자기 관리하는 Kustomization은 생성하지 않는다.
4. `kubectl -n flux-system create secret generic sops-age --from-file=age.agekey=<site-key-file>`로 키를 등록한다. 네 컨트롤러가 app 노드에서 Available인지 확인한다. GitRepository가 3분 내 Ready이고 artifact가 지정한 SHA를 가리켜야 한다. 이후 `monitoring` Kustomization Ready, HelmRelease `spec.suspend: true`, Helm history 동일을 확인한다.
5. **L2**. 먼저 `flux suspend kustomization monitoring -n flux-system`을 실행하고 `spec.suspend: true`를 확인한다. 다음으로 `flux resume helmrelease monitoring -n monitoring`을 실행한다. Ready, revision +1, 기존 Pod UID와 restartCount 유지, Helm history의 `Upgrade complete`를 확인한다. `spec.upgrade.serverSideApply: disabled`가 upgrade client-side 동작을 지정한다. `spec.install.serverSideApply: false`도 명시되어 있다. 새 설치나 Pod 재시작, source·decryption 실패가 발생하면 L-abort로 이동한다.
6. **L3**. Site A에서는 승인된 읽기 전용 VictoriaMetrics API에서 `sum(count_over_time(up{site="jammy-a"}[2m]))`를 30초 간격으로 조회한다. L0부터 L4까지 값이 있는지 확인한다. 실험에 앞서 Site B는 05:15 KST, A는 06:00 KST 시작 마감과 사이트별 40분 예산을 확인한다.

## L4 완전 복구 및 L-abort

L1의 일부만 성공한 경우에도 같은 순서로 복구한다. 아래 함수에서 `cfg`, `ctx`, `api`, `L0_REV`는 L0에 기록한 값을 쓴다. API 직접 접속 구성에서도 `api`는 대상 서버로 지정한다.

```bash
k() { kubectl --kubeconfig "$cfg" --context "$ctx" --server "$api" --request-timeout=20s "$@"; }
f() { flux --kubeconfig "$cfg" --context "$ctx" --server "$api" --timeout=30s "$@"; }
h() { helm --kubeconfig "$cfg" --kube-context "$ctx" --kube-apiserver "$api" -n monitoring "$@"; }
```

1. `f suspend kustomization monitoring -n flux-system` → `f suspend helmrelease monitoring -n monitoring`. `k -n flux-system get kustomization monitoring -o jsonpath='{.spec.suspend}'` 및 `k -n monitoring get hr monitoring -o jsonpath='{.spec.suspend}'`로 둘 다 true인지 다시 확인한다. partial L1에서 생성하지 못한 객체는 생략한다.
2. `h status monitoring -o json | jq -r .info.status`를 3초 간격으로 조회한다. 두 suspend를 확인했으면 `deployed`까지 최대 5분 대기한다. suspend 실패 또는 타임아웃이면 즉시 다음 단계로 이동한다.
3. `k -n flux-system scale deploy --all --replicas=0` 실행 후 `k -n flux-system get pods -o name`이 빈 목록이 될 때까지 최대 90초 대기한다. Pod가 남았으면 원인을 해결하고 계속한다. 그 후 `f uninstall --silent`로 finalizer와 CRD를 정리한다. `k wait --for=delete ns/flux-system --timeout=90s`로 namespace 삭제 완료를 확인한다.
4. `k -n monitoring delete secret monitoring-secret-values --ignore-not-found`를 실행한다. L0 27개 객체의 현재 labels·annotations·spec을 비교한다. resourceVersion, generation, managedFields, status, UID, creationTimestamp, `deployment.kubernetes.io/revision`은 이 비교에서 제외한다. 객체 차이가 있으면 `h rollback monitoring "$L0_REV" --server-side=false --wait --timeout 180s`로 복원한다.
5. `h list --filter '^monitoring$'`의 릴리스 상태가 deployed인지 확인한다. `h get manifest monitoring`과 `h get values monitoring`을 L0와 비교하고, 27개 객체 및 Pod UID/restartCount도 다시 비교한다. `k -n monitoring wait --for=condition=Ready pods --all --timeout=120s`로 Ready를 확인한다. L0 inventory와 대조하여 Flux CRD, namespace, ClusterRole/Binding, 생성 Secret이 모두 사라졌는지 확인한다. 차이가 하나라도 남으면 복구 미완료로 기록하고 다음 사이트를 보류한다. Helm revision 증가분, history, audit 로그는 보존한다.

## 일상 중지·재개, break-glass, 재구축

- **일시 중지**. Kustomization을 먼저 suspend하고 HelmRelease를 suspend한다. 두 spec의 true와 in-flight 작업 완료를 확인한다. 현행 Git의 HelmRelease는 `suspend: true`이므로 실험 L2에서는 Kustomization을 중지한 채 HelmRelease만 resume한다.
- **Break-glass**. 중지 확인 후 Helm 현재 revision과 manifest를 저장한다. 수동 `helm upgrade` 또는 `helm rollback`에 `--server-side=false --wait`를 명시한다. 동일한 chart와 값을 Git에 반영하고 리뷰를 거쳐 source revision을 확인한 뒤 Kustomization을 resume한다. Kustomization 적용 후 HelmRelease spec을 다시 확인하고 필요시 HelmRelease를 resume한다. 상시 GitOps로 전환할 때는 승인된 Git 변경으로 `spec.suspend: false`를 관리한다.
- **flux-system 재구축**. Helm storage와 릴리스 상태를 먼저 점검한다. 승인된 source SHA, 기존 site age 키, exported 컨트롤러와 sync 리소스로 L1을 재실행하고 Helm history가 유지되는지 확인한다. 안전하게 제거할 때는 L4 순서를 사용한다. 실행 중인 HelmRelease를 둔 채 `flux-system` namespace 삭제부터 시작하면 finalizer와 in-flight 작업 상태를 안정적으로 확인하기 어렵다.
- **age 키 교체**. 새 site 공개 recipient를 `.sops.yaml`에 추가하고 admin 및 기존 site recipient도 유지한 상태로 `sops updatekeys`를 실행한다. 새 키로 복호화를 검증한다. 사이트 `sops-age` Secret의 `age.agekey`를 새 키로 교체해 reconcile하고 Kustomization Ready·Helm 상태를 확인한 뒤 이전 recipient를 제거하고 다시 `sops updatekeys`를 실행한다. 개인 키는 mode 600 파일로 보관한다.
- **GitHub 장애**. `flux get sources git`과 source-controller 이벤트에서 fetch 실패를 확인한다. 기존 워크로드와 Helm 상태를 확인하고 새 배포를 보류한다. GitHub 복구 뒤 승인된 SHA와 마지막 배포 상태를 비교한다.
- **DR**. Site B는 자체 GitRepository와 HelmRelease로 선언 상태를 적용한다. 트래픽과 데이터의 DR 전환은 Flux와 독립적으로 수행한다.
- **실패 구분**. SOPS 복호화 오류는 Secret 이름·키 이름·recipient부터 확인한다. 최초 인수에 실패했을 때는 Helm history에서 복구 가능한 CLI revision을 찾고 위 break-glass 순서로 수동 rollback한다. 후속 배포 실패는 `upgrade.remediation`의 결과와 마지막 deployed revision을 확인한다. chart template을 변경할 때는 `Chart.yaml` 버전을 올린다.

## 로컬 k3d에서 처음부터 재현

다음 절차에는 Docker, k3d v5.8.3, k3s v1.37.2+k3s1, Helm v4.3.2, Flux v2.10.2, kubectl, SOPS, age, Python 3과 PyYAML이 필요하다. 운영 키 대신 임시 age 키를 사용한다. 임시 fixture branch를 게시할 수 있는 권한이 필요하다.

```bash
umask 077
scratch=$(mktemp -d)
git clone https://github.com/cloud4-final/jammy-k8s "$scratch/repo"
git -C "$scratch/repo" switch --detach b142f6e60131bd900bc1842c236b6092e395d143
fixture="rehearsal/flux-1214-doc-$(date +%s)"
git -C "$scratch/repo" switch -c "$fixture"
k3d cluster create flux-rehearsal --image rancher/k3s:v1.37.2-k3s1 --agents 1 \
  --kubeconfig-update-default=false --kubeconfig-switch-context=false
cfg="$scratch/kubeconfig"
k3d kubeconfig get flux-rehearsal > "$cfg"
ctx=k3d-flux-rehearsal
k() { kubectl --kubeconfig "$cfg" --context "$ctx" "$@"; }
h() { helm --kubeconfig "$cfg" --kube-context "$ctx" -n monitoring "$@"; }
f() { flux --kubeconfig "$cfg" --context "$ctx" --timeout=180s "$@"; }
k label nodes --all jammy.io/role=app
k create namespace monitoring
k create namespace jammy
k -n monitoring create secret generic pg-mon-b --from-literal=DATA_SOURCE_NAME=postgresql://stub:stub@stub.invalid:5432/stub
age-keygen -o "$scratch/rehearsal.agekey"
cat > "$scratch/stub.yaml" <<'YAML'
nodes:
  main: k3d-flux-rehearsal-server-0
  a1: k3d-flux-rehearsal-server-0
  a2: k3d-flux-rehearsal-agent-0
alloyLogs:
  endpoint: http://stub.invalid
alloyOtlp:
  tempoEndpoint: stub.invalid:4317
dataVmExporter:
  targets:
    - {name: stub, address: 'stub.invalid:9100'}
garageExporter:
  targets:
    - {name: stub, address: 'stub.invalid:3903'}
natsExporter:
  targets:
    - {name: stub, port: 7777, url: 'http://stub.invalid'}
obs:
  metricsURL: http://stub.invalid
postgresExporter:
  primaryNode: stub
relays:
  a1: http://stub.invalid
  a2: http://stub.invalid
  main: http://stub.invalid
YAML
python3 - "$scratch" <<'PY'
from pathlib import Path
import sys,yaml
root=Path(sys.argv[1])
secret=dict(apiVersion="v1",kind="Secret",
            metadata=dict(name="monitoring-secret-values",namespace="monitoring"),
            stringData={"values.yaml":(root/"stub.yaml").read_text()})
(root/"secret.yaml").write_text(yaml.safe_dump(secret))
PY
sops --config /dev/null encrypt --age "$(age-keygen -y "$scratch/rehearsal.agekey")" \
  --encrypted-regex '^(data|stringData)$' "$scratch/secret.yaml" \
  > "$scratch/repo/clusters/site-b/monitoring/secret-values.sops.yaml"
git -C "$scratch/repo" add clusters/site-b/monitoring/secret-values.sops.yaml
git -C "$scratch/repo" commit -m 'test(flux): add disposable monitoring values'
git -C "$scratch/repo" push origin "HEAD:refs/heads/$fixture"
chart="$scratch/repo/deploy/monitoring"
h install monitoring "$chart" --server-side=false -f "$chart/values-site-b.yaml" -f "$scratch/stub.yaml" --wait --timeout 240s
h history monitoring -o json > "$scratch/L0.history"
h get manifest monitoring > "$scratch/L0.manifest"
h get values monitoring -o yaml > "$scratch/L0.values"
k -n monitoring get pods -o json > "$scratch/L0.pods.json"
cp -R "$scratch/repo/clusters/site-b/flux-system" "$scratch/controllers"
python3 - "$scratch" "$fixture" <<'PY'
from pathlib import Path
import sys,yaml
root=Path(sys.argv[1])
controllers=root/"controllers"
kfile=controllers/"kustomization.yaml"
cfg=yaml.safe_load(kfile.read_text())
cfg["resources"].remove("gotk-sync.yaml")
kfile.write_text(yaml.safe_dump(cfg))
source,ks=yaml.safe_load_all((controllers/"gotk-sync.yaml").read_text())
source["spec"]["ref"]={"commit":"b142f6e60131bd900bc1842c236b6092e395d143"}
fixture=yaml.safe_load(yaml.safe_dump(source))
fixture["metadata"]["name"]="rehearsal-fixture"
fixture["spec"]["ref"]={"branch":sys.argv[2]}
ks["spec"]["sourceRef"]["name"]="rehearsal-fixture"
(root/"sync.yaml").write_text(yaml.safe_dump_all([source,fixture,ks]))
PY
k apply -k "$scratch/controllers"
k wait --for=condition=Established --timeout=90s crd/gitrepositories.source.toolkit.fluxcd.io crd/kustomizations.kustomize.toolkit.fluxcd.io crd/helmreleases.helm.toolkit.fluxcd.io
k apply -f "$scratch/sync.yaml"
k -n flux-system create secret generic sops-age --from-file="age.agekey=$scratch/rehearsal.agekey"
k -n flux-system wait --for=condition=Available deployment --all --timeout=180s
k -n flux-system wait --for=condition=Ready gitrepository --all --timeout=180s
k -n flux-system wait --for=condition=Ready kustomization/monitoring --timeout=180s
test "$(k -n monitoring get hr monitoring -o jsonpath='{.spec.suspend}')" = true
h history monitoring -o json > "$scratch/L1.history"
cmp -s "$scratch/L0.history" "$scratch/L1.history"
f suspend kustomization monitoring -n flux-system
f resume helmrelease monitoring -n monitoring
h history monitoring
k -n monitoring get pods -o json > "$scratch/L2.pods.json"
for stage in L0 L2; do
  jq -S '[.items[]|{name:.metadata.name,uid:.metadata.uid,restarts:[.status.containerStatuses[]|{name,restartCount}]}]|sort_by(.name)' \
    "$scratch/$stage.pods.json" > "$scratch/$stage.podstate"
done
cmp -s "$scratch/L0.podstate" "$scratch/L2.podstate"
```

L4를 같은 클러스터에 적용해 검증한다. 검증 후 `k3d cluster delete flux-rehearsal`, `git -C "$scratch/repo" push origin --delete "$fixture"`, `rm "$scratch/rehearsal.agekey" "$scratch/kubeconfig" "$scratch/secret.yaml"`을 실행한다.

## 리허설 측정

| Gate | 결과 | 관찰 |
| --- | --- | --- |
| Adoption | PASS | revision 1 → 2, Upgrade complete. 원 chart 0.1.1에 Flux 패키징 build metadata `+1`이 붙었다. 기존 Pod 10개 UID·restartCount 및 Pod template 동일. |
| Partial L1 중단 | PASS | 컨트롤러·CRD 적용 직후 중단. revision 1 유지, 스냅샷 동일, Flux 리소스 정리 완료. |
| L2 진행 중 중단 | PASS | pre-upgrade hook으로 revision 4 pending-upgrade 확인 후 suspend. 완료 대기 후 revision 3으로 rollback해 revision 5 deployed. 객체와 Pod 스냅샷 동일. |
| 정상 L4 | PASS | revision 2 → 3. 수동 rollback 후 저장 manifest·values·27개 객체·Pod 스냅샷 일치, Flux inventory 비어 있음. |

추가 시나리오(정보용, 모두 PASS):

- 최초 인수 실패(잘못된 image): HelmRelease `UpgradeFailed`, 자동 rollback과 `MissingRollbackTarget` 없음. 수동 `helm rollback monitoring 1 --server-side=false --wait` 후 manifest가 L0와 동일.
- 인수 이후 잘못된 image: 실패 revision 뒤 `Rollback to <직전>`이 자동 수행됨.
- `sops-age` 삭제: Kustomization `BuildFailed`(`secrets "sops-age" not found`). Helm·Pod 불변, Secret 복구 후 정상.
- GitHub 접속 불가: source fetch 실패, 기존 릴리스·Pod 불변, 복구 후 Ready.
- 업그레이드 중 helm-controller 재시작: revision이 failed(`context canceled`) 후 새 컨트롤러가 재시도해 deployed. pending 고착 없음.
- `flux-system` namespace 직접 삭제(suspend 여부 무관): 릴리스·Pod는 유지되나 namespace가 Terminating에서 멈춘다. L4 순서의 `flux uninstall`만 사용한다.
- chart template만 변경하고 `Chart.yaml` version 유지: HelmChart artifact가 같아 변경이 배포되지 않는다. version bump 필수.

Flux는 렌더된 27개 객체의 최상위 labels에 `helm.toolkit.fluxcd.io/name`, `helm.toolkit.fluxcd.io/namespace`를 추가했다. YAML을 파싱해 비교한 결과 이 labels를 제외하면 manifest가 일치했다. managedFields에는 `helm-controller`의 metadata `Update`가 추가됐고 Pod template 소유권 변화는 관측되지 않았다. 기존 배포와 동일하게 되돌리려면 정상 인수 후 rollback이 필요했다.

참조 [HelmRelease](https://fluxcd.io/flux/components/helm/helmreleases/) · [Flux Uninstall](https://fluxcd.io/flux/installation/uninstall/) · [SOPS 구성](https://fluxcd.io/flux/guides/mozilla-sops/)
