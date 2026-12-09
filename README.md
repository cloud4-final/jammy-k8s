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
| `ssh-config-handover.txt` | host·VM SSH 설정 |
| `site-A-jammy-platform-values.yaml`, `site-B-jammy-platform-values.yaml` | `helm get values jammy-platform -n jammy` (2026-12-09, A revision 16, B revision 3) |
| `site-A-platform-resources-values.yaml` | Site A egress NetworkPolicy 두 개의 `spec`과 `s3-main-ca` 인증서. Site A `jammy-platform` 배포에 필수 (2026-12-08, live에서 생성) |
| `site-A-dispatcher-test-restore.yaml` | Site A `dispatcher` 테스트 Deployment. Site A `jammy-platform` upgrade·rollback 뒤 `kubectl replace`로 복원 |
| `site-A-monitoring-values.yaml`, `site-B-monitoring-values.yaml` | `helm get values monitoring -n monitoring` (2026-12-09, A revision 9, B revision 8) |

values 파일은 인계 시점의 사본입니다. 배포 명령은 항상 현재 release에서 values를 다시 읽습니다. cluster를 새로 만들 때 이 사본을 씁니다.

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

2026-12-10 기준(Site A revision 21) Site A `dispatcher`는 Helm이 관리하는 Roles Anywhere 이미지(`dispatcher@sha256:4141308e…`, `dispatcher.aws.rolesAnywhere`, replica 2)입니다. 정다정이 revision 17-19에서 비공개 values에 설정했고, 이 값은 `helm get values`에 들어 있습니다. 배포는 현재 release의 values에서 시작하고 `global.image.tag`와 `portalWeb.image`만 바꿉니다. 테스트 dispatcher 복원 파일과 `dispatcher.replicas=0`은 쓰지 않습니다(옛 방식은 아래 이력).

```sh
export KUBECONFIG=~/.kube/jammy-site-a.yaml
(umask 077; helm get values jammy-platform -n jammy -o yaml > ~/jammy-a-values.yaml)
IMAGE_TAG=<version>-<sha7>   # 새로 배포할 태그
ARGS=(deploy/helm/jammy-platform -n jammy
  -f ~/jammy-a-values.yaml
  -f ~/jammy-handover-secrets/site-A-platform-resources-values.yaml
  --set-string "global.image.tag=$IMAGE_TAG"
  --set-string "portalWeb.image=ghcr.io/cloud4-final/jammy-application/portal-web:$IMAGE_TAG")
```

적용 전에 비교합니다. `portal-web`이 지워지거나 archiver의 `S3_ENDPOINT`가 빠지는 diff가 있으면 중단합니다. `dispatcher` Deployment는 `OTEL_RESOURCE_ATTRIBUTES`의 `service.version`만 바뀌어야 합니다(차트가 `global.image.tag`에서 만듭니다). 이 변경으로 `dispatcher` Pod가 롤링됩니다.

```sh
diff <(helm get manifest jammy-platform -n jammy) <(helm template jammy-platform "${ARGS[@]}")
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --dry-run=server >/dev/null && echo OK
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --timeout 10m
kubectl -n jammy rollout status deploy/jammy-platform-dispatcher
kubectl -n jammy get deploy
```

#### 이력: 테스트 dispatcher 복원 방식 (revision 16까지, 현재 사용하지 않음)

2026-12-10 overnight 배포(revision 20) 전까지 쓴 방식입니다. 아래 `ARGS`의 `--set dispatcher.replicas=0`과 복원 파일은 현재 절차가 아닙니다.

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
  --set-string "migrate.env.PGCONNECT_TIMEOUT=3"
  --set dispatcher.replicas=0)   # 테스트 dispatcher를 쓰는 동안 유지합니다 (아래 설명)
