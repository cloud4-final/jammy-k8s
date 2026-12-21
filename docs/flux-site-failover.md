# Flux가 관리하는 `jammy-platform`의 거점 전환·복귀

A와 B의 `jammy-platform`은 Flux가 관리합니다. 전환 스크립트가 `kubectl scale`로 바꾼 replicas는 다음 Helm upgrade에서 Git 값으로 돌아갑니다. **scale 하기 전에 해당 거점의 Flux를 정지합니다.**

## 안 했을 때

- `driftDetection: warn`이라 scale 직후와 주기 조정에서는 유지됩니다(`DriftDetected` 경고만 남음).
- 그 상태에서 값이나 chart commit이 main에 들어오면 upgrade가 돌아 replicas가 Git 값이 됩니다.
  - B 인수 중: dispatcher·processor·archiver-b가 0이 되어 처리가 멈춥니다.
  - A 복귀 중: A 앱이 너무 일찍 켜져 writer가 둘이 될 수 있습니다.
- HelmRelease만 정지하면 안 됩니다. Kustomization이 Git의 `suspend: false`로 되돌립니다.
- Kustomization만 정지하면 Git 변경은 막히지만 HelmRelease의 조정은 계속됩니다. 둘 다 정지합니다.

## 순서

| 시점 | 거점 | 할 일 |
| --- | --- | --- |
| `b2-promote.sh` 실행 전 (늦어도 5 B 앱 전) | B | main 병합 중단 알림, 정지, 확인 |
| `b2-promote.sh` 0~7, B 운영 기간 | B | 정지 유지 |
| A에 다시 접속할 수 있는 즉시, 늦어도 `a-failback.sh rejoin` 전 | A | 정지, 확인 |
| `a-failback.sh rejoin`, `switchover` | A, B | 정지 유지 |
| `switchover` 완료 후 | A, B | 재개 전 확인, 재개, 재개 뒤 확인, 병합 중단 해제 |

`b2-promote.sh`를 5 B 앱 전에 중단하고 인수를 취소하면 B를 바로 재개합니다.

