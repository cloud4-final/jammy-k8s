# A 운영자 포털 정산 계보 연결

운영자 포털에서만 접근할 수 있는 ClusterIP 서비스다. Relay는 TLS 요청을 실제 OpenMetadata의 비공개 Unix 소켓에 전달한다. OpenMetadata 인증은 정산 전용 읽기 계정만 허용한다. MCP에서는 정산 입력 ID의 원본 봉인을 확인하는 `get_entity_lineage`만 허용한다.

## 활성화 전 확인

1. iMac의 사용자 LaunchAgent `local.jammy.operator-lineage-transport`에서 [전송 스크립트](run-settlement-lineage-tunnel.sh)를 `RunAtLoad`와 `KeepAlive`로 실행한다. 승인된 `cp-a1` SSH 설정을 사용한다. 스크립트는 원격 `0700` 디렉터리 안의 소켓에 OpenMetadata 루프백 `127.0.0.1:8585`를 연결한다. 새 배포 후 LaunchAgent의 재시작과 소켓 재연결을 확인한다.
2. 서비스 이름 `jammy-settlement-lineage-relay.jammy.svc.cluster.local`의 TLS 인증서를 `jammy-settlement-lineage-relay-tls` Secret에 둔다. 운영자 포털에는 `password` 키와 기존 신뢰 루트 묶음에 relay 루트를 추가한 `ca-bundle.pem` 키를 가진 별도 Secret을 사용한다. 원문 비밀은 저장소에 넣지 않는다.
3. Relay Pod의 TLS 준비 상태와 비공개 Unix 소켓을 확인한다. 운영자 포털 지원 이미지가 배포된 뒤 차트의 `operator-dashboard.settlementLineageSecretName`에 포털용 Secret을 지정한다. `DASHBOARD_OPENMETADATA_ORIGIN`에는 위 서비스의 HTTPS 주소와 포트 `8443`을, `DASHBOARD_OPENMETADATA_EMAIL`에는 읽기 계정을 지정한다.
4. 쿠키 없는 요청은 401, 운영자 로그인 후 기존 정산 ID는 원본 봉인 확인, 다른 네임스페이스에서 relay 접근은 실패해야 한다. 인수·지시·정산 쓰기 권한에 변화가 없는지도 확인한다.

원복 시 Relay의 `replicas`를 0으로 돌리고 포털의 OpenMetadata 설정을 제거한다. 기존 운영자 콘솔과 카탈로그의 별도 읽기 경로는 계속 사용한다.