```

Site A의 live `dispatcher`는 Helm release와 다른 테스트 spec입니다(`jammy-dispatcher-roles-anywhere:1208-amd64`, replica 2, `LEASE_MODE=dynamodb`). release에는 `dispatcher.replicas=0`으로 기록합니다. upgrade는 live Deployment에서 release manifest에 있는 필드(image, replica, `LEASE_MODE` 등)를 release 값으로 바꾸므로, 끝난 직후 `site-A-dispatcher-test-restore.yaml`로 복원합니다. 그 사이에는 `dispatcher`가 중단됩니다(2026-12-08 23:41 KST Site A 배포에서 약 23초 이내. Site B는 같은 날 23:39 KST에 배포).

적용 전에 비교합니다. `portal-web`이 지워지거나 archiver의 `S3_ENDPOINT`가 빠지는 diff가 있으면 중단합니다. 복원 파일과 live가 다르면(`kubectl diff`에 출력이 있으면) 복원 파일을 먼저 갱신합니다.

```sh
kubectl diff -f ~/jammy-handover-secrets/site-A-dispatcher-test-restore.yaml
diff <(helm get manifest jammy-platform -n jammy) <(helm template jammy-platform "${ARGS[@]}")
helm template jammy-platform "${ARGS[@]}" | grep -c 'name: jammy-platform-portal-web'   # 4 (Deployment, Service)
helm template jammy-platform "${ARGS[@]}" | grep -c 'name: S3_ENDPOINT'                 # 4 (archiver-a1, a2, portal-publisher, portal-web)
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --dry-run=server >/dev/null && echo OK
```

적용하고 바로 복원합니다. upgrade가 실패해도 복원 명령은 실행합니다.

```sh
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --timeout 10m
kubectl replace -f ~/jammy-handover-secrets/site-A-dispatcher-test-restore.yaml
kubectl -n jammy rollout status deploy/jammy-platform-dispatcher
kubectl -n jammy get deploy
```

테스트를 끝내고 Helm `dispatcher`로 돌아갈 때는 `ARGS`에서 `--set dispatcher.replicas=0`을 빼고, 복원 명령은 실행하지 않습니다. `--server-side=false` upgrade는 manifest에 없는 live 전용 필드를 지우지 않으므로, 테스트 Deployment를 지우고 upgrade로 다시 만듭니다. 남는 필드는 env `SQS_QUEUE_URL`, `LEASE_HOLDER`, `LEASE_TABLE`, `LEASE_AUTO_ACQUIRE`, `AWS_*`와 volume·mount `aws-config`(`jammy-aws-config`), `aws-cert`(`jammy-site-a-cert`)입니다. 삭제부터 새 Pod가 뜰 때까지 `dispatcher`는 중단됩니다.

```sh
kubectl -n jammy delete deploy/jammy-platform-dispatcher --ignore-not-found --cascade=foreground --timeout=120s &&
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --timeout 10m
```

upgrade 뒤 확인합니다. 두 번째 명령은 아무것도 출력하지 않아야 합니다.

```sh
kubectl -n jammy rollout status deploy/jammy-platform-dispatcher
kubectl -n jammy get deploy jammy-platform-dispatcher -o json |
  jq -r '.spec.template.spec | (.containers[0].env[].name | select(test("^(SQS_QUEUE_URL|LEASE_HOLDER|LEASE_TABLE|LEASE_AUTO_ACQUIRE|AWS_)"))), (.volumes[]?.name | select(startswith("aws-")))'