**정지한 때부터 두 거점을 재개할 때까지 jammy-k8s main에 병합하지 않습니다.** A는 전원이 돌아오면 정지하기 전까지 Flux가 동작합니다. [A 접속 직후 확인](#a-접속-직후-확인)을 따릅니다.

## 접속

각 거점의 control plane에서 실행합니다. 노드에 `flux` CLI가 없으므로 `kubectl`을 씁니다.

```sh
ssh cp-main   # Site A
ssh cp-b2     # Site B. A가 죽어도 ProxyJump host 경유로 접속됩니다
```

접속한 노드에서 먼저 정의합니다.

```sh
k() { sudo k3s kubectl "$@"; }
KS='-n flux-system kustomization.kustomize.toolkit.fluxcd.io'
HR='-n jammy helmrelease.helm.toolkit.fluxcd.io'
sus() { # true|false. Kustomization 먼저, HelmRelease 나중
  k -n flux-system patch kustomization.kustomize.toolkit.fluxcd.io jammy-platform --type=merge -p "{\"spec\":{\"suspend\":$1}}" &&
  k -n jammy patch helmrelease.helm.toolkit.fluxcd.io jammy-platform --type=merge -p "{\"spec\":{\"suspend\":$1}}"
}
```

명령만 미리 확인할 때는 각 `patch`에 `--dry-run=server`를 붙입니다.

## 정지

```sh
sus true
```

정지 확인:

```sh
k -n flux-system get kustomization.kustomize.toolkit.fluxcd.io jammy-platform -o jsonpath='{.spec.suspend}{"\n"}'
k -n jammy get helmrelease.helm.toolkit.fluxcd.io jammy-platform -o jsonpath='{.spec.suspend} {.status.conditions[?(@.type=="Reconciling")].status}{"\n"}'
```

통과 기준: 첫 줄 `true`, 둘째 줄 `true`만 출력(뒤에 `True`가 없음). `True`가 있으면 진행 중인 upgrade가 끝날 때까지 기다리고 replicas를 다시 확인합니다.

Site A에서는 [descheduler](#site-a-descheduler-정지재개)도 같이 정지합니다.

## A 접속 직후 확인

장애 전에 main에 들어갔지만 A에 아직 적용되지 않은 commit이 있으면, A가 켜진 직후 정지하기 전에 upgrade가 돌 수 있습니다. 정지한 다음 바로 최신 Helm revision의 시각과 앱 개수를 확인합니다.

```sh
k -n jammy get secret -l owner=helm,name=jammy-platform --sort-by=.metadata.creationTimestamp -o custom-columns=REV:.metadata.labels.version,STATUS:.metadata.labels.status,CREATED:.metadata.creationTimestamp | tail -n 3
k -n jammy get deploy -o custom-columns=N:.metadata.name,R:.spec.replicas
```

`CREATED`(UTC)가 A 장애 시각보다 뒤인 revision이 있으면 upgrade가 돈 것이므로 `rejoin` 전에 다음을 봅니다.

- 앱 개수를 아래 표와 대조합니다. `rejoin`은 이때의 개수를 원래 값으로 기록합니다.
- 그 upgrade에 migration이 있었는지 확인합니다. `rejoin`은 db-main을 db-b2의 복제본으로 되돌리므로, A에만 적용된 schema 변경은 사라지고 새 image는 남습니다.

```sh
k -n jammy get jobs
k -n jammy get deploy -o custom-columns=N:.metadata.name,IMAGE:.spec.template.spec.containers[0].image
```

## 재개 전 확인

재개해도 Git 변경이 없으면 upgrade가 없어 바꾼 replicas가 그대로 남습니다. 먼저 평시 값으로 돌려 놓습니다.

```sh
k -n jammy get deploy -o custom-columns=N:.metadata.name,R:.spec.replicas
```

| Deployment (`jammy-platform-` 생략) | A | B |
| --- | --- | --- |
| dispatcher | 3 | 0 |
| processor | 4 | 0 |
| archiver-a1, archiver-a2 | 1 | - |
| archiver-b | - | 0 |
| ingest-a1, ingest-a2 | 2 | - |
| ingest-b | - | 1 |
| instruction-api | 3 | 1 |
| operator-dashboard | 2 | 1 |
| portal-publisher | 3 | 0 |
| portal-web | 3 | - |

2026-12-19 운영 값입니다. 이후 Git에서 replicas를 바꿨다면 그 값이 기준입니다. A는 `a-failback.sh`가 남긴 `a-replicas` 기록과도 대조합니다. 정지 기간에 main에 들어간 변경이 있으면 재개 즉시 upgrade가 돌고 migration hook이 실행될 수 있으므로 먼저 내용을 확인합니다.

## 재개

```sh
sus false
k -n flux-system annotate kustomization.kustomize.toolkit.fluxcd.io jammy-platform reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite
k -n jammy annotate helmrelease.helm.toolkit.fluxcd.io jammy-platform reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite
```

## 재개 뒤 확인

```sh
for r in "$KS" "$HR"; do k get $r jammy-platform -o jsonpath='{.spec.suspend} {.status.conditions[?(@.type=="Ready")].status}{"\n"}'; done
k -n jammy get deploy
```

통과 기준: 두 줄 모두 `false True`, Deployment 개수가 위 표와 같고, 개수가 1 이상인 앱은 전부 Ready입니다. 평시 0인 B 앱(dispatcher, processor, archiver-b, portal-publisher)은 `0/0`이 정상입니다. `for` 줄은 bash에서 실행합니다.

## Site A descheduler 정지·재개

Site A에는 `kube-system/descheduler` CronJob이 2분마다 돌며 `instruction-api`, `operator-dashboard`, `portal-publisher`, `portal-web`, `processor`, `nats-exporter`, `postgres-exporter` 중 한 노드에 쏠린 Pod를 축출하고, 선호 노드(`app-a1`·`app-a2`)를 벗어난 `archiver-a1`·`archiver-a2`를 선호 노드로 돌려보냅니다(실행당 최대 4개, PDB 준수). 정지할 때:

- DR 전환·복귀: A 정지 단계에서 `jammy-platform`과 함께 정지하고, 두 거점을 재개할 때 같이 재개합니다.
- 부하 시험, 노드가 Ready·NotReady를 반복할 때.

각 Job은 시작할 때 Site A JetStream의 `raw-a1`·`raw-a2`에서 processor consumer의 `num_pending`과 `num_ack_pending`을 확인합니다. 각 스트림에서 60초 이내 지표가 있고 대기 0건·미ACK 1건 이하일 때 processor가 교체 대상에 들어갑니다. 상한을 넘거나 지표를 읽지 못하면 그 회차에는 processor만 제외되고, 다른 워크로드 재분산은 계속됩니다. 상한은 `clusters/site-a/descheduler/helmrelease.yaml`에 있습니다. 새 CronJob이나 processor 롤아웃 없이 기존 Job의 정책을 선택합니다.

Job 로그에서 `Processor eviction skipped` 또는 `Processor eviction eligible`을 노드 복귀 시각·큐 지표와 대조합니다. 적체 중에는 processor 교체 0건, 해소 뒤에는 processor 재분산과 Ready 3개 이상을 확인합니다. 원복은 변경 커밋을 되돌려 Flux에 반영합니다. 이전 Job이 실행 중이면 완료 뒤 다음 Job의 설정을 확인합니다.

Kustomization, HelmRelease, CronJob 순서로 정지합니다. CronJob만 정지하면 다음 Helm upgrade에서 Git 값(`suspend: false`)으로 돌아갑니다.

```sh
dsus() { # true|false
  k -n flux-system patch kustomization.kustomize.toolkit.fluxcd.io descheduler --type=merge -p "{\"spec\":{\"suspend\":$1}}" &&
  k -n kube-system patch helmrelease.helm.toolkit.fluxcd.io descheduler --type=merge -p "{\"spec\":{\"suspend\":$1}}" &&
  k -n kube-system patch cronjob descheduler --type=merge -p "{\"spec\":{\"suspend\":$1}}"
}
dsus true
k -n kube-system get cronjob descheduler -o jsonpath='{.spec.suspend}{"\n"}'
k -n kube-system get jobs | grep descheduler
```

통과 기준: `true`, 실행 중(`Running`)인 descheduler Job 없음. 실행 중이면 끝날 때까지 기다립니다(최대 90초).

재개는 `dsus false`입니다. 재개 직후 첫 실행에서 쏠려 있던 Pod가 축출됩니다.

완전히 제거할 때는 `k -n flux-system delete kustomization.kustomize.toolkit.fluxcd.io descheduler`입니다. `prune: true`라 HelmRelease, HelmRepository, CronJob이 같이 지워집니다. 이 경우 `clusters/site-a/flux-system/kustomization.yaml`의 `descheduler-sync.yaml`도 Git에서 빼야 다음 bootstrap 반영 때 다시 생기지 않습니다.
