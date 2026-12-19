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

**정지한 때부터 두 거점을 재개할 때까지 jammy-k8s main에 병합하지 않습니다.** A는 전원이 돌아오면 정지 전의 Flux가 먼저 동작합니다.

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
for r in "$KS" "$HR"; do k $r get jammy-platform -o jsonpath='{.spec.suspend} {.status.conditions[?(@.type=="Ready")].status}{"\n"}'; done
k -n jammy get deploy
```

통과 기준: 두 줄 모두 `false True`, Deployment 개수가 위 표와 같고 전부 Ready입니다. `for` 줄은 bash에서 실행합니다.
