# Monitoring Flux 인수와 복구 스크립트

L0 기준선 캡처, L1 Flux 설치, L2 기존 Helm 릴리스 인수, L3 Site A VictoriaMetrics 조회, L4 복구를 실행한다. [운영 런북](../../flux-monitoring.md)의 선행 조건과 시간 제한을 적용한다.

## 실행

Bash, kubectl, Flux v2.10.2, Helm v4.3.2, jq, Python 3와 PyYAML, Git, SOPS, age가 필요하다. API URL과 TLS가 확인된 명시적 kubeconfig를 사용한다. 스크립트는 kubeconfig의 현재 context를 읽으므로 실행 중 context를 변경하지 않는다. API URL을 변경하면 kubeconfig에 지정된 TLS 서버 이름을 유지한다.

```bash
set -euo pipefail
umask 077
site=site-b
: "${cfg:?대상 kubeconfig 파일 필요}"
ctx=$(kubectl --kubeconfig "$cfg" config current-context)
api=$(kubectl --kubeconfig "$cfg" --context "$ctx" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
sha=0cbf28580ee3f73f919f8500764fcb306283ddbe
e=$(mktemp -d)
export AGE_KEY_FILE  # 승인된 키 파일 경로를 지정한 뒤 실행
args=("$site" "$cfg" "$api" "$sha" "$e")
./l0.sh "${args[@]}"
./l1.sh "${args[@]}"
./l2.sh "${args[@]}"
# Site A는 VM_QUERY_BASE를 지정하고 L4 전에 ./l3-vm.sh "${args[@]}" 실행
./l4-revert.sh "${args[@]}"
```

포워딩을 사용하는 경우 추출한 URL 대신 실제 HTTPS 포워딩 URL을 전달한다. 대상 인증서의 SAN이나 kubeconfig의 `tls-server-name`이 연결과 일치해야 한다. L0과 L1은 `AGE_KEY_FILE`이 필요하다. `SOURCE_REPO`가 지정되면 해당 checkout은 위 SHA에 고정한다. 기본 동작은 증적 디렉터리에 기준 저장소를 clone하는 것이다.

L0는 mode 700 증적 디렉터리에 Helm manifest, values, live 객체, Pod 상태를 저장한다. 원본 값이 포함될 수 있는 이 디렉터리는 승인된 위치에 보관한다. 임시 복호화 파일과 렌더 결과는 EXIT trap에서 제거한다. 비교 로그에는 객체 이름과 차이 필드가 표시된다.

## 중단 및 복구

L0 완료 후 실패하면 같은 인자로 L4를 실행한다. L4 시작 표식은 L1 및 L2의 추가 리소스 변경을 막는다. L4는 미생성 객체를 건너뛰고, Flux Pod가 모두 종료된 것을 확인한 뒤 Flux를 제거한다. Helm 상태, 객체 조회와 비교, 저장 manifest 및 values 중 하나라도 복구 조건을 충족하지 못하면 L0 revision으로 rollback한다. 완료 후 같은 인자로 L4를 재실행할 수 있다. 새 실험은 새 증적 디렉터리를 사용한다.

Site A의 L3와 L4 후 조회는 두 vmagent의 scrape target 시계열을 각각 검사한다. 샘플 간격과 조회 구간 양 끝의 공백은 최대 60초이며 각 샘플은 양수여야 한다. 현행 차트의 두 vmagent는 같은 scrape 설정과 remote-write 라벨을 사용하므로, 이 target 라벨만으로 각 샘플을 보낸 vmagent를 식별할 수 없다.

로컬 Site B 재현에서는 `FIXTURE_SHA`를 임시 ciphertext 커밋으로 지정한다. 기준 `GitRepository/flux-system`은 승인 SHA에 고정하고 별도 `GitRepository/rehearsal-fixture`가 실험용 커밋을 고정한다. `FIXTURE_STOP_AFTER_CONTROLLERS=1`은 로컬 fixture에서만 L1을 일시 정지하며, 운영자는 해당 PID를 종료한 뒤 L4를 실행한다.
