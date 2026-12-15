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

## 3. CoreDNS 1단계 HA 추가 배포 Runbook (내장 유지 + `coredns-helm` 2 replicas)

k3s 내장 `coredns` 애드온(1 replica)은 그대로 유지하고, `deploy/coredns` Helm 차트로 보조 Deployment(`coredns-helm`, 2 replicas, 30s toleration, PDB, `jammy.io/host` 분산)만 추가한다.
두 Deployment의 selector(`k8s-app: kube-dns` vs `app.kubernetes.io/name: coredns-helm`)는 서로 분리되어 있고, Pod 라벨에만 `k8s-app: kube-dns`를 공유하므로 기존 `svc/kube-dns`(`10.43.0.10`)가 내장 1개 + 추가 2개(총 3개)로 분산 응답한다.
k3s 설정 변경, k3s 재시작, 애드온 삭제가 모두 필요 없으며 원복은 `helm uninstall` 한 번이다.
**중단 기준(Stop & Rollback Rule): 연속 DNS 프로브에서 조회 실패가 5초를 초과하면 즉시 `helm uninstall`로 원복한다.**

> **사전 준비 참고:** `cp-main`에는 `helm`이 설치되어 있지 않을 수 있으므로 로컬/운영 머신(`kubeconfig` 연결)에서 실행하거나 `helm` 바이너리를 준비한다. 또한 k3d 리허설(`v1.31.5-k3s1`)과 라이브 클러스터(`v1.37.2+k3s1`) 간 k3s/CoreDNS 버전 차이가 있으므로, 라이브 설치 전 `cm/coredns`와 `sa/coredns` 존재를 먼저 확인한다.

### a. 사전 점검

```sh
helm version
kubectl -n kube-system get deploy,svc,cm,sa -l k8s-app=kube-dns -o wide
kubectl -n kube-system get endpoints kube-dns
```

### b. 연속 DNS 프로브 시작 (설치·원복·재설치 전 기간 유지)

`dig`는 `SERVFAIL`이나 `NXDOMAIN`에서도 종료 코드가 `0`이므로, 반드시 응답 헤더의 `status: NOERROR`와 실제 기대 IP(`kubernetes.default` ClusterIP `10.43.0.1`)를 **UDP와 TCP(`+tcp`) 모두** 검증한다.

```sh
EXPECTED_IP=$(kubectl -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')
kubectl -n default run dns-probe \
  --image=registry.k8s.io/e2e-test-images/agnhost:2.45 \
  --restart=Never \
  --overrides='{"spec":{"nodeSelector":{"kubernetes.io/hostname":"app-a1"}}}' \
  --command -- sh -c "
    total=0; fail=0
    echo \"PROBE_START \$(date -u +%Y-%m-%dT%H:%M:%SZ)\"
    while true; do
      total=\$((total+1))
      udp=\$(dig +time=1 +tries=1 +noall +comments +answer kubernetes.default.svc.cluster.local @10.43.0.10 2>&1); urc=\$?
      tcp=\$(dig +tcp +time=1 +tries=1 +noall +comments +answer kubernetes.default.svc.cluster.local @10.43.0.10 2>&1); trc=\$?
      uip=\$(echo \"\$udp\" | awk '/IN[[:space:]]+A[[:space:]]/{print \$NF}' | head -n1)
      tip=\$(echo \"\$tcp\" | awk '/IN[[:space:]]+A[[:space:]]/{print \$NF}' | head -n1)
      if [ \$urc -ne 0 ] || [ \$trc -ne 0 ] || ! echo \"\$udp\" | grep -q 'status: NOERROR' || ! echo \"\$tcp\" | grep -q 'status: NOERROR' || [ \"\$uip\" != \"$EXPECTED_IP\" ] || [ \"\$tip\" != \"$EXPECTED_IP\" ]; then
        fail=\$((fail+1))
        echo \"FAIL \$(date -u +%Y-%m-%dT%H:%M:%SZ) total=\$total fail=\$fail uip=\$uip tip=\$tip\"
      elif [ \$((total % 10)) -eq 0 ]; then
        echo \"HEARTBEAT \$(date -u +%Y-%m-%dT%H:%M:%SZ) total=\$total fail=\$fail udp=\$uip tcp=\$tip\"
      fi
      sleep 1
    done"
kubectl -n default wait --for=condition=Ready pod/dns-probe --timeout=60s
```

### c. 설치: `coredns-helm` 2 replicas 배포 및 엔드포인트 확인

```sh
helm install coredns-extra deploy/coredns -n kube-system -f deploy/coredns/values-site-a.yaml --wait
kubectl -n kube-system rollout status deploy/coredns-helm --timeout=90s
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
kubectl -n kube-system get endpoints kube-dns
for ip in $(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[*].status.podIP}'); do
  echo "Testing pod $ip"
  kubectl -n default exec dns-probe -- dig +time=1 +tries=1 +noall +comments +answer kubernetes.default.svc.cluster.local @"$ip"
done
```

### d. 원복(`helm uninstall`) 및 재설치 중 `kube-dns` 엔드포인트 유지 확인

원복 시 `coredns-helm` 파드 2개가 제거되더라도 내장 `coredns` 파드 1개가 `kube-dns` 엔드포인트에 항상 1개 이상 남는지 확인한다.

```sh
helm uninstall coredns-extra -n kube-system --wait
kubectl -n kube-system get endpoints kube-dns
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
```

### e. 프로브 결과 확인 및 정리

```sh
kubectl -n default logs dns-probe --tail=50
kubectl -n kube-system get deploy,pdb -l k8s-app=kube-dns
kubectl -n kube-system get endpoints kube-dns
kubectl -n default delete pod dns-probe
```

### f. k3d 리허설 실측 결과

- **소유권 분리 검증 (`k3d` 1 server + 3 agents):**
  - `Deployment/coredns` (`selector: k8s-app=kube-dns`) → `ReplicaSet/coredns-ccb96694c` (`1/1`)
  - `Deployment/coredns-helm` (`selector: app.kubernetes.io/name=coredns-helm`) → `ReplicaSet/coredns-helm-848b47f569` (`2/2`)
  - `ownerReferences`와 `pod-template-hash`가 각각 분리되어 두 Deployment가 서로의 Pod를 건드리지 않고 각자 `1`개, `2`개씩만 관리하며 `kube-dns` 엔드포인트 3개 유지 확인.
- **UDP·TCP 기대 IP(`10.43.0.1`) 검증 및 `helm uninstall` 중 무중단 유지:**
  - `coredns-extra` 설치 상태부터 `helm uninstall coredns-extra --wait` 완료 후까지 매초 UDP·TCP 질의 결과 `total=11, fail=0` (`udp=10.43.0.1`, `tcp=10.43.0.1`), 제거 후에도 `Deployment/coredns` `1/1` 및 `kube-dns` 엔드포인트 `10.42.1.2:53` 정상 유지 확인.
- **내장 호스트(`server-0`) 장애 시 연속 응답 검증 (`k3d` 3 servers + 1 agent):**
  - `server-0` `docker stop` 시 `coredns-helm` 2개 엔드포인트 유지, 전환 순간 1초 단발 타임아웃(`total=52, rc=9`) 외 연속 응답(`total=120, fail=1`) 확인.

### g. 롤백 절차 (5초 초과 실패 또는 이상 발생 시 즉시 실행)

```sh
helm uninstall coredns-extra -n kube-system --ignore-not-found --wait
kubectl -n kube-system get endpoints kube-dns
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
```
