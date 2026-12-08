# JAMMY Kubernetes & Operations

JAMMY 플랫폼의 Kubernetes 배포(Helm chart), 모니터링 스택, 운영 문서를 관리하는 저장소입니다.

애플리케이션 소스 코드와 컨테이너 이미지 빌드는 [jammy-application](https://github.com/cloud4-final/jammy-application)에 있습니다.

## 저장소 구조

| 경로 | 내용 |
| --- | --- |
| `deploy/helm/jammy-platform/` | JAMMY 백엔드 서비스 Helm chart, unit test(`tests/`), test·CI용 profile values(`values-mvp.yaml`, `values-split.yaml`, 운영 release는 사용하지 않음) |
| `deploy/helm/site-values/` | Site A / Site B 배포용 values 오버라이드 (`site-a.yaml`, `site-a-portal.yaml`, `site-b.yaml`) |
| `deploy/helm/k3d-smoke.sh` | k3d 기반 `jammy-platform` 스모크 테스트 스크립트 (`jammy-application`의 로컬 Compose 의존성과 이미지 필요) |
| `deploy/monitoring/` | VictoriaMetrics, vmagent, Alloy, kube-state-metrics, exporter Helm chart 및 site values |
| `docs/backend/STATUS.md` | 운영 중인 구성 한 페이지: release, 이미지, node, NodePort, 외부 의존 |

## 이미지 태그와 앱 버전의 관계

- 모든 서비스 이미지는 `ghcr.io/cloud4-final/jammy-application/<service>:<tag>` 경로로 발행됩니다.
- `jammy-platform` 차트의 `appVersion`은 배포 대상 JAMMY 버전(`0.1.0`)을 가리킵니다.
- 실제 이미지 태그는 `jammy-application`의 `main` 빌드 커밋에서 생성되는 `<version>-<sha7>`(예: `0.1.0-9e59316`) 또는 릴리스 태그를 사용합니다.
- 배포 시 반드시 `global.image.tag`에 활성 서비스 이미지가 모두 발행된 공통 `<version>-<sha7>` 태그를 명시합니다. 현재 운영 tag는 [STATUS.md](docs/backend/STATUS.md)에 있습니다.

## 클러스터 접근 (kubeconfig)

아래 파일은 저장소에 없습니다. 인계 담당자에게 별도로 받습니다(인계 담당자 Mac의 `~/jammy-handover-secrets/`). 내부 주소와 자격 증명이 있으므로 **절대 커밋하지 않습니다**.

| 파일 | 내용 |
| --- | --- |
| `site-A-kubeconfig.yaml`, `site-B-kubeconfig.yaml` | 거점별 kubeconfig |
| `ssh-config.txt` | host·VM SSH 설정 |
| `site-A-jammy-platform-values.yaml`, `site-B-jammy-platform-values.yaml` | `helm get values jammy-platform -n jammy` (2026-12-08, A revision 15, B revision 2) |
| `site-A-platform-resources-values.yaml` | Site A egress NetworkPolicy 두 개의 `spec`과 `s3-main-ca` 인증서. Site A `jammy-platform` 배포에 필수 (2026-12-08, live에서 생성) |
| `site-A-monitoring-values.yaml`, `site-B-monitoring-values.yaml` | `helm get values monitoring -n monitoring` (2026-12-08, A revision 8, B revision 7) |

values 파일은 인계 시점의 사본입니다. 배포 명령은 항상 현재 release에서 values를 다시 읽습니다. cluster를 새로 만들 때 이 사본을 씁니다.

1. `ssh-config.txt` 내용을 `~/.ssh/config`에 넣고 `User`를 본인 계정으로 바꿉니다. VM(`cp-main`, `cp-b2`)은 host를 ProxyJump로 거칩니다.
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

## 배포 명령 (운영 중인 release 갱신)

Helm `v4.3.2`와 `jq`가 필요합니다. 저장소 루트에서 bash 또는 zsh로 실행합니다. 새 클러스터 설치 절차는 [chart README](deploy/helm/jammy-platform/README.md)의 `Install or render` 절에 있습니다.

운영 release는 `values-split.yaml`·`values-mvp.yaml`을 **쓰지 않습니다**. 넣으면 nodeSelector·toleration이 운영과 달라집니다. 내부 주소처럼 저장소에 두지 않는 값은 현재 release에서 읽어 다시 넣습니다. `--server-side=false`는 항상 붙입니다.

### jammy-platform (Site A)

Site A의 NetworkPolicy 두 개와 Garage CA는 `~/jammy-handover-secrets/site-A-platform-resources-values.yaml`(mode 600, 커밋 금지)에 보관합니다. 배포는 이 파일을 그대로 사용합니다. live 객체를 바꿨거나 파일이 없으면 아래 명령으로 다시 만듭니다. 객체가 있는 클러스터에서만 만들 수 있으므로 새 클러스터에서는 보관한 파일을 사용합니다.

```sh
export KUBECONFIG=~/.kube/jammy-site-a.yaml
(
  umask 077
  mkdir -p ~/jammy-handover-secrets
  jq -en \
    --slurpfile archiver <(kubectl -n jammy get networkpolicy jammy-egress-archiver -o json) \
    --slurpfile processor <(kubectl -n jammy get networkpolicy jammy-egress-processor -o json) \
    --slurpfile ca <(kubectl -n jammy get configmap s3-main-ca -o json) \
    'if $archiver[0].spec and $processor[0].spec and $ca[0].data["ca.crt"]
     then {siteAResources: {
       archiverEgress: $archiver[0].spec,
       processorEgress: $processor[0].spec,
       caCertificate: $ca[0].data["ca.crt"]
     }} else error("Site A resource lookup failed") end' > ~/jammy-handover-secrets/site-A-platform-resources-values.yaml.tmp &&
    mv ~/jammy-handover-secrets/site-A-platform-resources-values.yaml.tmp ~/jammy-handover-secrets/site-A-platform-resources-values.yaml
)
```

```sh
export KUBECONFIG=~/.kube/jammy-site-a.yaml
LIVE=$(helm get values jammy-platform -n jammy -o json)
IMAGE_TAG=$(jq -r '.global.image.tag' <<<"$LIVE")   # 새 버전을 배포할 때는 새 <version>-<sha7>로 바꿉니다
ARGS=(deploy/helm/jammy-platform -n jammy
  -f deploy/helm/site-values/site-a.yaml
  -f deploy/helm/site-values/site-a-portal.yaml
  -f ~/jammy-handover-secrets/site-A-platform-resources-values.yaml
  --set-string "global.image.tag=$IMAGE_TAG"
  --set-string "global.s3.endpoint=$(jq -r '.global.s3.endpoint' <<<"$LIVE")"
  --set-string "dispatcher.env.PLANT_GATEWAY_URL=$(jq -r '.dispatcher.env.PLANT_GATEWAY_URL' <<<"$LIVE")"
  --set-string "portalWeb.image=ghcr.io/cloud4-final/jammy-application/portal-web:$IMAGE_TAG"
  --set-string "migrate.env.PGOPTIONS=-c lock_timeout=3000 -c statement_timeout=10000"
  --set-string "migrate.env.PGCONNECT_TIMEOUT=3")
```

적용 전에 비교합니다. `0.1.1` 첫 갱신에서 Helm manifest에는 Site A 리소스 세 개가 추가되고 archiver 두 개의 `JS_MAX_BYTES`가 제거됩니다. 추가 리소스의 `spec`과 CA 데이터가 현재 리소스와 일치하는지 확인합니다. `portal-web`이 지워지거나 archiver의 `S3_ENDPOINT`가 빠지는 diff가 있으면 중단합니다.

```sh
diff <(helm get manifest jammy-platform -n jammy) <(helm template jammy-platform "${ARGS[@]}")
helm template jammy-platform "${ARGS[@]}" | grep -c 'name: jammy-platform-portal-web'   # 4 (Deployment, Service)
helm template jammy-platform "${ARGS[@]}" | grep -c 'name: S3_ENDPOINT'                 # 4 (archiver-a1, a2, portal-publisher, portal-web)
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --dry-run=server --take-ownership >/dev/null && echo OK
```

**세 리소스를 Helm에 처음 편입할 때**(한 번만)는 두 가지가 필요합니다.

1. upgrade **전에** 아래 annotation을 붙입니다. 없으면 나중에 편입 전 revision으로 rollback할 때 Helm이 세 객체를 삭제합니다.

```sh
kubectl -n jammy annotate networkpolicy/jammy-egress-archiver networkpolicy/jammy-egress-processor configmap/s3-main-ca helm.sh/resource-policy=keep
```

2. 적용 명령에 `--take-ownership`을 붙입니다. 없으면 ownership 오류로 실패합니다.

기존 release의 dispatcher 설정과 live 설정이 다르면 적용 전에 그 차이를 검토합니다.

적용합니다. Site A의 `dispatcher`는 `LEASE_MODE=disabled`인데 `RollingUpdate`라서 새 Pod와 옛 Pod가 겹치면 명령이 중복될 수 있습니다. 먼저 0으로 줄입니다.

```sh
kubectl -n jammy scale deploy/jammy-platform-dispatcher --replicas=0
kubectl -n jammy wait --for=delete pod -l app.kubernetes.io/component=dispatcher --timeout=120s
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --timeout 10m --take-ownership   # 첫 편입
# helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --timeout 10m                  # 편입 후
kubectl -n jammy scale deploy/jammy-platform-dispatcher --replicas=1
kubectl -n jammy get deploy
```

### jammy-platform (Site B)

Site B의 `dispatcher`는 대기 상태(`0/0`)입니다.

```sh
export KUBECONFIG=~/.kube/jammy-site-b.yaml
LIVE=$(helm get values jammy-platform -n jammy -o json)
IMAGE_TAG=$(jq -r '.global.image.tag' <<<"$LIVE")
ARGS=(deploy/helm/jammy-platform -n jammy
  -f deploy/helm/site-values/site-b.yaml
  --set-string "global.image.tag=$IMAGE_TAG"
  --set-string "dispatcher.env.PLANT_GATEWAY_URL=$(jq -r '.dispatcher.env.PLANT_GATEWAY_URL' <<<"$LIVE")")
diff <(helm get manifest jammy-platform -n jammy) <(helm template jammy-platform "${ARGS[@]}")
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --dry-run=server >/dev/null && echo OK
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --timeout 10m
```

### monitoring

`deploy/monitoring/values-site-*.yaml`의 주소는 placeholder(`*.example.invalid` 등)입니다. 그대로 적용하면 수집이 끊기고 `alloy-logs`가 삭제됩니다. 현재 release의 values를 저장소 밖 파일로 받아 사용합니다. 차트를 바꾸지 않았다면 아래 `diff`는 빈 줄만 나옵니다.

```sh
export KUBECONFIG=~/.kube/jammy-site-a.yaml   # B는 jammy-site-b.yaml, 파일 이름도 b로
(umask 077; helm get values monitoring -n monitoring -o yaml > ~/monitoring-a-values.yaml)
diff <(helm get manifest monitoring -n monitoring) <(helm template monitoring deploy/monitoring -n monitoring -f ~/monitoring-a-values.yaml)
helm upgrade monitoring deploy/monitoring -n monitoring -f ~/monitoring-a-values.yaml --server-side=false --dry-run=server >/dev/null && echo OK
helm upgrade monitoring deploy/monitoring -n monitoring -f ~/monitoring-a-values.yaml --server-side=false
```

## 롤백

`kubectl rollout undo`는 **사용하지 않습니다**. 남아 있는 옛 ReplicaSet은 삭제한 `jammy-exp`·`plantsim`을 참조하므로, 되돌리면 없는 대상에 접속합니다. `helm rollback`을 사용합니다.

```sh
export KUBECONFIG=~/.kube/jammy-site-a.yaml
helm history jammy-platform -n jammy
helm get values jammy-platform -n jammy --revision <N>   # image tag, PLANT_GATEWAY_URL 확인
helm rollback jammy-platform <N> -n jammy --server-side=false --dry-run=server
helm rollback jammy-platform <N> -n jammy --server-side=false --timeout 10m
```

| 대상 | 되돌릴 수 있는 revision (2026-12-08 기준) |
| --- | --- |
| Site A `jammy-platform` | 13 이상. 12 이하는 `PLANT_GATEWAY_URL`이 삭제된 `plantsim`이고 `monitoringNamespace`가 `jammy-exp-obs`입니다. 13은 `portal-publisher`가 1개이므로 보통 14를 씁니다. |
| Site B `jammy-platform` | revision 1은 `plantsim`을 참조하므로 쓰지 않습니다. 2 이전 버전이 필요하면 위 배포 명령을 이전 `IMAGE_TAG`로 실행합니다. |

- Site A는 배포와 같이 `dispatcher`를 0으로 줄인 뒤 rollback하고 1로 되돌립니다.
- `helm rollback`은 Secret과 DB schema를 되돌리지 않습니다. schema는 8을 유지합니다.

### Site A 리소스 편입 후 rollback

편입 전 revision(15 이하)의 manifest에는 `jammy-egress-archiver`, `jammy-egress-processor`, `s3-main-ca`가 없습니다. annotation 없이 rollback하면 Helm이 세 객체를 삭제하고, `s3-main-ca`를 mount하는 archiver Pod가 새로 뜨지 못합니다. 실제 rollback으로는 시험하지 않았습니다.

1. rollback **전에** annotation을 확인합니다. 세 줄 모두 `keep`이어야 하며, 아니면 위의 `kubectl annotate` 명령을 먼저 실행합니다. rollback dry-run은 삭제 대상을 알려주지 않습니다.

```sh
kubectl -n jammy get networkpolicy/jammy-egress-archiver networkpolicy/jammy-egress-processor configmap/s3-main-ca \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.annotations.helm\.sh/resource-policy}{"\n"}{end}'
```

2. 위 절차로 rollback합니다. 세 객체는 클러스터에 남고 release에서만 빠집니다. 다시 upgrade할 때는 남은 ownership metadata로 편입되며, ownership 오류가 나면 `--take-ownership`을 붙입니다.
3. 이미 삭제됐다면 위 Site A `ARGS`를 설정하고 다시 만든 뒤 annotation을 붙입니다. 이렇게 만든 객체는 다음 upgrade에 `--take-ownership`이 필요합니다.

```sh
helm template jammy-platform "${ARGS[@]}" --show-only templates/site-a-resources.yaml | kubectl -n jammy apply -f -
```

## 모니터링 확인

관측 stack은 `jammy-obs` host에 있습니다([jammy-observability](https://github.com/cloud4-final/jammy-observability)). Tailscale 접속과 `jammy-obs` 계정이 필요합니다.

```sh
# 내려간 대상: result가 []여야 정상
ssh <계정>@jammy-obs "curl -s -G http://127.0.0.1:8428/api/v1/query --data-urlencode 'query=up==0'"
# 수집 대상 수: up==0은 대상이 사라진 경우를 못 잡으므로 같이 봅니다
ssh <계정>@jammy-obs "curl -s -G http://127.0.0.1:8428/api/v1/query --data-urlencode 'query=count by(site,job)(up)'" | jq -r '.data.result[] | "\(.metric.site) \(.metric.job) \(.value[1])"'
# 발생 중인 경보: Watchdog 하나만 있어야 정상
ssh <계정>@jammy-obs "curl -s http://127.0.0.1:8880/api/v1/alerts" | jq -r '.data.alerts[] | "\(.state) \(.name)"'
# Grafana: tunnel을 연 뒤 http://localhost:3000
ssh -L 3000:127.0.0.1:3000 <계정>@jammy-obs
```

2026-12-08 기준 수집 대상 수:

| site | jammy | kubelet | cadvisor | nats | postgres | vm | node_datavm | garage |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `jammy-a` | 15 | 6 | 6 | 3 | 3 | 3 | 7 | 1 |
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
