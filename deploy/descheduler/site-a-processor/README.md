# Site A processor 재분산 후보 관측

[이슈 #79](https://github.com/cloud4-final/jammy-k8s/issues/79)의 첫 변경은 복구 후 분산 위반의 교체 후보를 관측한다. 현재 Site A의 스케줄링 제약과 processor PDB를 사용한다. 12/17에는 main이 복구된 뒤 processor가 A1·A2에 각각 2개씩 남았고, 롤아웃 뒤 세 앱 노드로 분산됐다. [현장 기록](https://teamjammyjammy.atlassian.net/browse/MWGL-3?focusedCommentId=10337)

## 적용 범위

- Descheduler 0.37.0의 배치 위반 검사만 사용한다. 대상은 Site A 컨텍스트의 `jammy` 네임스페이스에 있는 `jammy-platform` processor다. 노드 적합성 검사에서는 `app-main`, `app-a1`, `app-a2`만 허용한다. 운영 Deployment에 존재하는 이름·릴리스·컴포넌트 라벨로 대상 Pod를 선택한다.
- CronJob은 일시정지 상태이며, 실제 후보 조회에도 `--dry-run`과 읽기 전용 ServiceAccount를 사용한다. 상위 차트의 기본 ClusterRole은 사용하지 않는다.
- `nodeFit`을 사용하고 후보는 회차당 최대 한 개로 제한한다. 생성된 지 10분 미만인 Pod는 후보에서 제외한다. 게이트는 Kubernetes API에서 기존 PDB를 직접 대조한다.
- k3d에서 Descheduler 0.37.0 단발 Job은 PDB가 존재하는데도 `PodsWithoutPDB`가 후보를 거부하는 일이 있었다. 해당 필터가 읽는 PDB informer가 실제 단발 Job의 초기 목록 조회 로그에 없었다. 후보 관측에서는 이 옵션을 제외하고 읽기 전용 RBAC를 유지한다. 실제 교체 권한을 부여하기 전에는 PDB 존재·선택자·허용 개수를 확인하는 경로와 보호 장치를 별도로 검증한다. [Descheduler 0.37.0 PDB 필터](https://github.com/kubernetes-sigs/descheduler/blob/v0.37.0/pkg/framework/plugins/defaultevictor/defaultevictor.go#L349)

## 렌더와 읽기 전용 실행

저장소 루트에서 승인된 Site A 컨텍스트를 확인한 뒤 렌더한다. `gate.py`를 ConfigMap으로 만들고 `values-gated.yaml`은 마지막 values 파일로 사용한다. 아래는 로컬 렌더 명령이다.

```sh
target=deploy/descheduler/site-a-processor
helm template site-a-processor-rebalance descheduler \
  --repo https://kubernetes-sigs.github.io/descheduler/ --version 0.37.0 \
  --namespace jammy -f "$target/values.yaml" -f "$target/values-gated.yaml"
kubectl -n jammy create configmap site-a-processor-recovery-gate \
  --from-file=gate.py="$target/gate.py" --dry-run=client -o yaml
```

컨텍스트·리소스·승인 범위를 확인한 뒤 독립 Descheduler 릴리스, 게이트 ConfigMap과 `readonly-rbac.yaml`, `gate-rbac.yaml`을 적용한다. ServiceAccount의 `create pods/eviction` 권한이 `no`인지 확인하고 일시정지된 CronJob에서 후보 조회용 Job을 한 번 만든다. 후보 관측 증거는 Job 로그의 Pod 이름·노드·판정으로 남긴다. Job 전후 processor Pod UID를 비교하고, 종료 시 시험 Job·릴리스·역할을 정리한다.

## 실행 전 게이트

- Site A 앱 노드 세 대가 스케줄 가능하며 모두 5분 이상 Ready여야 한다. processor는 같은 Deployment 세대에서 네 개가 갱신·가용·Ready이고 종료 중인 Pod가 없어야 한다. PDB에는 정확한 processor 선택자, 목표 정상 수 3개, 허용 중단 1개가 있어야 한다.
- processor를 제어하는 HPA 또는 KEDA ScaledObject가 있으면 이번 고정 복제본 검증을 보류한다. Flux가 실제 Deployment의 소유자이면 확인한 HelmRelease 이름과 네임스페이스를 initContainer의 `PROCESSOR_HELMRELEASE`, `PROCESSOR_HELMRELEASE_NAMESPACE`에 함께 지정하고, 그 객체에 한정한 읽기 권한을 검토한다. 게이트는 최신 세대 Ready, 진행 중 조정 없음, 최근 설치된 설정 digest 일치를 확인한다. 저장소의 현재 Site A Flux 매니페스트에서 processor의 HelmRelease는 확인되지 않았다.
- 실제 10분 기준선으로 `PROCESSOR_MAX_QUEUE_PER_STREAM`, `PROCESSOR_MAX_ACK_PENDING_PER_STREAM`을 채운다. 두 raw 스트림 모두의 신선한 큐 표본이 필요하며 최근 10분 두 ingest 입구의 HTTP 비정상 응답 증가를 확인한다. 결측·권한 오류·기준선 미설정은 게이트가 차단한다. HTTP에 도달하지 못한 송신 실패와 계량 정합성은 송신 로그 및 최종 저장에서 따로 판정한다.
- 0.37.0 Helm 차트의 CronJob 템플릿은 `backoffLimit` 값을 노출하지 않는다. 게이트 실패가 현재 CronJob의 짧은 `activeDeadlineSeconds` 안에서 재시도될 수 있다. 실제 교체용 설정에서 Job 재시도 0과 교체 직전 상태 재확인 방법을 확정한다.

## 실제 교체 단계의 완료 기준

세 노드 모두 Ready processor가 한 개 이상이고 최대–최소 차이가 1 이하여야 한다. main·A1·A2 순서로 `0·2·2`에서 한 개를 옮기면 `1·1·2` 또는 `1·2·1`이 정상이다. 대체 Pod가 준비되는 동안 Ready 3개 이상을 유지하고, Deployment revision과 Pod template hash를 보존한다.

노드 Ready부터 분산까지의 시간, 교체 중 수락 실패·p95 지연, JetStream 대기·미ACK, 최종 누락·중복을 대조한다. Ready가 3 미만이거나 대체 Pod Pending이 60초를 넘거나, 큐·입구 실패가 악화되면 다음 교체를 정지한다.

Flux 관리 하의 실제 교체용 릴리스를 긴급 정지할 때는 Descheduler HelmRelease를 먼저 suspend하고 CronJob도 suspend한다. 실행 중 Job의 종료 여부와 이미 수락된 Eviction을 확인하고 Git에도 휴지 상태를 반영한 뒤에만 Flux를 resume한다. 이 변경의 운영 교체 권한과 Flux 매니페스트는 별도 검토 범위다. [Descheduler 배치 위반 검사](https://github.com/kubernetes-sigs/descheduler#removepodsviolatingtopologyspreadconstraint) · [Kubernetes 분산 제약](https://kubernetes.io/docs/concepts/scheduling-eviction/topology-spread-constraints/#known-limitations) · [Flux 일시정지](https://fluxcd.io/flux/components/helm/helmreleases/#suspending-and-resuming)

## 로컬 재현

`python3 -B -m unittest discover -s deploy/descheduler/site-a-processor -v`는 게이트의 정상·실패 조건을 검사한다. Docker가 실행되는 기기에서 `sh deploy/descheduler/site-a-processor/rehearse.sh <새-증거-디렉터리>`로 임시 k3d 클러스터를 만들고, `0·2·2`상태에서 dry-run 후보 1개와 실제 교체 1개를 관찰한다. 이 재현은 실제 재부팅의 Ready 전이·JetStream·트래픽을 모의하지 않는다. 생성 직후부터 알고리즘을 시험할 수 있도록 임시 클러스터의 후보 Pod 최소 나이만 0으로 바꾼다. 운영 게이트의 5분 Ready와 10분 Pod 나이는 별도 시험에서 확인한다.
