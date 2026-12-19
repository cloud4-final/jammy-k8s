# Monitoring Flux 운영 런북

Site A와 Site B에서 `monitoring/monitoring` Helm 릴리스를 Flux로 관리하거나 수동 운영으로 복구하는 절차다. 이 문서는 `monitoring`만 다룬다. `jammy-platform`의 배포와 롤백은 [README](../README.md#배포-명령)를, 거점 전환은 [Flux 거점 전환 문서](flux-site-failover.md)를 본다. 두 거점의 인수는 끝났고 현행 `main`의 HelmRelease는 `suspend: false`다. 컨트롤러는 Flux v2.10.2, helm-controller v1.7.3이고 수동 조작은 Helm v4.3.2 client-side apply를 사용한다. 모든 명령에 대상 kubeconfig와 context를 명시한다.

## 사이트별 설치와 기존 릴리스 인수

이 절과 L4는 Flux가 없는 release를 처음 인수할 때의 절차다. 승인 SHA의 HelmRelease는 `suspend: true`다. 현재 `flux-system`은 `jammy-platform`도 관리하므로 운영 cluster에 이 스크립트를 다시 실행하지 않는다. L4의 컨트롤러 축소와 `flux uninstall`은 `jammy-platform` 자동 배포까지 멈춘다. [실행 스크립트](flux-monitoring/live/README.md)를 사용한다. Site B 복구 검증 후 Site A로 넘어간다. B kubeconfig는 `~/.kube/site-b/kubeconfig`, A는 `~/jammy-handover-secrets/site-A-kubeconfig.yaml`이다.

- **L0**. 승인 SHA `0cbf28580ee3f73f919f8500764fcb306283ddbe`에서 chart 기본값, site overlay, 복호화된 site 값 순서로 렌더한다. 기존 manifest와 YAML 객체 단위로 일치해야 한다. 기존 Helm 상태가 deployed이고, Flux inventory가 비어 있고, live 객체 27개와 Running·Ready Pod의 UID 및 컨테이너별 restartCount 기록이 있어야 L1을 시작한다.
- **L1**. 컨트롤러·CRD와 동기화 객체를 순서대로 적용한다. 네 컨트롤러 Available, GitRepository Ready 및 commit 일치, Kustomization Ready, HelmRelease suspended, Helm history 동일을 확인한다.
- **L2**. Kustomization 정지를 확인하고 HelmRelease만 재개한다. 설치·업그레이드는 client-side이며 revision이 1 증가하고 `Upgrade complete`가 기록되어야 한다. 상위 Flux 소유권 라벨을 제외한 manifest와 Pod 상태가 L0와 같아야 한다.
- **L3**. Site A에서 승인된 읽기 전용 `VM_QUERY_BASE`로 vmagent-a1과 vmagent-a2의 target 시계열을 30초 간격으로 조회한다. 두 시계열에 양수 샘플이 있어야 하며, 샘플 사이와 구간 양 끝의 공백은 최대 60초다. L4 이후 같은 검사를 다시 실행한다.

## L4 완전 복구 및 L-abort

1. 실패 시 L0와 같은 인자로 `l4-revert.sh`를 즉시 실행한다. partial L1에서 Kustomization이나 HelmRelease 조회가 실패하면 해당 suspend를 생략한다. 두 리소스의 suspend가 확인된 경우에만 Helm `pending-*` 상태가 끝날 때까지 최대 5분 기다린다.
2. `flux-system`에 Deployment가 있으면 0으로 축소한다. 90초 뒤에도 Pod가 남으면 명시적 대상의 `kubectl -n flux-system get pod -o wide`, `kubectl -n flux-system describe pod <pod>`, `kubectl get nodes`로 스케줄링·종료 상태를 확인한다. kubelet이 연결된 경우 정상 삭제와 종료 완료를 확인한 뒤 같은 L4를 재실행한다. 노드가 단절돼 컨트롤러 종료를 확인할 수 없으면 다음 사이트를 보류한다.
3. Flux Pod 종료를 확인한 뒤 `flux uninstall --silent`로 CRD와 finalizer를 정리하고 `monitoring-secret-values`를 삭제한다. Helm이 deployed가 아니거나 객체, 저장 manifest 또는 values 조회·비교에 실패하면 `helm-v4.3.2 rollback`을 `--server-side=false --wait=watcher --timeout 180s`로 실행한다.
4. deployed 상태와 L0의 manifest, values, 27개 객체 본문, Ready Pod, 빈 실험 inventory가 모두 일치해야 복구 완료다. 객체 비교에서 status, 서버 관리 metadata 및 서버가 관리하는 annotation을 제외한다. 불일치는 객체·필드 이름과 함께 기록하고 다음 사이트를 보류한다.

## 일상 중지·재개, break-glass, 재구축

- **일시 중지**. Kustomization을 먼저 suspend하고 HelmRelease를 suspend한다. 두 spec의 true와 in-flight 작업 완료를 확인한다. Kustomization을 resume하면 Git의 `suspend: false`가 다시 적용된다.
- **Break-glass**. 중지 확인 후 Helm 현재 revision과 manifest를 저장한다. 수동 `helm-v4.3.2 upgrade` 또는 `helm-v4.3.2 rollback`에 `--server-side=false --wait=watcher`를 명시한다. 동일한 chart와 값을 Git에 반영하고 리뷰를 거쳐 source revision을 확인한 뒤 Kustomization을 resume한다. Kustomization 적용 후 HelmRelease의 `spec.suspend`가 `false`인지 확인한다.
- **flux-system 재구축**. `monitoring`과 `jammy-platform`의 Helm storage와 릴리스 상태를 먼저 점검한다. 승인된 source SHA, 기존 site age 키, exported 컨트롤러와 sync 리소스로 L1을 재실행하고 Helm history가 유지되는지 확인한다. 제거해야 하면 두 release의 Kustomization과 HelmRelease를 먼저 suspend한다. 실행 중인 HelmRelease를 둔 채 `flux-system` namespace 삭제부터 시작하면 finalizer와 in-flight 작업 상태를 안정적으로 확인하기 어렵다.
- **age 키 교체**. 새 site 공개 recipient를 `.sops.yaml`에 추가하고 admin 및 기존 site recipient도 유지한 상태로 그 사이트의 모든 `*.sops.yaml`에 `sops updatekeys`를 실행한다. 새 키로 복호화를 검증한다. 사이트 `sops-age` Secret의 `age.agekey`를 새 키로 교체해 reconcile하고 두 Kustomization Ready·Helm 상태를 확인한 뒤 이전 recipient를 제거하고 다시 `sops updatekeys`를 실행한다. 개인 키는 mode 600 파일로 보관한다.
- **GitHub 장애**. `kubectl -n flux-system get gitrepository`와 source-controller 이벤트에서 fetch 실패를 확인한다. 기존 워크로드와 Helm 상태를 확인하고 새 배포를 보류한다. GitHub 복구 뒤 승인된 SHA와 마지막 배포 상태를 비교한다.
- **DR**. Site B는 자체 GitRepository와 HelmRelease로 선언 상태를 적용한다. 거점 전환·복귀 때의 `jammy-platform` 정지·재개는 [Flux 거점 전환 문서](flux-site-failover.md)를 따른다.
- **실패 구분**. SOPS 복호화 오류는 Secret 이름·키 이름·recipient부터 확인한다. 최초 인수에 실패했을 때는 Helm history에서 복구 가능한 CLI revision을 찾고 위 break-glass 순서로 수동 rollback한다. 후속 배포 실패는 `upgrade.remediation`의 결과와 마지막 deployed revision을 확인한다. chart template이나 chart 안의 `values*.yaml`을 변경할 때는 `Chart.yaml` 버전을 올린다.

## 배포 실패 경보를 받았을 때

경보는 거점 `vmagent`와 `kube-state-metrics`가 보낸 지표를 `jammy-obs`의 `vmalert`가 판정해 Slack에 보낸다. 규칙은 `jammy-observability`의 `alerts/flux.yml`에 있다. 경보의 `site`가 `jammy-a`면 A, `jammy-b`면 B의 server node에서 확인한다.

| 경보 | 뜻 | 먼저 볼 것 |
|---|---|---|
| `FluxResourceNotReady` | `HelmRelease`나 `Kustomization`이 5분 넘게 Ready가 아님 | 경보 본문의 `describe` 명령을 실행해 Conditions 메시지 확인. `HelmChart`는 k3s 자체 CRD와 이름이 겹치므로 `helmchart.source.toolkit.fluxcd.io`로 조회 |
| `FluxSourceNotReady` | `GitRepository`나 `HelmChart`가 10분 넘게 Ready가 아님 | 같은 명령. fetch 실패면 GitHub 상태와 `ref` |
| `FluxStatusMetricsMissing` | 상태 지표가 없어 위 두 경보가 울릴 수 없음 | `monitoring/kube-state-metrics` Pod와 log |
| `FluxControllerAbsent` | 정상인 Flux controller 수집 대상이 없음 | `sudo k3s kubectl -n flux-system get pod` |

- 원인이 최근 병합이면 `jammy-k8s`에 revert PR을 올린다. 실패 뒤 원복 commit이 적용되면 사람 손 없이 `Ready`로 돌아온다.
- `HelmRelease`가 `Stalled`나 rollback 상태여도 이전 release가 계속 돈다. Flux를 정지하지 않은 채 수동 `helm upgrade`·`rollback`을 하지 않는다.
- suspend 중인 객체는 경보에서 빠진다. 정지를 풀었는지는 사람이 확인한다.

## 로컬 k3d에서 처음부터 재현

Docker, k3d v5.8.3, k3s v1.37.2+k3s1, Helm v4.3.2, Flux v2.10.2, kubectl, jq, SOPS, age, Python 3과 PyYAML이 필요하다. PR checkout 루트에서 실행한다. 별도 클러스터에 Site B public overlay와 스텁 값을 설치한다. 임시 fixture 브랜치를 게시할 수 있는 권한이 필요하다.

`jammy` namespace는 chart의 `appNamespace: jammy` 대상 RBAC·NetworkPolicy에 필요하다. Site B의 PostgreSQL exporter는 `values-site-b.yaml`에 지정된 `monitoring/pg-mon-b` Secret의 DSN을 사용한다. 아래 DSN은 스텁이다. 노드 매핑은 실제 k3d node 이름을 조회해 `main`과 `a1`을 control-plane에, `a2`를 agent에 배치한다.

```bash
set -euo pipefail
umask 077
live="$PWD/docs/flux-monitoring/live"
sha=0cbf28580ee3f73f919f8500764fcb306283ddbe
cluster="flux-runbook-$(date +%s)"
branch="rehearsal/$cluster"
scratch=$(mktemp -d)
created=0
published=0
cleanup() {
  local rc=$?
  if (( created )); then k3d cluster delete "$cluster" || rc=1; fi
  if (( published )); then git -C "$scratch/repo" push origin --delete "$branch" || rc=1; fi
  rm -rf "$scratch"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

helm_bin=$(command -v helm-v4.3.2 || command -v helm)
version=$("$helm_bin" version --short)
printf '%s\n' "$version"
[[ "$version" == v4.3.2 || "$version" == v4.3.2+* ]]
git clone https://github.com/cloud4-final/jammy-k8s "$scratch/repo"
git -C "$scratch/repo" switch -c "$branch" "$sha"
api_port=$(python3 - <<'PYTHON'
import socket
with socket.socket() as listener:
    listener.bind(("127.0.0.1",0))
    print(listener.getsockname()[1])
PYTHON
)
k3d cluster create "$cluster" --image rancher/k3s:v1.37.2-k3s1 --agents 1 \
  --api-port "127.0.0.1:$api_port" --kubeconfig-update-default=false --kubeconfig-switch-context=false
created=1
cfg="$scratch/kubeconfig"
k3d kubeconfig get "$cluster" > "$cfg"
ctx=$(kubectl --kubeconfig "$cfg" config current-context)
api=$(kubectl --kubeconfig "$cfg" --context "$ctx" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
k() { kubectl --kubeconfig "$cfg" --context "$ctx" --server "$api" "$@"; }
h() { "$helm_bin" --kubeconfig "$cfg" --kube-context "$ctx" --kube-apiserver "$api" -n monitoring "$@"; }
k get namespace default
k label nodes --all jammy.io/role=app
k create namespace monitoring
k create namespace jammy
k -n monitoring create secret generic pg-mon-b --from-literal=DATA_SOURCE_NAME=postgresql://stub:stub@stub.invalid:5432/stub
server=$(k get node -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}')
agent=$(k get node -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[0].metadata.name}')
[[ -n "$server" && -n "$agent" ]]
export AGE_KEY_FILE="$scratch/fixture.agekey"
age-keygen -o "$AGE_KEY_FILE"
cat > "$scratch/stub.yaml" <<YAML
nodes:
  main: $server
  a1: $server
  a2: $agent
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
python3 - "$scratch" <<'PYTHON'
from pathlib import Path
import sys,yaml
root=Path(sys.argv[1])
secret=dict(apiVersion="v1",kind="Secret",
            metadata=dict(name="monitoring-secret-values",namespace="monitoring"),
            stringData={"values.yaml":(root/"stub.yaml").read_text()})
(root/"secret.yaml").write_text(yaml.safe_dump(secret))
PYTHON
sops --config /dev/null encrypt --age "$(age-keygen -y "$AGE_KEY_FILE")" \
  --encrypted-regex '^(data|stringData)$' "$scratch/secret.yaml" \
  > "$scratch/repo/clusters/site-b/monitoring/secret-values.sops.yaml"
git -C "$scratch/repo" add clusters/site-b/monitoring/secret-values.sops.yaml
git -C "$scratch/repo" commit -m 'test(flux): add disposable monitoring values'
FIXTURE_SHA=$(git -C "$scratch/repo" rev-parse HEAD)
export FIXTURE_SHA
git -C "$scratch/repo" push origin "HEAD:refs/heads/$branch"
published=1
git -C "$scratch/repo" switch --detach "$sha"
export SOURCE_REPO="$scratch/repo"
chart="$SOURCE_REPO/deploy/monitoring"
h install monitoring "$chart" --server-side=false --wait=watcher --timeout 240s \
  -f "$chart/values.yaml" -f "$chart/values-site-b.yaml" -f "$scratch/stub.yaml"
rm -f "$scratch/secret.yaml" "$scratch/stub.yaml"

args=(site-b "$cfg" "$api" "$sha" "$scratch/evidence")
"$live/l0.sh" "${args[@]}"
"$live/l1.sh" "${args[@]}"
"$live/l2.sh" "${args[@]}"
"$live/l4-revert.sh" "${args[@]}"
```

기준 `GitRepository/flux-system`은 승인 SHA를 유지하고, `GitRepository/rehearsal-fixture`만 임시 브랜치 커밋을 가리킨다. 재현 후 EXIT trap이 클러스터, 임시 브랜치 및 키를 제거한다.

## 리허설 측정

| Gate | 결과 | 관찰 |
| --- | --- | --- |
| Adoption | PASS | revision 1 → 2, Upgrade complete. 원 chart 0.1.1에 Flux 패키징 build metadata `+1`이 붙었다. 기존 Pod 10개 UID·restartCount 및 Pod template 동일. |
| Partial L1 중단 | PASS | 컨트롤러·CRD 적용 직후 중단. revision 1 유지, 스냅샷 동일, Flux 리소스 정리 완료. |
| L2 진행 중 중단 | PASS | pre-upgrade hook으로 revision 4 pending-upgrade 확인 후 suspend. 완료 대기 후 revision 3으로 rollback해 revision 5 deployed. 객체와 Pod 스냅샷 동일. |
| 정상 L4 | PASS | revision 2 → 3. 수동 rollback 후 저장 manifest·values·27개 객체·Pod 스냅샷 일치, Flux inventory 비어 있음. |

추가 시나리오(정보용, 모두 PASS):

- 최초 인수 실패(잘못된 image): HelmRelease `UpgradeFailed`, 자동 rollback과 `MissingRollbackTarget` 없음. 수동 `helm rollback monitoring 1 --server-side=false --wait=watcher` 후 manifest가 L0와 동일.
- 인수 이후 잘못된 image: 실패 revision 뒤 `Rollback to <직전>`이 자동 수행됨.
- `sops-age` 삭제: Kustomization `BuildFailed`(`secrets "sops-age" not found`). Helm·Pod 불변, Secret 복구 후 정상.
- GitHub 접속 불가: source fetch 실패, 기존 릴리스·Pod 불변, 복구 후 Ready.
- 업그레이드 중 helm-controller 재시작: revision이 failed(`context canceled`) 후 새 컨트롤러가 재시도해 deployed. pending 고착 없음.
- `flux-system` namespace 직접 삭제(suspend 여부 무관): 릴리스·Pod는 유지되나 namespace가 Terminating에서 멈춘다. L4 순서의 `flux uninstall`만 사용한다.
- chart template만 변경하고 `Chart.yaml` version 유지: HelmChart artifact가 같아 변경이 배포되지 않는다. version bump 필수.

Flux는 렌더된 27개 객체의 최상위 labels에 `helm.toolkit.fluxcd.io/name`, `helm.toolkit.fluxcd.io/namespace`를 추가했다. YAML을 파싱해 비교한 결과 이 labels를 제외하면 manifest가 일치했다. managedFields에는 `helm-controller`의 metadata `Update`가 추가됐고 Pod template 소유권 변화는 관측되지 않았다. 기존 배포와 동일하게 되돌리려면 정상 인수 후 rollback이 필요했다.

참조 [HelmRelease](https://fluxcd.io/flux/components/helm/helmreleases/) · [Flux Uninstall](https://fluxcd.io/flux/installation/uninstall/) · [SOPS 구성](https://fluxcd.io/flux/guides/mozilla-sops/)

## 모니터링 PR 병합 판정

`monitoring-automerge`는 `deploy/monitoring/**` PR 또는 수동 실행에서 lane 상태, PR 상태와 병합 가능 여부, 변경 경로, head SHA의 체크 결과를 검사한다. base와 head를 각 SHA로 가져와 두 사이트의 Helm 렌더에서 RBAC와 NetworkPolicy를 비교한다. lane이 `auto`이며 모든 gate를 통과하면 실행 요약에 `would-merge`를 표시한다.

열린 PR의 head SHA에서 `Lint, unittest, and validate Helm charts`, `ShellCheck scripts`, `ladder-checks / run`을 20초 간격으로 최대 10분 확인한다. 기한까지 체크나 병합 가능 여부의 결과가 없으면 해당 gate는 `pending`이고 판정은 `manual`이다. catalog 조회 실패 시 lane은 `unknown`이고 판정은 `manual`이다. CI 완료 후 PR 번호를 입력해 수동으로 다시 판정할 수 있다.

fork PR에도 같은 읽기 전용 판정을 적용한다. `monitoring-automerge.yml`만 수정하는 PR은 경로 필터에 해당하지 않는다. 이 파일과 차트를 함께 바꾼 PR은 경로 gate에서 `manual`로 판정된다. plan-2 Task 9의 workflow 세부 사항은 Part D Revision 5를 따른다.

이 workflow는 읽기 전용이며 실제 병합은 별도의 사람 승인 PR에서 도입한다. 그때는 `contents: write`와 `pull-requests: write`가 필요하며, PR의 Helm 렌더는 쓰기 권한이 있는 job과 분리한다.
