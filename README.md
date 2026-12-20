# JAMMY Kubernetes & Operations

JAMMY 플랫폼의 Kubernetes 배포(Helm chart), 모니터링 스택, 운영 문서를 관리하는 저장소입니다.

> **`main` 병합이 곧 운영 배포입니다.** Site A와 Site B의 `jammy-platform`, `monitoring`은 Flux가 관리합니다. [거점 전환](docs/flux-site-failover.md) 중에는 `main`에 병합하지 않습니다. 방법은 [배포 명령](#배포-명령)과 [롤백](#롤백)에 있습니다.

애플리케이션 소스 코드와 컨테이너 이미지 빌드는 [jammy-application](https://github.com/cloud4-final/jammy-application)에 있습니다.

## 저장소 구조

| 경로 | 내용 |
| --- | --- |
| `clusters/site-a/`, `clusters/site-b/` | Flux 동기화 객체와 운영 값(SOPS 암호화) |
| `deploy/helm/jammy-platform/` | JAMMY 백엔드 서비스 Helm chart, unit test(`tests/`), test·CI용 profile values(`values-mvp.yaml`, `values-split.yaml`, 운영 release는 사용하지 않음) |
| `deploy/helm/site-values/` | 새 설치와 CI render용 values (`site-a.yaml`, `site-a-portal.yaml`, `site-b.yaml`). 운영 값이 아닙니다 |
| `deploy/helm/k3d-smoke.sh` | k3d 기반 `jammy-platform` 스모크 테스트 스크립트 (`jammy-application`의 로컬 Compose 의존성과 이미지 필요) |
| `deploy/monitoring/` | VictoriaMetrics, vmagent, Alloy, kube-state-metrics, exporter Helm chart 및 site values |
| `docs/backend/STATUS.md` | 운영 중인 구성 한 페이지: release, 이미지, node, NodePort, 외부 의존 |

## 이미지 태그와 앱 버전의 관계

- 모든 서비스 이미지는 `ghcr.io/cloud4-final/jammy-application/<service>:<tag>` 경로로 발행됩니다.
- `jammy-platform` 차트의 `appVersion`은 배포 대상 JAMMY 버전(`0.1.0`)을 가리킵니다.
- 실제 이미지 태그는 `jammy-application`의 `main` 빌드 커밋에서 생성되는 `<version>-<sha7>`(예: `0.1.0-9e59316`) 또는 릴리스 태그를 사용합니다.
- 배포할 때는 활성 서비스 이미지가 모두 발행된 공통 `<version>-<sha7>` 태그를 씁니다. 바꾸는 방법은 [값과 image 바꾸기](#값과-image-바꾸기)에 있습니다.

## 클러스터 접근 (kubeconfig)

아래 파일은 저장소에 없습니다. 인계 담당자에게 별도로 받습니다(인계 담당자 Mac의 `~/jammy-handover-secrets/`). 내부 주소와 자격 증명이 있으므로 **절대 커밋하지 않습니다**.

| 파일 | 내용 |
| --- | --- |
| `site-A-kubeconfig.yaml`, `site-B-kubeconfig.yaml` | 거점별 kubeconfig |
| `ssh-config-handover.txt` | host·VM SSH 설정 |
| `site-A-jammy-platform-values.yaml`, `site-B-jammy-platform-values.yaml` | `helm get values jammy-platform -n jammy` (2026-12-09, A revision 16, B revision 3) |
| `site-A-platform-resources-values.yaml` | Site A egress NetworkPolicy 두 개의 `spec`과 `s3-main-ca` 인증서. Site A `jammy-platform` 배포에 필수 (2026-12-08, live에서 생성) |
| `site-A-dispatcher-test-restore.yaml` | revision 17 이전의 Site A `dispatcher` 테스트 Deployment. **사용 중단**: 다시 적용하면 Helm이 관리하는 `dispatcher`를 덮어씁니다. 원복은 `helm rollback`을 사용합니다 |
| `site-A-monitoring-values.yaml`, `site-B-monitoring-values.yaml` | `helm get values monitoring -n monitoring` (2026-12-09, A revision 9, B revision 8) |

values 파일은 인계 시점의 사본입니다. 현재 운영 값은 `clusters/site-*`의 SOPS 파일에 있습니다.

1. `ssh-config-handover.txt` 내용을 `~/.ssh/config`에 넣고 `User`를 본인 계정으로 바꿉니다. VM(`cp-main`, `cp-b2`)은 host를 ProxyJump로 거칩니다.
2. kubeconfig의 API 주소는 `127.0.0.1:6443`입니다. 두 거점을 같이 쓰도록 로컬 port를 나눕니다.

```sh
mkdir -p ~/.kube
install -m 600 site-A-kubeconfig.yaml ~/.kube/jammy-site-a.yaml
install -m 600 site-B-kubeconfig.yaml ~/.kube/jammy-site-b.yaml
kubectl --kubeconfig ~/.kube/jammy-site-a.yaml config set-cluster default --server=https://127.0.0.1:16443
kubectl --kubeconfig ~/.kube/jammy-site-b.yaml config set-cluster default --server=https://127.0.0.1:26443
```

3. 별도 터미널에서 tunnel을 열어 둡니다.

```sh
ssh -N -L 127.0.0.1:16443:127.0.0.1:6443 cp-main   # Site A
ssh -N -L 127.0.0.1:26443:127.0.0.1:6443 cp-b2     # Site B
```

4. 확인합니다.

```sh
KUBECONFIG=~/.kube/jammy-site-a.yaml helm list -A
KUBECONFIG=~/.kube/jammy-site-a.yaml kubectl -n jammy get deploy
KUBECONFIG=~/.kube/jammy-site-b.yaml helm list -A
```

## 배포 명령

운영 release는 Flux가 Git `main`을 읽어 적용합니다. 배포는 PR 병합입니다. 수동 `helm upgrade`는 [긴급 절차](#긴급-수동-helm)에서만 씁니다.

| 바꿀 것 | 고치는 파일 | 반영 조건 |
| --- | --- | --- |
| `jammy-platform` 값, image | `clusters/site-{a,b}/jammy-platform/adopted.sops.yaml` | 병합 |
| `jammy-platform` chart | `clusters/site-{a,b}/jammy-platform/source.yaml`의 `ref.commit` | 병합. `deploy/helm/`만 고치면 운영에 반영되지 않습니다 |
| `monitoring` chart, `values*.yaml` | `deploy/monitoring/` | `Chart.yaml`의 `version`을 올려 병합. A와 B에 동시에 반영됩니다 |
| `monitoring` 비공개 값 | `clusters/site-{a,b}/monitoring/secret-values.sops.yaml` | 병합. HelmRelease 주기(10분) 안에 반영됩니다 |

`deploy/helm/site-values/*.yaml`은 새 설치와 CI render에 쓰는 파일입니다. 운영 값이 아닙니다.

**병합 전 확인:** 두 거점에 정지한 객체가 있는지 읽습니다. `SUSPEND`에 `true`가 하나라도 있으면 거점 전환이나 긴급 작업 중이므로 병합하지 않습니다.

```sh
for n in cp-main cp-b2; do echo "== $n"; ssh "$n" 'sudo k3s kubectl get kustomization,helmrelease -A -o custom-columns=KIND:.kind,NAME:.metadata.name,SUSPEND:.spec.suspend'; done
```

**거점 순서:** `jammy-platform`의 코드와 image는 Site A에서 통과한 뒤 Site B에 올립니다. A PR과 B PR을 나눕니다.

### 값과 image 바꾸기

Helm `v4.3.2`, `sops`, `age`와 SSH 접속이 필요합니다. 저장소 루트에서 bash 또는 zsh로 실행합니다. age 개인키는 거점의 `flux-system/sops-age`에서 읽어 `sops` 명령 하나에만 줍니다. 키를 파일로 저장하지 않습니다.

```sh
NODE=cp-main   # Site B는 cp-b2
F=clusters/site-a/jammy-platform/adopted.sops.yaml   # Site B는 site-b
agekey() { ssh "$NODE" "sudo k3s kubectl -n flux-system get secret sops-age -o jsonpath='{.data.age\.agekey}'" | base64 -d; }
git fetch origin && git switch -c <branch> origin/main
SOPS_AGE_KEY="$(agekey)" sops edit "$F"
```

image는 `global.image.tag`, `portalWeb.image`, `dispatcher`의 image digest를 같은 방법으로 바꿉니다. 활성 서비스 image가 모두 발행된 tag를 씁니다.

Site A에서 이 값을 지원하는 chart로 전환할 때 `adopted.sops.yaml`의 `migrate.image`에 현재 DB migration을 포함한 검증된 `ghcr.io/cloud4-final/jammy-application/migrate@sha256:<digest>`를 지정합니다. 새 schema가 필요한 배포에서는 새 migration digest를 명시적으로 갱신합니다.

병합 전에 운영 chart pin으로 옛 값과 새 값의 render를 비교합니다. 의도한 차이만 있어야 합니다. 출력에는 내부 주소가 있을 수 있으므로 PR, log에 붙이지 않습니다.

```sh
T=$(mktemp -d)
chart_at() { mkdir -p "$T/$1" && git archive "$1" deploy/helm/jammy-platform | tar -x -C "$T/$1" && echo "$T/$1/deploy/helm/jammy-platform"; }
render() { helm template jammy-platform "$1" -n jammy --is-upgrade -f "$1/values.yaml" \
  -f <(SOPS_AGE_KEY="$(agekey)" sops decrypt --input-type yaml --output-type yaml --extract '["stringData"]["values.yaml"]' "$2"); }
PIN=$(awk '$1=="commit:"{print $2}' "${F%/*}/source.yaml")
CHART=$(chart_at "$PIN")
diff <(render "$CHART" <(git show "origin/main:$F")) <(render "$CHART" "$F")
```

### chart 바꾸기

1. chart를 고치는 PR을 병합합니다. 이 병합만으로는 운영이 바뀌지 않습니다.
2. 위에서 정의한 함수로 현재 pin과 새 commit의 render를 비교합니다.

```sh
NEW=<main의 40자 commit SHA>
diff <(render "$CHART" "$F") <(render "$(chart_at "$NEW")" "$F")
```

3. `source.yaml`의 `ref.commit`을 `NEW`로 바꾸는 PR을 병합합니다. Site B pin은 Site A에서 통과한 commit으로 올립니다.

비교가 끝나면 `rm -rf "$T"`로 chart 임시 디렉터리를 지웁니다.

### monitoring 비공개 값 비교

위 `render` 함수는 `jammy-platform` 전용입니다. `monitoring`은 `NODE`, `agekey`를 위와 같이 정한 뒤 다음으로 비교합니다. Site B는 세 곳의 `site-a`를 `site-b`로 바꿉니다. 편집은 `sops edit "$MF"`입니다.

```sh
MF=clusters/site-a/monitoring/secret-values.sops.yaml
mon() { helm template monitoring deploy/monitoring -n monitoring --is-upgrade -f deploy/monitoring/values.yaml -f deploy/monitoring/values-site-a.yaml \
  -f <(SOPS_AGE_KEY="$(agekey)" sops decrypt --input-type yaml --output-type yaml --extract '["stringData"]["values.yaml"]' "$1"); }
diff <(mon <(git show "origin/main:$MF")) <(mon "$MF")
```

### 반영 확인

```sh
ssh cp-main 'sudo k3s kubectl -n flux-system get kustomization jammy-platform; sudo k3s kubectl -n jammy get helmrelease jammy-platform; sudo k3s kubectl -n jammy get deploy'
```

`Kustomization`의 revision이 병합 commit이고 `HelmRelease`가 `True`, 메시지의 release 번호가 올라가면 반영된 것입니다. chart를 바꿨다면 메시지의 chart version 뒤에 새 pin의 앞 12자가 붙습니다. `Kustomization`은 `HelmRelease`가 실패해도 `Ready`이므로 둘 다 봅니다. 실패가 이어지면 Slack에 경보가 옵니다([경보를 받았을 때](docs/flux-monitoring.md#배포-실패-경보를-받았을-때)). 병합한 사람도 직접 확인합니다.

2026-12-19 실측으로 병합부터 반영까지 `jammy-platform`은 13~39초(chart pin 22~34초), `monitoring` chart는 5초~2분 18초였습니다. 15분이 지나도 반영되지 않으면 `kubectl describe`로 원인을 확인합니다.

### 긴급 수동 Helm

`Kustomization`과 `HelmRelease`를 **둘 다 정지한 뒤에만** 씁니다. [정지 절차](docs/flux-site-failover.md#정지)를 따릅니다. 정지하지 않은 `helm upgrade`는 최대 10분 안에 Git 값으로 되돌아갑니다. `monitoring`은 [일상 중지·재개](docs/flux-monitoring.md#일상-중지재개-break-glass-재구축)를 따릅니다.

노드에는 `helm`이 없으므로 Mac에서 [kubeconfig와 tunnel](#클러스터-접근-kubeconfig)을 준비합니다. 실행 중에 Mac이 잠들면 `helm`이 끊겨 release가 `pending-upgrade`로 남습니다. 전원을 연결하고 `caffeinate`로 실행하되, `caffeinate`는 덮개를 닫을 때의 잠자기를 막지 못하므로 덮개를 닫지 않습니다. `pending-upgrade`가 되면 `helm history`에서 직전 정상 revision을 찾아 아래 rollback을 실행합니다.

`--no-hooks`를 붙이므로 migration은 실행되지 않습니다. 새 migration이 필요한 image는 이 절차로 올리지 않습니다. 두 블록은 저장소 루트에서 그대로 붙여 넣습니다. Site B는 첫 줄을 `SITE=b; NODE=cp-b2`로 바꿉니다.

이전 release로 되돌릴 때:

```sh
(
  SITE=a; NODE=cp-main
  set -e
  export KUBECONFIG=~/.kube/jammy-site-$SITE.yaml
  ssh "$NODE" 'sudo k3s kubectl get kustomization,helmrelease -A -o custom-columns=KIND:.kind,NAME:.metadata.name,SUSPEND:.spec.suspend'
  helm history jammy-platform -n jammy
  printf '되돌릴 revision: '
  read -r REV
  helm rollback jammy-platform "${REV:?}" -n jammy --no-hooks --history-max 0 --server-side=false --dry-run=server
  printf 'jammy-platform 두 객체가 true이고 적용하려면 yes: '
  read -r ok
  test "$ok" = yes
  caffeinate -dims helm rollback jammy-platform "$REV" -n jammy --no-hooks --history-max 0 --server-side=false --wait=watcher --timeout 10m
)
```

값을 바꿔야 할 때는 현재 release의 값에서 시작합니다. 평문 값은 임시 디렉터리에만 두며 블록이 끝나면(실패, `Ctrl-C` 포함) 지워집니다.

```sh
(
  SITE=a; NODE=cp-main
  set -e
  export KUBECONFIG=~/.kube/jammy-site-$SITE.yaml
  F=clusters/site-$SITE/jammy-platform/adopted.sops.yaml
  PIN=$(awk '$1=="commit:"{print $2}' "${F%/*}/source.yaml")
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  trap 'exit 130' INT TERM HUP
  git archive "${PIN:?}" deploy/helm/jammy-platform | tar -x -C "$d"
  CHART=$d/deploy/helm/jammy-platform
  test -f "${CHART:?}/Chart.yaml"
  ssh "$NODE" 'sudo k3s kubectl get kustomization,helmrelease -A -o custom-columns=KIND:.kind,NAME:.metadata.name,SUSPEND:.spec.suspend'
  (umask 077; helm get values jammy-platform -n jammy -o yaml > "$d/values.yaml")
  ${EDITOR:-vi} "$d/values.yaml"
  helm upgrade jammy-platform "$CHART" -n jammy --reset-values -f "$d/values.yaml" --no-hooks --history-max 0 --server-side=false --dry-run=server --hide-secret >/dev/null
  printf 'jammy-platform 두 객체가 true이고 적용하려면 yes: '
  read -r ok
  test "$ok" = yes
  caffeinate -dims helm upgrade jammy-platform "$CHART" -n jammy --reset-values -f "$d/values.yaml" --no-hooks --history-max 0 --server-side=false --wait=watcher --timeout 10m
)
```

같은 변경을 Git에 병합한 뒤 [재개](docs/flux-site-failover.md#재개-전-확인)합니다.

## 롤백

배포를 되돌리는 PR을 병합합니다. 앱 image 복구는 이전에 검증된 호환 image 값만 되돌립니다. 전체 revert가 필요한 경우 merge commit은 `git revert -m 1 <merge commit>`을 사용합니다. squash나 rebase로 병합한 commit은 `-m 1`을 뺍니다.

- upgrade가 실패하면 Flux가 직전 release로 자동 rollback합니다. `HelmRelease`는 `Ready=False`로 남고 Git에는 실패한 값이 있으므로 revert PR이 필요합니다. revert만 병합하면 `Ready`로 돌아옵니다.
- values schema 위반은 적용 전에 막히며 release가 바뀌지 않습니다. 이것도 revert합니다.
- DB schema는 되돌아가지 않으며 Site A의 migration hook은 upgrade마다 실행됩니다. 앱 image 복구 PR에서 현재 `migrate.image` digest와 이를 지원하는 chart pin을 유지합니다. 병합 전에 복구 대상 앱의 현재 schema 호환성을 확인하고, 전후 렌더의 migrate Job image가 같은 digest인지 비교합니다. DB가 dirty이거나 pin에 현재 DB version의 migration이 빠졌으면 hook은 실패합니다.
- `kubectl rollout undo`는 **사용하지 않습니다**. 남아 있는 옛 ReplicaSet은 삭제한 `jammy-exp`·`plantsim`을 참조합니다.
- Git을 쓸 수 없을 때만 [긴급 수동 Helm](#긴급-수동-helm)을 씁니다.

## 모니터링 확인

관측 stack은 `jammy-obs` host에 있습니다([jammy-observability](https://github.com/cloud4-final/jammy-observability)). Tailscale 접속과 `jammy-obs` 계정이 필요합니다.

```sh
# 내려간 대상: result가 []여야 정상
ssh <계정>@jammy-obs "curl -s -G http://127.0.0.1:8428/api/v1/query --data-urlencode 'query=up==0'"
# 수집 대상 수: up==0은 대상이 사라진 경우를 못 잡으므로 같이 봅니다
ssh <계정>@jammy-obs "curl -s -G http://127.0.0.1:8428/api/v1/query --data-urlencode 'query=count by(site,job)(up)'" | jq -r '.data.result[] | "\(.metric.site) \(.metric.job) \(.value[1])"'
# 발생 중인 경보: Watchdog 하나만 있어야 정상 (기존 JetStreamConsumerStalled는 STATUS.md 알려진 제약 참고)
ssh <계정>@jammy-obs "curl -s http://127.0.0.1:8880/api/v1/alerts" | jq -r '.data.alerts[] | "\(.state) \(.name)"'
# Grafana: tunnel을 연 뒤 http://localhost:3000
ssh -L 3000:127.0.0.1:3000 <계정>@jammy-obs
```

2026-12-09 기준 수집 대상 수:

| site | jammy | kubelet | cadvisor | nats | postgres | vm | node_datavm | garage |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `jammy-a` | 16 | 6 | 6 | 3 | 3 | 3 | 7 | 1 |
| `jammy-b` | 2 | 3 | 3 | 1 | 1 | 3 | 2 | - |

## 검증

```sh
helm unittest deploy/helm/jammy-platform
helm unittest deploy/monitoring
helm lint --strict deploy/helm/jammy-platform -f deploy/helm/jammy-platform/values-mvp.yaml -f deploy/helm/jammy-platform/tests/site-values.yaml
helm lint --strict deploy/helm/jammy-platform -f deploy/helm/jammy-platform/values-split.yaml -f deploy/helm/jammy-platform/tests/site-values.yaml
helm lint --strict deploy/monitoring -f deploy/monitoring/values-site-a.yaml
find deploy -name '*.sh' -print0 | xargs -0 shellcheck
```
