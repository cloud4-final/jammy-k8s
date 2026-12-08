# JAMMY Kubernetes 배포 참조

애플리케이션 사전 준비(PostgreSQL, NATS JetStream, S3, DynamoDB/SQS, Secret 구성), 이미지 태그 규칙, 환경 변수 계약 전체는 [`jammy-application`의 `docs/backend/HANDOVER.md`](https://github.com/cloud4-final/jammy-application/blob/main/docs/backend/HANDOVER.md)를 정본으로 따릅니다.

이 저장소에서는 해당 절차가 사용하는 Helm 차트·values·검증 도구를 제공합니다.

| 항목 | 경로 |
| --- | --- |
| 기본 Helm 차트 (`jammy-platform`) | [`deploy/helm/jammy-platform/`](../../deploy/helm/jammy-platform/) |
| 프로필별 values (`mvp`, `split`) | [`values-mvp.yaml`](../../deploy/helm/jammy-platform/values-mvp.yaml), [`values-split.yaml`](../../deploy/helm/jammy-platform/values-split.yaml) |
| 사이트별 values | [`deploy/helm/site-values/`](../../deploy/helm/site-values/) |
| 모니터링 Helm 차트 | [`deploy/monitoring/`](../../deploy/monitoring/) |
| k3d 스모크 스크립트 | [`deploy/helm/k3d-smoke.sh`](../../deploy/helm/k3d-smoke.sh), [`ops/monitoring/k3d-smoke.sh`](../../ops/monitoring/k3d-smoke.sh) |

배포 명령 요약은 루트 [README.md](../../README.md)를 참고하세요.
