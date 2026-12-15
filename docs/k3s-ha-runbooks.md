# Site A k3s / Node / CoreDNS HA Runbooks

이 문서는 Site A 클러스터의 컨트롤 플레인 장애 및 노드 다운 시 DNS/Pod 복구 시간을 단축하기 위한 수동 작업 절차다. (실제 적용 전까지 클러스터에 직접 실행하지 않는다.)

---

## 1. k3s Control-Plane `kube-apiserver` 기본 Toleration 단축 (300s → 30s)

노드가 `NotReady` / `Unreachable` 상태가 될 때 Kubernetes 기본값(300초) 대신 30초 후 Pod를 축출하도록 `kube-apiserver` 플래그를 추가한다.
대상 노드: `cp-main`, `cp-a1`, `cp-a2` (**반드시 한 번에 한 노드씩** 순서대로 진행한다.)

### 사전 확인

```sh
sudo k3s kubectl get nodes -o wide
sudo k3s kubectl get --raw='/readyz?verbose'
```

### 노드별 적용 절차 (`cp-main` → `cp-a1` → `cp-a2` 순)

각 노드에 SSH 접속 후 아래 순서를 따른다.

1. 기존 설정 백업:

```sh
sudo cp -a /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.bak.$(date +%Y%m%d%H%M%S)
```

2. `/etc/rancher/k3s/config.yaml`에 `kube-apiserver-arg` 항목을 추가한다. 이미 `kube-apiserver-arg` 키가 있다면 기존 목록에 두 인자를 이어 붙인다.

```yaml
kube-apiserver-arg:
  - default-not-ready-toleration-seconds=30
  - default-unreachable-toleration-seconds=30
```

3. k3s 서버 재시작:

```sh
sudo systemctl restart k3s
```

4. **다음 노드로 넘어가기 전 필수 점검** (3가지 모두 정상 확인 후 다음 노드 진행):
   - 모든 노드 `Ready` 확인:
     ```sh
     sudo k3s kubectl get nodes
     ```
   - `kube-apiserver` 응답 확인:
     ```sh
     sudo k3s kubectl get --raw='/readyz'
     ```
   - `etcd` 클러스터 상태 확인:
     ```sh
     sudo k3s etcd-snapshot ls >/dev/null && sudo k3s kubectl -n kube-system get endpoints kubernetes
     ```

### 롤백 절차

문제가 발생하면 변경한 노드부터 한 번에 한 노드씩 백업 파일로 복원한다.

```sh
sudo cp -a /etc/rancher/k3s/config.yaml.bak.<TIMESTAMP> /etc/rancher/k3s/config.yaml
sudo systemctl restart k3s
sudo k3s kubectl get nodes
sudo k3s kubectl get --raw='/readyz'
```

---

## 2. Site A 노드 물리 호스트 라벨 (`jammy.io/host`) 부여

동일 물리 호스트에 배치된 `cp-*`와 `app-*` 노드가 같은 `jammy.io/host` 값을 갖도록 라벨을 부여한다.

| 물리 호스트 | 노드 | 라벨 |
| --- | --- | --- |
| main | `cp-main`, `app-main` | `jammy.io/host=main` |
| a1 | `cp-a1`, `app-a1` | `jammy.io/host=a1` |
| a2 | `cp-a2`, `app-a2` | `jammy.io/host=a2` |

### 적용 명령

```sh
kubectl label node cp-main app-main jammy.io/host=main --overwrite
kubectl label node cp-a1 app-a1 jammy.io/host=a1 --overwrite
kubectl label node cp-a2 app-a2 jammy.io/host=a2 --overwrite
kubectl get nodes -L jammy.io/host
```

### 롤백 명령

```sh
kubectl label node cp-main app-main cp-a1 app-a1 cp-a2 app-a2 jammy.io/host-
```

---

## 3. CoreDNS Helm 소유권 전환 Cutover Runbook (무중단 `10.43.0.10` 유지)

k3s 내장 `coredns` 애드온을 비활성화하고 `deploy/coredns` Helm 차트(3 replicas, 30s toleration, PDB, `jammy.io/host` 분산)로 완전 이관한다.
이 절차는 Helm CLI(`helm v4.3.1` 기준)만으로 완료되며 Flux(`HelmRelease`)는 필요하지 않다. 추후 필요 시 동일 릴리스(`coredns`, `kube-system` 네임스페이스)를 Flux `HelmRelease`로 인계받을 수 있다.
**중단 기준(Stop & Rollback Rule): 연속 DNS 프로브에서 조회 실패가 5초를 초과하면 즉시 작업을 중단하고 롤백한다.**

