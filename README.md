# JAMMY Kubernetes & Operations

JAMMY 플랫폼의 Kubernetes 배포(Helm chart), 모니터링 스택, 운영·복구 스크립트(`ops/`), 운영 문서를 관리하는 저장소입니다.

애플리케이션 소스 코드와 컨테이너 이미지 빌드는 [jammy-application](https://github.com/cloud4-final/jammy-application)에 있습니다.

## 저장소 구조

| 경로 | 내용 |
| --- | --- |
| `deploy/helm/jammy-platform/` | JAMMY 백엔드 서비스 Helm chart, unit test(`tests/`), 기본 values(`values-mvp.yaml`, `values-split.yaml`) |
| `deploy/helm/site-values/` | Site A / Site B 배포용 values 오버라이드 (`site-a.yaml`, `site-a-portal.yaml`, `site-b.yaml`) |
| `deploy/helm/k3d-smoke.sh` | k3d 기반 `jammy-platform` 스모크 테스트 스크립트 (`jammy-application`의 로컬 Compose 의존성과 이미지 필요) |
| `deploy/monitoring/` | VictoriaMetrics, vmagent, Alloy, kube-state-metrics, exporter Helm chart 및 site values |
| `ops/` | 운영·복구 스크립트 (`baseline/`, `dataflow/`, `db/`, `k3s/`, `monitoring/`, `requirements/`, `rollback/`, `tests/`) |
| `docs/history.md` | Task별 시험 증적 이력 (삭제 전 커밋 참조) |
| `docs/backend/HANDOVER.md` | Kubernetes 인수인계 및 Arm-1(mvp) / Arm-2(split) 설치 절차 |
| `docs/backend/STATUS.md` | 운영 환경 구성 및 최신 상태 요약 |

## 이미지 태그와 앱 버전의 관계

- 모든 서비스 이미지는 `ghcr.io/cloud4-final/jammy-application/<service>:<tag>` 경로로 발행됩니다.
- `jammy-platform` 차트의 `appVersion`은 배포 대상 JAMMY 버전(`0.1.0`)을 가리킵니다.
- 실제 이미지 태그는 `jammy-application`의 `main` 빌드 커밋에서 생성되는 `<version>-<sha7>`(예: `0.1.0-9e59316`) 또는 릴리스 태그를 사용합니다.
- 배포 시 반드시 `global.image.tag`에 활성 서비스 이미지가 모두 발행된 공통 `<version>-<sha7>` 태그를 명시합니다. 자세한 내용은 [HANDOVER.md](docs/backend/HANDOVER.md#1-이미지와-태그)를 참고하세요.

## 배포 명령

사전 준비(PostgreSQL, NATS JetStream, S3, Secret 생성 등)는 [HANDOVER.md](docs/backend/HANDOVER.md)를 따릅니다.

### jammy-platform (Site A — split)

```sh
helm upgrade --install jammy-platform deploy/helm/jammy-platform \
  --namespace jammy --create-namespace \
  -f deploy/helm/jammy-platform/values-split.yaml \
  -f deploy/helm/site-values/site-a.yaml \
  --set-string global.image.tag="$IMAGE_TAG" \
  --set-string dispatcher.env.PLANT_GATEWAY_URL="$PLANT_GATEWAY_URL"
```

### jammy-platform (Site B — mvp)

```sh
helm upgrade --install jammy-platform deploy/helm/jammy-platform \
  --namespace jammy --create-namespace \
  -f deploy/helm/jammy-platform/values-mvp.yaml \
  -f deploy/helm/site-values/site-b.yaml \
  --set-string global.image.tag="$IMAGE_TAG" \
  --set-string dispatcher.env.PLANT_GATEWAY_URL="$PLANT_GATEWAY_URL"
```

### monitoring

```sh
helm upgrade --install monitoring deploy/monitoring \
  --namespace monitoring --create-namespace \
  -f deploy/monitoring/values-site-a.yaml
```

## 검증

```sh
helm unittest deploy/helm/jammy-platform
helm unittest deploy/monitoring
helm lint --strict deploy/helm/jammy-platform -f deploy/helm/jammy-platform/values-mvp.yaml -f deploy/helm/jammy-platform/tests/site-values.yaml
helm lint --strict deploy/helm/jammy-platform -f deploy/helm/jammy-platform/values-split.yaml -f deploy/helm/jammy-platform/tests/site-values.yaml
helm lint --strict deploy/monitoring -f deploy/monitoring/values-site-a.yaml
find deploy ops -name '*.sh' -print0 | xargs -0 shellcheck
```
