# Kubernetes 운영 상태 (2026-12-10 확인)

release, 이미지, workload는 2026-12-10에 `helm list`, `kubectl get`으로 확인했습니다. 서버 설정 파일의 값은 2026-12-08 확인 기준입니다. 배포·롤백 명령은 루트 [README.md](../../README.md)에 있습니다.

## Helm release

| Site | `jammy-platform` | `monitoring` | 이미지 tag |
| --- | --- | --- | --- |
| A | revision 22 (2026-12-10 08:53 KST) | revision 10 | `0.1.0-2b2f65b` |
| B | revision 5 (2026-12-10 03:23 KST) | revision 8 | `0.1.0-2b2f65b` |

chart는 두 Site 모두 `0.1.1`입니다. `2b2f65b`는 `jammy-application` `main`(PR #87, archiver `raw_bytes`)이며 모든 서비스가 Go입니다. 예외는 아래 Site A `dispatcher`입니다. `global.writeFence=true`입니다. revision 22는 이미지 변경 없이 재해복구 파드 배치만 바꿨습니다(PR #19). 되돌릴 수 있는 revision은 Site A 19 이상, Site B 3 이상입니다(revision 20·4는 `07b8253` 배포).

이미지는 `ghcr.io/cloud4-final/jammy-application/<service>:<tag>`입니다. B에는 팀원 release `airflow-b1`(`airflow-test` namespace)도 있습니다. 이 저장소와 관계없습니다.

## Node

k3s `v1.37.2+k3s1`, Ubuntu 24.04. app node에는 `jammy.io/role=app` label이 있고 taint는 없습니다.

| Site | control-plane | app (`jammy.io/role=app`) |
| --- | --- | --- |
| A | `cp-main`, `cp-a1`, `cp-a2` (내장 etcd 3대) | `app-main`, `app-a1`, `app-a2` |
| B | `cp-b2` (1대, etcd 없음) | `app-b1`, `app-b2` |

## Workload (`jammy` namespace)

Site A는 Deployment 10개, Pod 22개가 모두 Running입니다. app 노드(`app-main`, `app-a1`, `app-a2`) 한 대가 멈춰도 각 역할이 남도록 hostname 분산을 `DoNotSchedule`·`nodeTaintsPolicy: Honor`로 강제합니다.

| Deployment | Replica | 비고 |
| --- | --- | --- |
| `ingest-a1`, `ingest-a2` | 1, 1 | `app-a1`, `app-a2`에 고정 (`jammy.io/ingest-instance`) |
| `archiver-a1`, `archiver-a2` | 1, 1 | 위와 같은 node. stream `raw-a1`, `raw-a2` |
| `processor` | 4 | app 노드 3대에 분산(2026-12-10 rev 22: `app-main` 2, `app-a1` 1, `app-a2` 1). 2개를 받는 노드는 스케줄러가 정합니다 |
| `instruction-api` | 3 | app 노드마다 1개 |
| `operator-dashboard` | 2 | `app-a1`, `app-a2`에 1개씩 (`role: ingest`) |
| `portal-publisher` | 3 | app 노드마다 1개. leader election으로 1개만 발행 |
| `portal-web` | 3 | app 노드마다 1개(PDB 포함). admin port 9090(`/metrics`, `/livez`, `/readyz`)과 scrape annotation |
| `dispatcher` | 3 | app 노드마다 1개(필수 anti-affinity). lease를 가진 리더 1개만 지시를 처리합니다. rev 17부터 Helm 관리(Roles Anywhere, `LEASE_MODE=dynamodb`). 실제 이미지는 기존 `dispatcher@sha256:4141308e…`이며 공통 tag 변경 시 telemetry의 `service.version` 변경으로 Pod가 롤링될 수 있습니다. 이전 테스트 spec·복원 파일은 사용 중단했습니다. |

Site B는 `instruction-api` 1, `operator-dashboard` 1이 Running이고 `dispatcher`는 대기 상태(replica 0)이므로 B에는 dispatcher metric이 없습니다.

## NodePort

| Site | Service | NodePort |
| --- | --- | --- |
| A | `instruction-api` | 30080 |
| A | `operator-dashboard` | 30081 |
| A | `portal-web` | 30082 |
| A | `ingest-a1`, `ingest-a2` | 31801, 31802 |
| B | `instruction-api` | 30080 |

## monitoring namespace

| Site | 구성 |
| --- | --- |
| A | `vm`, `vmagent-a1`, `vmagent-a2`, `kube-state-metrics`, `nats-exporter` 2, `postgres-exporter` 2, `alloy-logs` DaemonSet 6 |
| B | 같은 구성, `alloy-logs` 3 |

vmagent는 `jammy-obs`의 VictoriaMetrics에 바로 보냅니다(relay 없음). `alloy-logs`는 `jammy-obs`의 VictoriaLogs로 보냅니다. 자세한 내용은 [deploy/monitoring/README.md](../../deploy/monitoring/README.md)에 있습니다.

## 외부 의존

주소 값은 저장소에 두지 않습니다. Secret `jammy-platform-secrets`와 Helm release values에 있습니다.

| 대상 | Site A | Site B | 설정 위치 |
| --- | --- | --- | --- |
| PostgreSQL | `db-main`, `db-a1`, `db-a2` (다중 호스트 DSN, `target_session_attrs=read-write`) | `db-b2` | Secret `DATABASE_URL` |
| NATS JetStream | `js-main`, `js-a1`, `js-a2` | `js-b1` | Secret `NATS_URL` (3 서버, site-a ingest도 사용, `NATS_DONT_RANDOMIZE=false`). `NATS_URL_A1`, `NATS_URL_A2`는 `values-split.yaml`만 사용 |
| Garage (S3) | `s3-main`, bucket 자격 증명 Secret `jammy-meter-s3` | 사용 안 함 | values `global.s3.endpoint` |
| `jammy-load` gateway (:8080) | `dispatcher`가 제어 명령 전송 | 같음 (replica 0) | values `dispatcher.env.PLANT_GATEWAY_URL` |
| `jammy-obs` (Tailscale) | metrics, logs 수신 | 같음 | monitoring values `obs.metricsURL`, `alloyLogs.endpoint` |
| PostgreSQL exporter DSN | Secret `pg-mon-prod` | Secret `pg-mon-b` | `monitoring` namespace |

## 저장소 밖에서 설정된 값

- k3s `node-monitor-grace-period=20s`: `cp-main`, `cp-a1`, `cp-a2`, `cp-b2`의 `/etc/rancher/k3s/config.yaml`에 `kube-controller-manager-arg`로 설정되어 있습니다.
- dashboard·portal SSH 로그인 proxy: `jammy-main`의 user systemd unit `jammy-t14-ssh-login.service`가 NodePort 30081, 30082 앞에서 동작합니다. unit 파일은 `~/.config/systemd/user/`에 있습니다.
- instruction-api `HMAC_KEYS`: Helm 밖에서 만든 Secret `jammy-platform-secrets`에 있습니다. key id는 A·B 모두 `dashboard`, `command-router`(command router용)입니다. Helm upgrade를 해도 유지됩니다.
- `app-a1`, `app-a2` host 방화벽: `/etc/jammy/lan-fw.nft`(`inet jammy_lan`)의 `forward` chain이 `ct state established,related`를 허용합니다(2026-12-08 변경). 그래서 이 node의 Pod도 `jammy-load` gateway에 접속합니다. 이 파일을 관리하는 Ansible role(`vm-lan-nic`) 반영은 담당자 쪽에서 진행 중입니다.

## 알려진 제약

- `jammy-obs`에서 `Watchdog` 외에 `JetStreamConsumerStalled`(`jammy-b`, `b1-history-first-trial` consumer)가 발생 중입니다. `activeAt`은 2026-12-08 13:38 KST이며, 같은 날 23:39(B)·23:41(A) KST `jammy-platform` 배포 전입니다.
- Site A NetworkPolicy 두 개와 `s3-main-ca`는 Helm 소유이며 `helm.sh/resource-policy=keep`입니다.
- `kubectl rollout undo`는 쓰지 않습니다. 옛 ReplicaSet이 삭제된 대상을 참조합니다(README 롤백 절).
