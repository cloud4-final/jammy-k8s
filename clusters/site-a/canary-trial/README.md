# 격리 canary 시험 (Site A, NodePort 30182)

Envoy Gateway와 Flagger로 승격과 실패 복귀를 시험합니다. 대상은 `portal-web` image를 쓰는 별도 Deployment `portal-web-trial`입니다. 운영 `portal-web`, Service, NodePort 30080/30082/31801/31802는 바꾸지 않습니다. S3는 `portal-trial-s3` stub을 쓰므로 Garage와 운영 key를 읽지 않습니다.

Site A `flux-system` bootstrap 목록에 `canary-sync.yaml`이 포함됩니다. `flux-system` 디렉터리는 운영자가 apply합니다.

## 시작 전 확인 (읽기 전용, Site A)

```sh
kubectl get svc -A | grep -c 30182                      # 0
kubectl get node -l jammy.io/role=app                   # 3대 Ready (Envoy hard spread)
kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}'   # v1.6.3
kubectl get crd | grep -c gateway.envoyproxy.io         # 0
kubectl -n jammy get secret ghcr-pull
```

추가 requests: Envoy 3개, Envoy Gateway 2개(각 100m, 256Mi), Flagger, loadtester, 시험 Pod.

## 시작

Site A bootstrap 또는 복구 시 `main`을 받아 아래처럼 적용합니다. `Canary`가 `Initialized`가 되면 준비가 끝난 것입니다.

```sh
kubectl apply -k clusters/site-a/flux-system
kubectl -n jammy get canary portal-web-trial -w
```

30182 요청의 계정은 `accounts.sops.yaml`에 있습니다. 30182는 평문 HTTP입니다. 이 계정은 시험 전용이고 가짜 데이터만 보여 주므로, 내부망에서만 쓰고 다른 곳에 같은 비밀번호를 쓰지 않습니다.

## 시험

Git이 기준이므로 `portal-web-trial.yaml`을 PR로 바꿉니다. `kubectl`로 바꾸면 Flux가 되돌립니다.

| 시험 | 변경 | 기대 |
| --- | --- | --- |
| 정상 승격 | `jammy.io/trial-revision` 올리기 | 비중 20, 40, 60 뒤 `Succeeded`, 30182 실패 0 |
| 실패 복귀 | `S3_BUCKET`을 `broken`으로 | `Failed`, route primary 100 / canary 0, 시험 Pod 0, 30182 실패 0 |

실패 뒤에는 `S3_BUCKET`을 `trial`로 되돌리고 `trial-revision`도 올립니다. 직전 승격본과 같은 template으로만 되돌리면 새 분석이 열리지 않고 `Failed`가 남을 수 있습니다.

## 제거

영구 제거 시 다음 bootstrap에서 다시 생성되지 않도록 먼저 `flux-system/kustomization.yaml`의 `canary-sync.yaml` 항목을 제거합니다.

1. `flux suspend kustomization canary-trial canary-controllers canary-crds`
2. `kubectl delete -k clusters/site-a/canary-trial` (`Canary`, primary, route, Gateway, Envoy가 함께 지워집니다)
3. `kubectl delete -f clusters/site-a/flux-system/canary-sync.yaml`. `prune: false`이므로 controller, namespace, CRD는 남습니다. 필요하면 손으로 지웁니다.

## 이 시험이 다루지 않는 것

- `ingest` canary, JetStream 대기와 미ACK, 최소 표본, 지표 누락 시 승격 보류, 수동 승인
- 운영 `portal-web`의 전환(30082, `ssh-login`)
- Flagger chart 기본 `ClusterRole`은 cluster 전체의 Secret을 읽고 씁니다. 운영 workload에 `Canary`를 붙이기 전에 RBAC를 좁힙니다.