```

Helm `dispatcher`는 `LEASE_MODE=disabled`라서 새 Pod와 옛 Pod가 겹치면 명령이 중복될 수 있습니다. 복귀한 뒤의 배포는 먼저 0으로 줄입니다.

```sh
kubectl -n jammy scale deploy/jammy-platform-dispatcher --replicas=0 &&
kubectl -n jammy wait --for=delete pod -l app.kubernetes.io/component=dispatcher --timeout=120s &&
helm upgrade jammy-platform "${ARGS[@]}" --server-side=false --timeout 10m
```

> 이력: Site A 리소스 세 개는 revision 16에서 Helm에 편입했습니다(`helm.sh/resource-policy=keep` annotation, `--take-ownership` 1회). 다시 할 필요는 없습니다.

#### Site A dispatcher Roles Anywhere 편입

Site A에는 revision 17-19에서 편입을 마쳤습니다(이력). `dispatcher.aws.rolesAnywhere`는 Site A의 비공개 values 파일에서 활성화합니다. 아래 키의 실제 값은 저장소 밖에서 관리합니다. 이 절의 Site A `ARGS`에는 비공개 values 파일을 추가하고, 테스트 dispatcher 유지에 쓰던 `--set dispatcher.replicas=0`은 뺍니다. 활성화할 때는 비공개 파일의 `dispatcher.replicas: 2`를 렌더에서 확인합니다.

| 위치 | 필수 항목 |
| --- | --- |
| `dispatcher.aws.rolesAnywhere` | `enabled: true`, `image`(서명 도우미 포함 linux/amd64 이미지의 `@sha256:…` digest), `region`, `trustAnchorArn`, `profileArn`, `roleArn`, `certSecretName`(기존 TLS Secret) |
| `dispatcher` | `replicas: 2` |
| `dispatcher.env` | `LEASE_MODE`, `LEASE_TABLE`, `LEASE_HOLDER`, `LEASE_AUTO_ACQUIRE`, `SQS_QUEUE_URL`, `PLANT_GATEWAY_URL`(현재 운영의 `LIVE` 값) |

실제 A 복원 파일과 `helperPath`, `configMountPath`, `certMountPath`, lease·SQS 값을 대조합니다. 현재 `PLANT_GATEWAY_URL`은 위 Site A 준비 단계의 `LIVE` 조회와 같은 값인지 확인합니다.

현재 시험에 사용하는 `jammy-dispatcher-roles-anywhere:1208-amd64`는 레지스트리에 게시하지 않은 노드 로컬 이미지입니다. `aws_signing_helper`를 포함한 linux/amd64 이미지를 GHCR에 게시하고 해당 digest를 확인한 뒤에만 비공개 values의 `dispatcher.aws.rolesAnywhere.enabled=true`를 배포합니다.

차트는 릴리스 이름을 붙인 `jammy-platform-dispatcher-aws` ConfigMap을 만들고 기존 TLS Secret을 참조합니다. 기존 `jammy-aws-config`는 이전 dispatcher의 복원에 사용합니다. 인증서 볼륨은 읽기 전용이며, Pod 그룹 65532와 모드 `0440`으로 비루트 프로세스가 파일을 읽습니다. 이 모드에서 dispatcher는 AWS 프로필의 `credential_process`를 사용합니다.

업그레이드 전에 live Deployment의 Helm 소유권을 확인합니다.

```sh
kubectl -n jammy get deploy jammy-platform-dispatcher \
  -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}{"\n"}{.metadata.annotations.meta\.helm\.sh/release-namespace}{"\n"}{.metadata.labels.app\.kubernetes\.io/managed-by}{"\n"}'
