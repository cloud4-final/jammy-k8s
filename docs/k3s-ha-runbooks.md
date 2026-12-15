# Site A k3s / Node HA Runbooks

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
     또는 노드 내 `etcdctl`이 있는 경우:
     ```sh
     sudo ETCDCTL_API=3 etcdctl \
       --endpoints=https://127.0.0.1:2379 \
       --cacert=/var/lib/rancher/k3s/server/tls/etcd/server-ca.crt \
       --cert=/var/lib/rancher/k3s/server/tls/etcd/server-client.crt \
       --key=/var/lib/rancher/k3s/server/tls/etcd/server-client.key \
       endpoint health --cluster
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

동일 물리 호스트에 배치된 `cp-*`와 `app-*` 노드가 같은 `jammy.io/host` 값을 갖도록 라벨을 부여한다. `ScheduleAnyway` 분산 제약(`topologyKey: jammy.io/host`)이 호스트 단위로 Pod를 분산 배치하는 데 사용한다.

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
```

### 확인

```sh
kubectl get nodes -L jammy.io/host
```

### 롤백 명령

```sh
kubectl label node cp-main app-main cp-a1 app-a1 cp-a2 app-a2 jammy.io/host-
```

---

## 3. 향후 옵션: k3s 내장 CoreDNS 비활성화 및 Helm 완전 이관

현재는 k3s가 기본 배포하는 `coredns`(1 replica)를 유지한 채 `coredns-extra`(2 replicas, Flux 관리)를 병행 운영하는 방식이다. 추후 k3s 내장 `coredns`를 완전히 끄고 Helm 차트로 일원화할 경우 아래 위험 요소와 리허설 절차를 따른다.

### 주요 위험 요소

1. **`NodeHosts` 자동 관리 중단**: k3s 내장 CoreDNS 애드온은 클러스터 노드 IP/호스트명 매핑을 `kube-system/coredns` ConfigMap의 `NodeHosts` 키로 자동 동기화한다. `--disable=coredns`로 애드온을 끄면 이 동기화가 중단되므로, Helm 차트 쪽에서 노드 호스트 해석 전략(예: 호스트 DNS 위임 또는 별도 `hosts` 플러그인/ExternalDNS 구성)을 대체해야 한다.
2. **애드온 제거 시 DNS 공백(DNS gap)**: k3s에서 `--disable=coredns`를 적용하고 기존 `coredns` 매니페스트(`/var/lib/rancher/k3s/server/manifests/coredns.yaml`)를 제거하면, `kube-dns` Service(`10.43.0.10`), `coredns` ConfigMap, ServiceAccount/ClusterRole까지 함께 정리될 수 있다. Helm 기반 CoreDNS가 `kube-dns` Service와 ConfigMap을 선점 또는 무중단 인계하지 않으면 클러스터 전체 DNS(`10.43.0.10`)가 중단된다.

### k3d 리허설 개요

1. **사전 환경 구성**: k3d로 멀티 노드(예: server 3, agent 3) 클러스터를 생성해 기본 k3s `coredns`가 동작하는 상태를 재현한다.
2. **병행 배포 검증**: `coredns-extra` 또는 신규 Helm CoreDNS를 기존 `kube-dns` Service(`k8s-app: kube-dns`) 엔드포인트에 합류시켜, 파드 내 연속 `nslookup`/`dig` 호출 중 실패가 없는지 확인한다.
3. **소유권 이관 테스트**: `kube-dns` Service, `coredns` ConfigMap(필요 시 `NodeHosts` 정적/대체 설정 포함), RBAC 리소스의 Helm/Flux 관리 이관(`helm.sh/resource-policy: keep` 또는 사전 리소스 채택)을 수행한다.
4. **k3s 애드온 비활성화**: `--disable=coredns` 적용 후 기존 k3s `coredns` Deployment가 제거되는 동안 `10.43.0.10` DNS 질의가 100% 성공하는지 연속 프로브로 검증한다.
5. **장애 복구 테스트**: 컨트롤 플레인 1대 및 워커 1대를 동시 종료한 상태에서 DNS 응답 지속성과 Pod 재스케줄링을 확인한다.
