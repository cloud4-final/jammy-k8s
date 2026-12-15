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

## 3. CoreDNS 2복제본 유지 Runbook (내장 `Deployment/coredns` + `coredns-autoscaler`)

k3s 내장 `Deployment/coredns` 하나만 유지한 채 `deploy/coredns` 차트(`cluster-proportional-autoscaler`)를 설치해 `replicas: 2`를 지속적으로 유지한다.
내장 `coredns`는 `topologySpreadConstraints` (`kubernetes.io/hostname` `DoNotSchedule`, `topology.kubernetes.io/zone` `ScheduleAnyway`)가 기본 적용되어 있습니다. 따라서 현재 보장되는 기본 범위는 **서로 다른 Kubernetes 노드(VM) 2곳 분산**이며, 같은 물리 장비의 `cp-*`와 `app-*` VM도 서로 다른 노드로 계산됩니다. 물리 본체(`jammy-main`, `jammy-a1`, `jammy-a2`) 기준 분산까지 보장하려면 아래 사전 점검 단계에서 `topology.kubernetes.io/zone` 라벨을 먼저 부여합니다.
k3s 설정 변경이나 재시작이 필요 없으며, k3s가 애드온 매니페스트를 재적용해 `replicas: 1`로 되돌려도 `coredns-autoscaler`(10초 주기)가 즉시 `2`로 복구한다.
**중단 기준(Stop & Rollback Rule): 연속 DNS 프로브에서 조회 실패가 5초를 초과하면 즉시 원복한다.**

> **사전 준비 참고:** `cp-main`에는 `helm`이 설치되어 있지 않을 수 있으므로 로컬/운영 머신(`kubeconfig` 연결)에서 실행한다.

### a. 사전 점검 및 물리 서버 `zone` 라벨 부여

```sh
helm version
kubectl -n kube-system get deploy/coredns svc/kube-dns endpoints/kube-dns -o wide
# 기존 zone 라벨 값을 먼저 기록한다 (--overwrite가 덮어쓰므로 롤백 시 이 값으로 복원)
kubectl get nodes -L topology.kubernetes.io/zone
# 물리 서버 단위 분산을 위해 zone 라벨 부여 (k3s 재시작 시에도 유지됨)
kubectl label node cp-main app-main topology.kubernetes.io/zone=main --overwrite
kubectl label node cp-a1 app-a1 topology.kubernetes.io/zone=a1 --overwrite
kubectl label node cp-a2 app-a2 topology.kubernetes.io/zone=a2 --overwrite
```

### b. 연속 DNS 프로브 시작 (UDP·TCP 기대 IP `10.43.0.1` 검증)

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

### c. 설치: `coredns-autoscaler` 배포 및 물리 본체(`zone`) 분산 확인

```sh
helm install coredns-autoscaler deploy/coredns -n kube-system -f deploy/coredns/values-site-a.yaml --wait
kubectl -n kube-system rollout status deploy/coredns --timeout=60s
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
kubectl get nodes -L topology.kubernetes.io/zone
kubectl -n kube-system get endpoints kube-dns
```

> 두 `coredns` 파드가 서로 다른 `topology.kubernetes.io/zone`(`main` / `a1` / `a2`) 노드에 배치되었는지 확인한다. 만약 같은 물리 본체의 `cp-*`·`app-*`에 함께 뜬 경우 `kubectl -n kube-system rollout restart deploy/coredns`로 재배치한다.

### d. 프로브 확인 및 정리

```sh
kubectl -n default logs dns-probe --tail=30
kubectl -n default delete pod dns-probe
```

### e. k3d 리허설 실측 결과

- **내장 2개 확장 및 분산 (`k3d` 1 server + 2 agents):** `coredns-autoscaler` 설치 후 내장 `Deployment/coredns`가 `2/2`로 확장되어 서로 다른 2개 노드(`server-0`, `agent-1`)에 각 1개씩 배치되고 `kube-dns` 엔드포인트 2개 확인.
- **k3s 리셋(`replicas=1`) 자동 복구:** `kubectl scale deploy/coredns --replicas=1` 실행 15초 내 `2/2`로 자동 복구 및 서로 다른 2노드 분산 확인.
- **원복 중 무중단 DNS 유지 (UDP·TCP):** `helm uninstall coredns-autoscaler` + `scale deploy/coredns --replicas=1` 진행 중에도 `total=9, fail=0` (`udp=10.43.0.1`, `tcp=10.43.0.1`) 확인.

### f. 롤백 절차

```sh
helm uninstall coredns-autoscaler -n kube-system --ignore-not-found --wait
kubectl -n kube-system scale deploy/coredns --replicas=1
kubectl -n kube-system get endpoints kube-dns
```

zone 라벨 롤백 (사전 점검에서 기록한 기존 zone 값이 전부 비어 있었던 경우):

```sh
kubectl label node cp-main app-main cp-a1 app-a1 cp-a2 app-a2 topology.kubernetes.io/zone-
kubectl get nodes -L topology.kubernetes.io/zone
```

기록한 기존 값이 있던 노드는 `-` 대신 `kubectl label node <node> topology.kubernetes.io/zone=<old> --overwrite`로 복원한다. 확인 명령의 `ZONE` 열이 사전 점검 기록과 같아야 한다.