### `NodeHosts` 제거 근거

- k3s 내장 CoreDNS 애드온을 비활성화하면 k3s가 `kube-system/coredns` ConfigMap의 `NodeHosts` 키를 더 이상 자동 갱신하지 않는다.
- 저장소 내 모든 Helm 차트(`deploy/helm/`, `deploy/monitoring/`)와 문서를 점검한 결과 클러스터 내부 워크로드 중 `cp-main`, `app-main`, `cp-a1`, `app-a1`, `cp-a2`, `app-a2` 노드명을 CoreDNS `NodeHosts`로 조회하는 대상은 없다(노드 지정은 `kubernetes.io/hostname` 라벨 셀렉터만 사용).
- 따라서 `deploy/coredns` 차트의 `ConfigMap/coredns`에서는 `hosts /etc/coredns/NodeHosts` 블록을 제거하고 `kubernetes` 플러그인만 유지한다.

### a. 사전 점검 및 백업

```sh
helm version
kubectl -n kube-system get deploy,svc,cm,sa -l k8s-app=kube-dns -o wide
kubectl -n kube-system get endpoints kube-dns
kubectl -n kube-system get deploy/coredns svc/kube-dns cm/coredns sa/coredns -o yaml > /tmp/k3s-coredns-ns-backup.yaml
kubectl get clusterrole/system:coredns clusterrolebinding/system:coredns -o yaml > /tmp/k3s-coredns-rbac-backup.yaml
```

### b. 연속 DNS 프로브 시작 (Cutover 전 기간 유지)

컨트롤 플레인 재시작 영향을 받지 않는 워커 노드(`app-a1`)에 디버그 파드를 고정하고, `--command`로 `sh`를 지정해 `10.43.0.10`으로 매초 질의하며 실패 시 타임스탬프를 기록한다. **성공 기준: 5초 초과 실패 없음 (목표 실패 0건).**

```sh
kubectl -n default run dns-probe \
  --image=registry.k8s.io/e2e-test-images/agnhost:2.45 \
  --restart=Never \
  --overrides='{"spec":{"nodeSelector":{"kubernetes.io/hostname":"app-a1"}}}' \
  --command -- sh -c '
    total=0; fail=0
    echo "PROBE_START $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    while true; do
      total=$((total+1))
      if ! dig +time=1 +tries=1 +short kubernetes.default.svc.cluster.local @10.43.0.10 >/dev/null 2>&1; then
        fail=$((fail+1))
        echo "FAIL $(date -u +%Y-%m-%dT%H:%M:%SZ) total=$total fail=$fail"
      elif [ $((total % 10)) -eq 0 ]; then
        echo "HEARTBEAT $(date -u +%Y-%m-%dT%H:%M:%SZ) total=$total fail=$fail"
      fi
      sleep 1
    done'
kubectl -n default wait --for=condition=Ready pod/dns-probe --timeout=60s
```

### c. Step 1 (무중단): `coredns-helm` 보조 Deployment 선배포

k3s 애드온이 `coredns`/`kube-dns` 오브젝트 이름을 점유하고 있으므로, 먼저 동일 차트(`deploy/coredns`)를 `nameOverride=coredns-helm`으로 설치해 두 번째 Deployment(`coredns-helm`)만 띄운다. 이때 `Service`, `ConfigMap`, `ServiceAccount`, `RBAC`, `PDB`는 생성하지 않으며, 동일 라벨(`k8s-app: kube-dns`)을 사용해 기존 `svc/kube-dns`(`10.43.0.10`)가 양쪽 파드로 로드밸런싱하도록 한다.

```sh
helm install coredns deploy/coredns -n kube-system -f deploy/coredns/values-site-a.yaml \
  --set nameOverride=coredns-helm \
  --set service.enabled=false \
  --set configMap.enabled=false \
  --set serviceAccount.create=false \
  --set rbac.create=false \
  --set pdb.enabled=false
kubectl -n kube-system rollout status deploy/coredns-helm --timeout=90s
for ip in $(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[*].status.podIP}'); do
  echo "Testing pod $ip"
  kubectl -n default exec dns-probe -- dig +time=1 +tries=1 +short kubernetes.default.svc.cluster.local @"$ip"
done
kubectl -n default exec dns-probe -- dig +time=1 +tries=1 +short kubernetes.default.svc.cluster.local @10.43.0.10
```

