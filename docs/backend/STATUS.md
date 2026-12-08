# 애플리케이션·Kubernetes 운영 상태 안내

애플리케이션 및 전체 운영 상태의 정본(Source of Truth)은 [`jammy-application`의 `docs/backend/STATUS.md`](https://github.com/cloud4-final/jammy-application/blob/main/docs/backend/STATUS.md)에서 관리합니다.

이 저장소에는 해당 문서가 참조하는 Kubernetes 배포·운영 산출물만 보관합니다.

| 구분 | 경로 |
| --- | --- |
| Site A / Site B Helm values | [`deploy/helm/site-values/`](../../deploy/helm/site-values/) |
| k3s grace period 설정·원복 | [`ops/k3s/README.md`](../../ops/k3s/README.md) |
| Patroni 격리 시험 절차 | [`ops/db/patroni/README.md`](../../ops/db/patroni/README.md) |
| Task 1~11, 14 시험 증적 | [`ops/evidence/`](../../ops/evidence/) |
