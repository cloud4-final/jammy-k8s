# Site A 운영자 설비·작업 예약

Site A의 운영자 대시보드만 `jammy-flex-schedule-relay.jammy.svc.cluster.local:8443`에 접근한다. 비공개 Unix 소켓을 기존 승인 SSH 경로로 iMac의 `127.0.0.1:18587`에 연결한다. 이 포트에는 앱 저장소의 `tools/flexsim/scheduler_bridge.py`가 있으며, `jammy-load` ESS 스케줄러와 `jammy-d1`의 D1 집계 스케줄러만 호출한다.

1. iMac에서 승인된 앱 커밋의 중계기와 [전송 스크립트](run-flex-schedule-tunnel.sh)를 별도 사용자 LaunchAgent에서 실행한다. 중계기 토큰은 소유자 전용의 64자 소문자 hex 파일에 둔다. SSH 세션과 프로세스가 연결 단절 후 재시작하는지 확인한다. 스케줄러 대상 두 호스트의 ED25519 지문을 인증된 Tailscale 세션과 대조해 전용 known_hosts로 고정하고 [OpenSSH 호출 스크립트](run-flex-scheduler-target-ssh.sh)를 중계기의 대상 클라이언트로 지정한다. macOS 백그라운드에서 GUI를 실행하는 Tailscale 명령은 중계에 사용하지 않는다.
2. Relay DNS 이름의 TLS 인증서 및 키는 `jammy-flex-schedule-relay-tls`를 사용한다. 대시보드의 토큰과 TLS 신뢰 묶음은 별도의 Secret에 둔다. 신뢰 묶음에는 기존 대시보드의 루트 인증서와 계보 전용 CA를 보존하고, 예약 Relay CA를 추가한다.
3. 차트 소스의 새 아티팩트와 HelmRelease Ready를 먼저 검증한다. 예약 기능을 지원하는 서명 이미지가 나온 뒤 `operator-dashboard.flexScheduleSecretName`와 `DASHBOARD_FLEX_ORIGIN`을 함께 반영한다.
4. 비인증과 교차 Origin 요청 거절, 활성 사이트 확인, ESS·D1 같은 승인 ID의 중복 억제, 대상 실행기 사용, 완료 상태와 실제 시작·종료를 확인한다.

원복은 포털의 예약 설정을 제거한 후 중계기와 SSH 전송을 내린다. 실행기의 기존 승인·계량 기록을 보관한다.