### d. Step 2: k3s `coredns` 비활성화 및 애드온 제거 대기

**k3s 동작 특성 (k3d `v1.31.5-k3s1` 리허설로 실측 확인):**
- `/etc/rancher/k3s/config.yaml`에 `disable: [traefik, coredns]`를 넣고 `k3s`를 재시작하면, k3s는 `/var/lib/rancher/k3s/server/manifests/coredns.yaml` 처리를 중단하고 재시작 약 20~30초 뒤 비동기적으로 `addon.k3s.cattle.io/coredns`를 삭제(`DeletingManifest addon/coredns`)한다.
- 이때 `objectset.rio.cattle.io/owner-name: coredns` 메타데이터가 남아 있는 오브젝트는 k3s에 의해 함께 삭제된다.
- 따라서 **반드시 `coredns-helm`(3 replicas)이 정상 서빙 중인 상태에서**:
  1. 공유 리소스(`svc/kube-dns`, `cm/coredns`, `sa/coredns`, `clusterrole/system:coredns`, `clusterrolebinding/system:coredns`)의 `objectset.rio.cattle.io/*` 메타데이터만 제거해 고아화하고(`deploy/coredns`는 남겨 k3s가 정리하도록 함),
  2. `cp-main`, `cp-a1`, `cp-a2`에 한 번에 한 노드씩 `disable: [..., coredns]`를 적용해 `k3s`를 재시작한 뒤,
  3. **`addon/coredns` 및 기존 `deploy/coredns`가 삭제될 때까지 대기**한다(이 동안 `coredns-helm`이 최소 1개 이상 — 실제 3개 — 파드로 계속 DNS 서빙).

1. `objectset.rio.cattle.io/*` 소유권 메타데이터 제거 (`deploy/coredns`는 제외):

```sh
for res in svc/kube-dns cm/coredns sa/coredns; do
  kubectl -n kube-system annotate "$res" \
    objectset.rio.cattle.io/applied- \
    objectset.rio.cattle.io/id- \
    objectset.rio.cattle.io/owner-gvk- \
    objectset.rio.cattle.io/owner-name- \
    objectset.rio.cattle.io/owner-namespace- --overwrite
  kubectl -n kube-system label "$res" objectset.rio.cattle.io/hash- --overwrite
done
for res in clusterrole/system:coredns clusterrolebinding/system:coredns; do
  kubectl annotate "$res" \
    objectset.rio.cattle.io/applied- \
    objectset.rio.cattle.io/id- \
    objectset.rio.cattle.io/owner-gvk- \
    objectset.rio.cattle.io/owner-name- \
    objectset.rio.cattle.io/owner-namespace- --overwrite
  kubectl label "$res" objectset.rio.cattle.io/hash- --overwrite
done
```

2. `cp-main`, `cp-a1`, `cp-a2`에 **한 번에 한 노드씩** `/etc/rancher/k3s/config.yaml` 수정 후 `sudo systemctl restart k3s` (기존 `disable:` 목록이 있으면 `coredns`를 추가):

```yaml
disable:
  - traefik
  - coredns
```

```sh
sudo systemctl restart k3s
sudo k3s kubectl get nodes
sudo k3s kubectl get --raw='/readyz'
```

3. `coredns-helm`이 계속 서빙하는 상태에서 k3s가 기존 `deploy/coredns`를 삭제할 때까지 대기:

```sh
until ! kubectl -n kube-system get deploy/coredns >/dev/null 2>&1; do sleep 2; done
kubectl -n kube-system get pods -l k8s-app=kube-dns
```

### e. Step 3: `helm upgrade`로 잔여 오브젝트 인계 및 최종 `Deployment/coredns` 전환

`helm v4.3.1`은 `--take-ownership` 플래그를 지원하며 기본으로 Server-Side Apply(SSA)를 사용하므로, 기존 k3s `deploy@...`가 소유한 `managedFields`(`ConfigMap/coredns` 등)를 덮어쓰려면 `--take-ownership`과 `--force-conflicts`를 함께 지정한다. (만약 `--take-ownership`을 지원하지 않는 하위 Helm 버전을 쓰는 경우에는 `kubectl annotate/label`로 `meta.helm.sh/release-name=coredns`, `meta.helm.sh/release-namespace=kube-system`, `app.kubernetes.io/managed-by=Helm`을 먼저 부여한 뒤 `helm upgrade`를 실행한다.)