```

출력 세 줄이 순서대로 `jammy-platform`, `jammy`, `Helm`일 때만 진행합니다. 필드가 없거나 값이 다르면 적용을 중단하고 소유권을 확인합니다.

| 시점 | 확인 항목 |
| --- | --- |
| 배포 준비 | A 복원 manifest를 확보하고 배포 직전 정상 Helm revision 번호를 기록합니다. 실제 digest의 이미지에서 서명 도우미가 비루트 UID로 실행되는지, 기존 TLS Secret의 만료와 키 이름, lease·SQS 설정을 확인합니다. |
| 렌더·검토 | dispatcher와 새 ConfigMap의 차이, 이미지 digest, 환경변수, Secret 참조, 마운트 경로를 대조합니다. Helm 서버 dry-run을 먼저 확인합니다. |
| 승인된 배포 창 | 위의 테스트 Deployment 교체 절차대로 기존 dispatcher Deployment를 foreground 삭제하여 이전 Pod가 모두 종료된 뒤, 비공개 values를 포함해 upgrade합니다. 이 사이에 지시 처리 공백이 생깁니다. Helm이 생성한 replica 2개가 Ready인지 확인합니다. |
| 업그레이드 후 | 위 #11의 잔여 환경변수 검사 명령은 기본 dispatcher로 복귀할 때 사용합니다. Roles Anywhere 이전은 live Deployment와 `helm get manifest jammy-platform -n jammy`의 dispatcher Deployment에서 컨테이너별 env 이름·volumeMounts 및 Pod의 volume 이름을 비교합니다. 복원 파일에서만 들어온 항목이 0개인지 확인합니다. 잔존 항목이 있으면 승인된 절차로 정리한 뒤 다시 대조합니다. 이어서 lease 갱신과 승인한 시험 지시의 SQS 처리·DB 반영·설비 ACK를 확인합니다. |
| 원복 | lease 갱신이나 시험 지시가 실패하면 새 dispatcher Pod가 종료된 뒤 배포 직전에 기록한 revision으로 `helm rollback --server-side=false`를 실행합니다. revision 16처럼 dispatcher가 0개인 revision은 인계 문서의 복원 파일을 적용해 dispatcher가 준비될 때까지 지시 처리 공백이 생깁니다. 복원 뒤 lease holder·epoch와 지시 처리를 확인합니다. |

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

`kubectl rollout undo`는 **사용하지 않습니다**. 남아 있는 옛 ReplicaSet은 삭제한 `jammy-exp`·`plantsim`을 참조하므로, 되돌리면 없는 대상에 접속합니다. `helm rollback`을 사용합니다. Site A는 마지막 명령을 실행하기 전에 아래 `Site A rollback` 설명을 따릅니다.

```sh
export KUBECONFIG=~/.kube/jammy-site-a.yaml
helm history jammy-platform -n jammy
helm get values jammy-platform -n jammy --revision <N>   # image tag, PLANT_GATEWAY_URL 확인
helm rollback jammy-platform <N> -n jammy --server-side=false --dry-run=server
helm rollback jammy-platform <N> -n jammy --server-side=false --timeout 10m
```

| 대상 | 되돌릴 수 있는 revision (2026-12-10 기준) |
| --- | --- |
| Site A `jammy-platform` | 19 이상만 (19 = overnight 배포 전 마지막 상태: `8eaac6a` 이미지 + Roles Anywhere dispatcher) |
| Site B `jammy-platform` | 3 이상만 (3 = overnight 배포 전 마지막 상태) |

- 더 이전 이미지가 필요하면 rollback 대신 위 배포 명령을 이전 `IMAGE_TAG`로 실행합니다.
- `helm rollback`은 Secret과 DB schema를 되돌리지 않습니다. schema는 8을 유지합니다.

### Site A rollback

Site A의 `<N>`은 19 이상이며 모두 Helm 관리 Roles Anywhere `dispatcher`입니다. 복원 파일은 쓰지 않습니다. 이미지 tag가 바뀌면 `dispatcher` Pod가 롤링됩니다.

```sh
helm rollback jammy-platform <N> -n jammy --server-side=false --dry-run=server
helm rollback jammy-platform <N> -n jammy --server-side=false --timeout 10m
kubectl -n jammy rollout status deploy/jammy-platform-dispatcher
```

#### 이력: 테스트 dispatcher 복원 방식 (revision 16까지, 현재 사용하지 않음)

테스트 `dispatcher`를 쓰는 동안에는 배포와 같은 순서를 씁니다. `<N>`은 release에 `dispatcher.replicas=0`이 기록된 revision만 고릅니다(`helm get values`로 확인). `kubectl diff`에 출력이 있으면 복원 파일을 먼저 갱신합니다. rollback이 실패해도 복원 명령은 실행합니다.

```sh
kubectl diff -f ~/jammy-handover-secrets/site-A-dispatcher-test-restore.yaml
helm rollback jammy-platform <N> -n jammy --server-side=false --timeout 10m
kubectl replace -f ~/jammy-handover-secrets/site-A-dispatcher-test-restore.yaml
kubectl -n jammy rollout status deploy/jammy-platform-dispatcher
```

Helm `dispatcher`로 돌아간 뒤에는 `dispatcher`를 0으로 줄인 뒤 rollback하고 1로 되돌립니다. 복원 명령은 실행하지 않습니다.

```sh
kubectl -n jammy scale deploy/jammy-platform-dispatcher --replicas=0 &&
kubectl -n jammy wait --for=delete pod -l app.kubernetes.io/component=dispatcher --timeout=120s &&
helm rollback jammy-platform <N> -n jammy --server-side=false --timeout 10m &&
kubectl -n jammy scale deploy/jammy-platform-dispatcher --replicas=1
```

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
