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

## 3. CoreDNS Flux/Helm 소유권 전환 Cutover Runbook (무중단 `10.43.0.10` 유지)

k3s 내장 `coredns` 애드온을 비활성화하고 `clusters/site-a/coredns/`(Flux 관리, 3 replicas, 30s toleration, PDB, `jammy.io/host` 분산)로 완전 이관한다.
**중단 기준(Stop & Rollback Rule): 연속 DNS 프로브에서 조회 실패가 5초를 초과하면 즉시 작업을 중단하고 롤백한다.**

### `NodeHosts` 제거 근거

- k3s 내장 CoreDNS 애드온을 비활성화하면 k3s가 `kube-system/coredns` ConfigMap의 `NodeHosts` 키를 더 이상 자동 갱신하지 않는다.
- 저장소 내 모든 Helm 차트(`deploy/helm/`, `deploy/monitoring/`)와 문서를 점검한 결과 클러스터 내부 워크로드 중 `cp-main`, `app-main`, `cp-a1`, `app-a1`, `cp-a2`, `app-a2` 노드명을 CoreDNS `NodeHosts`로 조회하는 대상은 없다(노드 지정은 `kubernetes.io/hostname` 라벨 셀렉터만 사용).
- 따라서 Flux 관리 `ConfigMap/coredns`에서는 `hosts /etc/coredns/NodeHosts` 블록을 제거하고 `kubernetes` 플러그인만 유지한다.

### a. 사전 점검 및 백업

```sh
kubectl -n kube-system get deploy,svc,cm,sa -l k8s-app=kube-dns -o wide
kubectl -n kube-system get endpoints kube-dns
kubectl -n kube-system get deploy/coredns svc/kube-dns cm/coredns sa/coredns -o yaml > /tmp/k3s-coredns-ns-backup.yaml
kubectl get clusterrole/system:coredns clusterrolebinding/system:coredns -o yaml > /tmp/k3s-coredns-rbac-backup.yaml
```

### b. 연속 DNS 프로브 시작 (Cutover 전 기간 유지)

디버그 파드에서 `10.43.0.10`으로 매초 질의하며 실패 시 타임스탬프를 기록한다. **성공 기준: 실패 0건 (5초 초과 실패 시 즉시 롤백).**

```sh
kubectl -n default run dns-probe --image=registry.k8s.io/e2e-test-images/agnhost:2.45 --restart=Never -- \
  sh -c 'while true; do if ! dig +time=1 +tries=1 +short kubernetes.default.svc.cluster.local @10.43.0.10 >/dev/null 2>&1; then echo "FAIL $(date -u +%Y-%m-%dT%H:%M:%SZ)"; fi; sleep 1; done'
kubectl -n default wait --for=condition=Ready pod/dns-probe --timeout=60s
```

### c. Step 1 (무중단): `coredns-extra` 임시 Deployment 선배포

Flux `coredns` 리소스를 적용하기 전에, 동일 셀렉터(`k8s-app: kube-dns`)를 가진 임시 `coredns-extra` Deployment를 먼저 띄워 `kube-dns` 엔드포인트에 합류시킨다.

```sh
sed 's/^  name: coredns$/  name: coredns-extra/' clusters/site-a/coredns/deployment.yaml | kubectl apply -f -
kubectl -n kube-system rollout status deploy/coredns-extra --timeout=90s
for ip in $(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[*].status.podIP}'); do
  echo "Testing pod $ip"
  kubectl -n default exec dns-probe -- dig +time=1 +tries=1 +short kubernetes.default.svc.cluster.local @"$ip"
done
kubectl -n default exec dns-probe -- dig +time=1 +tries=1 +short kubernetes.default.svc.cluster.local @10.43.0.10
```

### d. Step 2: k3s `coredns` 비활성화 및 Flux 리소스 소유권 이관

**k3s 동작 특성 (k3d v1.31.5-k3s1 리허설로 실측 확인):**
- `/etc/rancher/k3s/config.yaml`에 `disable: [traefik, coredns]`를 넣고 `k3s`를 재시작하면, k3s는 `/var/lib/rancher/k3s/server/manifests/coredns.yaml` 처리를 중단(또는 `.skip` 처리)하며 이미 배포된 오브젝트를 즉시 자동 삭제하지는 않는다.
- 그러나 k3s `Addon` 컨트롤러가 `objectset.rio.cattle.io/owner-name: coredns` 메타데이터를 통해 소유 리소스(`svc/kube-dns`, `cm/coredns`, `sa/coredns`, `clusterrole/system:coredns`, `clusterrolebinding/system:coredns`)를 추적하므로, `Addon` 삭제/정리 시 `kube-dns` Service(`10.43.0.10`)가 함께 삭제될 위험이 있다.
- 따라서 **반드시 먼저 `objectset.rio.cattle.io/*` 어노테이션과 `objectset.rio.cattle.io/hash` 라벨을 제거**해 해당 리소스를 고아화(orphan)한 뒤 `disable`과 Flux 적용을 진행한다.

1. `objectset.rio.cattle.io/*` 소유권 메타데이터 제거 (`deploy/coredns` 제외):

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

3. Flux `coredns` Kustomization 동기화(또는 서버 사이드 적용으로 `10.43.0.10` Service 및 `coredns` Deployment 채택) 후 임시 `coredns-extra` 제거:

```sh
kubectl apply --server-side --force-conflicts -k clusters/site-a/coredns
kubectl -n kube-system rollout status deploy/coredns --timeout=90s
kubectl -n kube-system delete deploy/coredns-extra
```

4. 최종 검증 및 프로브 로그 확인:

```sh
kubectl -n default logs dns-probe --tail=50
kubectl -n kube-system get deploy,svc,cm,sa,pdb -l k8s-app=kube-dns
kubectl -n kube-system get endpoints kube-dns
kubectl -n default delete pod dns-probe
```

### e. k3d 리허설 실측 결과

- 환경: `k3d v5.8.3` (`rancher/k3s:v1.31.5-k3s1`, 1 server + 2 agents, `jammy.io/host` 라벨 적용).
- 절차: `dns-probe` 연속 질의(0.5s 간격) 상태에서 `coredns-extra`(3 replicas) 선배포 → `objectset.rio.cattle.io/*` 제거 및 `addon/coredns` 삭제 → `disable: [coredns]`로 server 재시작 → `kubectl apply --server-side --force-conflicts -k clusters/site-a/coredns` → `deploy/coredns-extra` 삭제.
- 결과: `kube-dns` ClusterIP(`10.43.0.10`)가 한 번도 삭제되지 않았으며 `dns-probe` 로그 기준 **실패 0건(DNS gap 0s)** 확인 후 리허설 클러스터를 삭제함.

### f. 롤백 절차 (5초 초과 실패 또는 이상 발생 시 즉시 실행)

1. `cp-main`, `cp-a1`, `cp-a2`의 `/etc/rancher/k3s/config.yaml`에서 `coredns`를 `disable` 목록에서 제거하고 한 노드씩 `sudo systemctl restart k3s`를 실행한다.
2. 백업해 둔 기존 오브젝트를 복원한다:

```sh
kubectl apply -f /tmp/k3s-coredns-ns-backup.yaml
kubectl apply -f /tmp/k3s-coredns-rbac-backup.yaml
kubectl -n kube-system delete deploy/coredns-extra --ignore-not-found
kubectl -n kube-system delete pdb/coredns --ignore-not-found
kubectl -n kube-system rollout status deploy/coredns --timeout=90s
```