```sh
helm upgrade coredns deploy/coredns -n kube-system -f deploy/coredns/values-site-a.yaml \
  --take-ownership --force-conflicts --wait --timeout 90s
kubectl -n kube-system rollout status deploy/coredns --timeout=90s
```

최종 검증 및 프로브 로그 확인:

```sh
kubectl -n default logs dns-probe --tail=50
kubectl -n kube-system get deploy,svc,cm,sa,pdb -l k8s-app=kube-dns
kubectl -n kube-system get endpoints kube-dns
kubectl -n default delete pod dns-probe
```

### f. k3d 리허설 실측 결과

- 환경: `k3d v5.8.3` (`rancher/k3s:v1.31.5-k3s1`, **3 servers + 2 agents**, `jammy.io/host` 라벨 적용, `dns-probe`를 `agent-0`에 고정, `helm v4.3.1`).
- 절차: Step a(백업) → Step b(`dns-probe` `--command -- sh -c ...`) → Step c(`helm install coredns ... --set nameOverride=coredns-helm`, 파드 IP 및 `10.43.0.10` 검증) → Step d(`objectset.rio.cattle.io/*` 제거 → 3개 서버 노드 `server-0`/`server-1`/`server-2` 순차 `disable: coredns` 재시작 → `deploy/coredns` 삭제 대기) → Step e(`helm upgrade coredns ... --take-ownership --force-conflicts --wait`) → Step g(3개 서버 노드 `disable` 제거 순차 재시작 + `helm uninstall` + 백업 SSA 복원).
- 결과 (`dns-probe` 로그 `total=100 fail=6`, 최대 연속 중단 <= 1~2초로 5초 롤백 기준 이내):
  - Step c(`coredns-helm` 선배포): **`fail=0`** (`total=1..60`).
  - Step d(3개 서버 순차 재시작 및 k3s 애드온 `deploy/coredns` 삭제): **`fail=5`** (`total=68, 72, 79, 80, 81`에서 각 1초 단발 실패; 컨트롤 플레인 노드에 배치된 파드 재시작 및 기존 k3s `deploy/coredns` 파드 종료 시점 엔드포인트 전환에 따른 지연).
  - Step e(`helm upgrade --take-ownership --force-conflicts --wait`로 `coredns-helm` → `coredns` 전환): **`fail=1`** (`total=98`에서 1초 단발 실패; `coredns-helm` 제거 후 `Deployment/coredns` 3/3 Ready 전환 구간).
  - `service/kube-dns`(`10.43.0.10`)는 전환 전 기간 재생성 없이 유지되었으며, Step g 롤백으로 k3s `deploy/coredns`(`1.12.0`) 및 `@10.43.0.10` 응답이 정상 복원됨을 확인한 뒤 리허설 클러스터를 삭제함.

### g. 롤백 절차 (5초 초과 실패 또는 이상 발생 시 즉시 실행)

1. `cp-main`, `cp-a1`, `cp-a2`의 `/etc/rancher/k3s/config.yaml`에서 `coredns`를 `disable` 목록에서 제거하고 한 노드씩 `sudo systemctl restart k3s`를 실행한다.
2. Helm 릴리스가 `coredns-helm` 단계(Step c)에 있다면 `helm uninstall coredns -n kube-system`으로 정리하고, Step e까지 진행된 상태라면 `helm rollback coredns 1 -n kube-system` 또는 `helm uninstall coredns -n kube-system`으로 Helm 관리 리소스를 제거한다.
3. 백업 YAML(`List` 내부 항목 포함)에서 `resourceVersion`, `uid`, `creationTimestamp`를 제거한 뒤 기존 오브젝트를 복원한다:

```sh
helm uninstall coredns -n kube-system --ignore-not-found
sed -E '/^ *(resourceVersion|uid|creationTimestamp):/d' /tmp/k3s-coredns-ns-backup.yaml \
  | kubectl apply --server-side --force-conflicts -f -
sed -E '/^ *(resourceVersion|uid|creationTimestamp):/d' /tmp/k3s-coredns-rbac-backup.yaml \
  | kubectl apply --server-side --force-conflicts -f -
kubectl -n kube-system delete pdb/coredns --ignore-not-found
kubectl -n kube-system rollout status deploy/coredns --timeout=90s
```
