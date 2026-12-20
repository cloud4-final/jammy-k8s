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

k3s 등록용 추가 라벨의 기준은 [Site A 노드별 설정](../deploy/k3s/node-labels/site-a/)과 [Site B 노드별 설정](../deploy/k3s/node-labels/site-b/)이다. 노드 이름과 같은 파일을 해당 노드의 `/etc/rancher/k3s/config.yaml.d/90-jammy-node-labels.yaml`에 설치한다. `node-label+`는 `config.yaml`의 기존 `node-label` 뒤에 추가한다. 새 노드를 등록하기 전에 파일을 설치한다. 기존 노드의 즉시 라벨 변경은 아래 현장 명령을 사용한다.

동일 물리 호스트에 배치된 `cp-*`와 `app-*` 노드가 같은 `jammy.io/host` 값을 갖도록 라벨을 부여한다.

| 물리 호스트 | 노드 | 라벨 |
| --- | --- | --- |
| main | `cp-main`, `app-main` | `jammy.io/host=main` |
| a1 | `cp-a1`, `app-a1` | `jammy.io/host=a1` |
| a2 | `cp-a2`, `app-a2` | `jammy.io/host=a2` |

### 적용 명령

```sh
kubectl get nodes -L jammy.io/host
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

## 3. 내장 CoreDNS를 자체 관리 CoreDNS(`deploy/coredns`)로 교체

k3s 내장 `Deployment/coredns`(replicas 1)를 `deploy/coredns` 차트의 `Deployment/coredns-ha`(3 replicas, 물리 호스트 단위 강제 분산)로 교체한다. 기존 `Service/kube-dns`(`10.43.0.10`, selector `k8s-app=kube-dns`)는 그대로 쓴다. 차트는 파드 템플릿에만 `k8s-app=kube-dns`를 붙이고 Deployment selector는 `app.kubernetes.io/name=coredns-ha`만 쓰므로 내장 CoreDNS와 selector가 겹치지 않는다.

> 아래 절차는 k3d(arm64) 리허설만 했다(§3i). 실클러스터에는 적용하지 않았다.

**1단계만으로도 HA 목표는 달성된다.** §3b(내장 옆에 `coredns-ha` 설치, 둘 다 서비스)까지만 해도 DNS 파드가 물리 호스트 3곳에 분산된다. §3c·§3d(`.skip` 배치와 내장 삭제)는 선택 사항이다. 여기서 멈추면 `.skip`, 삭제, 관련 롤백이 모두 필요 없다.

**분산 보장 범위**
- 분산 제약은 `coredns-ha` 파드만 센다(`labelSelector app.kubernetes.io/name=coredns-ha` + `matchLabelKeys: pod-template-hash`). 내장 파드는 세지 않는다. `k8s-app=kube-dns`로 함께 세면 내장이 있는 호스트 때문에 `coredns-ha` 3개가 2개 호스트에 몰릴 수 있고, 내장을 지운 뒤에도 그대로 남으므로 적용하지 않았다.
- `kubernetes.io/hostname` 분산은 **노드** 분산이다. 한 물리 호스트의 `cp-*`와 `app-*` VM은 서로 다른 노드 2개로 센다.
- **물리 호스트** 분산은 차트의 `jammy.io/host` `DoNotSchedule` 제약만 보장하며, 모든 노드에 라벨이 있는 동안에만 성립한다.
- 내장 CoreDNS의 `topology.kubernetes.io/zone` 분산은 `ScheduleAnyway`라 선호일 뿐 보장이 아니다.
- 스케줄 시점의 제약이므로 장애·재시작 뒤에는 §3e의 판정 기준으로 다시 확인한다.

**원리**
- 서버의 `/var/lib/rancher/k3s/server/manifests/coredns.yaml.skip` 파일이 있으면 그 서버의 k3s는 `coredns.yaml`을 apply하지 않는다. 파일 목록은 15초마다 다시 읽으므로 **k3s 재시작이 필요 없고 `config.yaml`도 바꾸지 않는다.**
- 객체는 삭제되지 않는다. `Service/kube-dns`는 k3s 소유 그대로 남으므로 다시 만들거나 ownership을 고칠 일이 없다.
- `ConfigMap/coredns`의 `NodeHosts`는 k3s가 계속 갱신하고, `coredns-ha`는 이 key를 mount한다. 노드 추가·IP 변경 때 `helm upgrade`가 필요 없다.
- **`disable: [coredns]`는 쓰지 않는다.** k3s가 `Service/kube-dns`까지 삭제해 DNS 전체가 끊긴다(리허설 대조군: 124초 실패, 수동 복구).
- **중단 기준: 어느 프로브(UDP 또는 TCP)에서 `FAIL`이 3회 연속이면 즉시 해당 단계를 롤백한다.**

### 사전 준비

- 클러스터: k3s `v1.37.2+k3s1` 이상. 운영 머신: `helm` v3.x 이상, `kubectl`, 이 저장소 체크아웃. `cp-main`에는 `helm`이 없으므로 `cp-main`에서 실행하지 않는다.
- kubeconfig 확보 (내용을 화면에 출력하거나 저장소·채팅·로그에 남기지 않는다):
  1. `cp-main`의 `/etc/rancher/k3s/k3s.yaml`(root 소유)을 `scp`/`rsync` 등 SSH 보안 채널로 운영 머신의 `~/.kube/jammy-site-a.yaml`로 복사한다 (`sudo` 필요 시 `cp-main`에서 임시 읽기 가능 사본을 만들고 전송 직후 삭제한다).
  2. 복사본의 `server:` 값 `https://127.0.0.1:6443`를 `https://<cp-main 주소>:6443`로 편집한다.
  3. `chmod 600 ~/.kube/jammy-site-a.yaml` 후 `export KUBECONFIG=~/.kube/jammy-site-a.yaml`.
  4. `kubectl get nodes`로 6개 노드(`cp-main`, `cp-a1`, `cp-a2`, `app-main`, `app-a1`, `app-a2`)를 확인한다.
- 노드 라벨 `jammy.io/host`(§2)가 6개 노드 모두에 있어야 한다. 없으면 `DoNotSchedule` 때문에 `coredns-ha` 파드가 `Pending`이다.
- 서버 3대(`cp-a1`, `cp-a2`, `cp-main`)의 SSH와 `sudo` 권한. 각 서버에 `/var/lib/rancher/k3s/server/manifests/coredns.yaml`이 있어야 한다.
- 서버의 `/etc/rancher/k3s/config.yaml` `disable:` 목록에 `coredns`가 없어야 한다.

### a. 사전 점검, 백업, 연속 DNS 프로브 시작

```sh
kubectl get nodes -L jammy.io/host
kubectl get --raw='/readyz'
kubectl -n kube-system get deploy/coredns svc/kube-dns endpoints/kube-dns -o wide
```

live 객체를 저장소 밖의 원하는 위치에 백업한다(`BACKUP_DIR`은 작업자가 정한다). `coredns-custom`은 없을 수 있으며 그러면 파일이 비어 있다.

```sh
BACKUP_DIR=$HOME/coredns-backup-$(date +%Y%m%d%H%M%S); mkdir -p "$BACKUP_DIR"
kubectl -n kube-system get svc kube-dns -o yaml > "$BACKUP_DIR/service-kube-dns.yaml"
kubectl -n kube-system get cm coredns -o yaml > "$BACKUP_DIR/configmap-coredns.yaml"
kubectl -n kube-system get cm coredns-custom -o yaml --ignore-not-found > "$BACKUP_DIR/configmap-coredns-custom.yaml"
ls -l "$BACKUP_DIR"
```

live `Corefile`이 차트와 다른지 확인한다. 다르면(k3s 버전 차이, 수동 수정) 차트를 먼저 맞춘다.

```sh
diff <(kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | grep -v '^#') \
  <(helm template coredns deploy/coredns -n kube-system --show-only templates/configmap.yaml | sed -n '/Corefile: |/,$p' | sed '1d;s/^    //')
```

프로브는 `docs/coredns-probe.sh`를 쓴다. 서로 다른 두 노드에서 실행하며(`app-a1`, `app-a2`. `coredns-ha` 파드는 `cp-*`·`app-*` 어느 노드에도 뜰 수 있으므로 프로브 노드에 파드가 있어도 된다), UDP와 TCP를 각각 1초에 1회 조회한다. 조회는 `status: NOERROR`이고 답변 A 레코드가 비어 있지 않을 때만 성공이다(`dig` 종료 코드만으로 판단하지 않는다).

```sh
EXPECTED_IP=$(kubectl -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')
for PROBE in "dns-probe-1 app-a1" "dns-probe-2 app-a2"; do set -- $PROBE
kubectl -n default run $1 --image=registry.k8s.io/e2e-test-images/agnhost:2.45 --restart=Never \
  --env=EXPECTED=$EXPECTED_IP \
  --overrides='{"spec":{"nodeSelector":{"kubernetes.io/hostname":"'$2'"}}}' \
  --command -- sh -c "$(cat docs/coredns-probe.sh)"
done
kubectl -n default wait --for=condition=Ready pod/dns-probe-1 pod/dns-probe-2 --timeout=60s
kubectl -n default exec dns-probe-1 -- dig -v
```

프로브 상태는 `kubectl -n default logs -f dns-probe-1`로 계속 확인한다. `FAIL`은 실패한 조회, `RECOVER`는 실패 구간 종료, `SUMMARY`는 누적 `fail`과 최장 실패 구간(`max_stretch_queries`, `max_stretch_sec`)이다.

### b. 설치: 내장과 `coredns-ha` 동시 서비스

```sh
helm install coredns deploy/coredns -n kube-system --wait
kubectl -n kube-system rollout status deploy/coredns-ha --timeout=120s
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
kubectl get nodes -L jammy.io/host
kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
```

검증:
- `coredns-ha` 파드 3개의 `NODE`가 서로 다르고 `jammy.io/host`(`main`/`a1`/`a2`)도 서로 달라야 한다.
- 엔드포인트가 내장 1개 + `coredns-ha` 3개 = 4개다.
- 각 파드 IP를 직접 조회해 `NOERROR`와 답변을 확인한다.

```sh
for IP in $(kubectl -n kube-system get pods -l app.kubernetes.io/name=coredns-ha -o jsonpath='{.items[*].status.podIP}'); do
  kubectl -n default exec dns-probe-1 -- dig +tcp +time=2 +tries=1 kubernetes.default.svc.cluster.local @$IP | grep -E 'status:|IN[[:space:]]+A'
  kubectl -n default exec dns-probe-1 -- dig +time=2 +tries=1 app-a1 @$IP | grep -E 'status:|IN[[:space:]]+A'
done
```

롤백(이 단계): `helm uninstall coredns -n kube-system --wait`. 내장이 계속 서비스한다. 리허설에서 uninstall 중 1초 안팎의 단발 실패가 있었다(§3i).

### c. 서버 3대에 `.skip` 파일 배치 (`cp-a1` → `cp-a2` → `cp-main`, 한 번에 하나)

각 서버에서 실행한다. 재시작하지 않는다.

```sh
sudo ls /var/lib/rancher/k3s/server/manifests/coredns.yaml
sudo touch /var/lib/rancher/k3s/server/manifests/coredns.yaml.skip
sudo ls /var/lib/rancher/k3s/server/manifests/coredns.yaml.skip
```

서버마다 다음 확인을 모두 통과한 뒤 다음 서버로 간다(30초 이상 기다린다).

```sh
kubectl get nodes
kubectl get --raw='/readyz'
kubectl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}{"\n"}'
kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
kubectl -n default logs dns-probe-1 --tail=20
kubectl -n default logs dns-probe-2 --tail=20
```

모든 노드 `Ready`, `/readyz` `ok`, `kube-dns` 엔드포인트 2개 이상(정상은 4개), 프로브 `FAIL` 없음.

롤백(이 단계): 배치한 서버에서 `sudo rm /var/lib/rancher/k3s/server/manifests/coredns.yaml.skip`. 아직 삭제한 객체가 없으므로 이것으로 끝이다. 위 확인을 다시 한다.

### d. 내장 `Deployment/coredns` 삭제

§3c의 `ls`가 **서버 3대 모두**에서 성공한 것을 확인한 뒤 실행한다. 파일이 없는 서버가 있으면 그 서버가 재시작할 때 내장이 다시 생긴다.

```sh
kubectl -n kube-system delete deploy coredns
sleep 60
kubectl -n kube-system get deploy coredns
kubectl get nodes
kubectl get --raw='/readyz'
kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
kubectl -n default logs dns-probe-1 --tail=20
kubectl -n default logs dns-probe-2 --tail=20
```

`get deploy coredns`는 `NotFound`여야 하고, 엔드포인트는 `coredns-ha` 3개, 프로브 `FAIL`이 없어야 한다. `ServiceAccount`, `ConfigMap/coredns`, `Service/kube-dns`, RBAC은 남겨 둔다.

롤백(이 단계): §3h.

### e. 전환 후 점검

```sh
kubectl -n kube-system get pods -l app.kubernetes.io/name=coredns-ha -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' |
  while read -r pod node; do
    echo "$pod $node $(kubectl get node "$node" -o jsonpath='{.metadata.labels.jammy\.io/host}')"
  done
kubectl -n kube-system get svc kube-dns
kubectl -n kube-system get cm coredns -o jsonpath='{.data.NodeHosts}'
kubectl -n default exec dns-probe-1 -- dig +short app-a2 @10.43.0.10
```

- 판정 기준 1: 위 출력(파드, 노드, `jammy.io/host`)에서 파드 3개의 `jammy.io/host` 값(`main`/`a1`/`a2`)이 모두 달라야 한다. 몰려 있으면 `kubectl -n kube-system rollout restart deploy/coredns-ha` 후 다시 확인한다(`DoNotSchedule`은 이미 뜬 파드를 옮기지 않는다).
- 판정 기준 2: 물리 호스트 1대(그 호스트의 `cp-*`, `app-*` 노드 모두)가 내려가 있는 동안 남은 `kube-dns` 엔드포인트가 UDP·TCP 모두 `NOERROR`와 답변을 돌려줘야 한다. k3d 실측은 §3i에 있다. 실클러스터에서 호스트를 내리는 시험은 별도 승인이 필요하다. 호스트가 내려가 있는 동안에는 대체 파드가 남은 호스트에 함께 뜨므로 기준 1은 적용하지 않고, 복귀 후 `rollout restart`로 다시 맞춘다.
- `NodeHosts`에 6개 노드가 있고 `dig` 결과가 `app-a2`의 `InternalIP`여야 한다.

롤백(이 단계): §3h.

### f. 프로브 정리

```sh
kubectl -n default logs dns-probe-1 | grep -E 'FAIL|RECOVER|SUMMARY' | tail -20
kubectl -n default logs dns-probe-2 | grep -E 'FAIL|RECOVER|SUMMARY' | tail -20
kubectl -n default delete pod dns-probe-1 dns-probe-2
```

### g. k3s 업그레이드, 서버 재구축

- **k3s 재시작·업그레이드**: k3s는 `coredns.yaml`을 새 버전으로 덮어쓰지만 `.skip`은 남으므로 적용하지 않는다. 새 k3s의 CoreDNS 변경(이미지, `Corefile`, RBAC, `Service`)도 적용되지 않는다. 업그레이드 때마다 서버의 `coredns.yaml`을 차트와 비교해 차트를 갱신한다. 서버가 내려갔다 올라오면 §3e의 분산을 다시 확인한다.
- **`.skip` 없이 재구축한 서버**: 그 서버의 k3s가 시작하면서 `coredns.yaml`을 apply해 내장 `Deployment/coredns`가 다시 생긴다. DNS는 끊기지 않고 파드가 1개 더 생길 뿐이다. 감지: 서버 재구축·업그레이드 뒤 아래 명령을 실행한다. `NotFound`가 정상이다.

```sh
kubectl -n kube-system get deploy coredns
```

조치: 해당 서버에 `.skip`을 배치하고(§3c) `Deployment`를 다시 삭제한다(§3d).

- **클러스터를 처음부터 새로 만들 때**는 첫 부팅 전에 `.skip`을 두지 않는다. `Service/kube-dns`와 `ConfigMap/coredns`가 만들어지지 않는다. 먼저 내장 CoreDNS로 부팅한 뒤 §3을 수행한다.

### h. 전체 롤백 (내장 복구 + 차트 제거)

`.skip`을 지우는 것만으로는 내장이 다시 생기지 않는다. 실행 중인 k3s는 `coredns.yaml`의 수정 시각과 checksum을 기억해 다시 apply하지 않는다.

1. 서버 3대에서 한 번에 하나씩 `.skip`을 지우고, 서버마다 §3c의 확인을 한다.

```sh
sudo rm /var/lib/rancher/k3s/server/manifests/coredns.yaml.skip
```

2. 3대 모두 지운 뒤 다시 apply시킨다. 먼저 운영 머신에서 `Addon` 기록(checksum)을 지우고, 이어서 아무 서버 1대에서 파일 수정 시각을 바꾼다. 재시작은 없다. `Addon` 삭제는 `Service` 등 객체를 지우지 않는다.

```sh
kubectl -n kube-system delete addons.k3s.cattle.io coredns
```

```sh
sudo touch /var/lib/rancher/k3s/server/manifests/coredns.yaml
```

2분 안에 `Deployment/coredns`가 생기지 않으면 서버 1대에서 `sudo systemctl restart k3s`를 실행하고 §3c의 확인을 한다.

3. 내장이 `1/1`이고 엔드포인트가 4개인 것을 확인한 뒤에만 차트를 제거한다.

```sh
kubectl -n kube-system rollout status deploy/coredns --timeout=600s
kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
helm uninstall coredns -n kube-system --wait
kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
kubectl get nodes
kubectl get --raw='/readyz'
kubectl -n default logs dns-probe-1 --tail=20
```

`Service/kube-dns`나 `ConfigMap/coredns`가 사라졌다면 2단계로 k3s가 다시 만든다. `coredns-custom`은 k3s가 만들지 않으므로 §3a의 백업에서 복원한다.

### i. k3d 리허설 실측 결과

환경: k3d `rancher/k3s:v1.37.2-k3s1`(arm64), server 3 + agent 2. 가짜 물리 호스트 `h1`={server-0, agent-0}, `h2`={server-1, agent-1}, `h3`={server-2}. 프로브는 `docs/coredns-probe.sh`(agent-0, agent-1), UDP·TCP 각 약 1회/초, `status: NOERROR` + 비어 있지 않은 기대 A 답변만 성공. kube 기본 타이머(실클러스터의 `node-monitor-grace-period=20s`로는 측정하지 않았다). 실패 조회는 UDP+TCP 합, 프로브1 / 프로브2.

| 단계 | 실패 조회 | 최장 실패 구간 |
| --- | --- | --- |
| 차트 설치 (동시 서비스) | 0 / 0 | 0 |
| `.skip` 3대 배치, `Deployment` 삭제 후 4분 (재시작 없음) | 0 / 0 | 0 |
| 서버 3대 한 대씩 컨테이너 재시작 (`.skip` 유지, 내장 재생성 없음) | 0 / 0 | 0 |
| `rollout restart` (재분산) | 0~2 / 0~1 | 1초 |
| `.skip` 없는 서버 재시작 → 내장 재생성 → `.skip` 배치 후 삭제 | 0 / 0 | 0 |
| graceful 정지 `docker stop` server-2 (drain, 즉시 교체) | 1 / 0 | 1초 |
| hard kill `docker kill` server-2 (h3 전체) | 21 / 19 | 7초, 대체 파드 Ready 78초 |
| hard kill `docker kill` server-1 (h2의 한 노드) | 27 / 23 | 6초, 대체 파드 Ready 85초 |
| 위 노드들 다시 기동 | 0 / 0 | 0 |
| 롤백: `.skip` 3대 제거 + `Addon` 삭제 + `touch` | 0 / 0 | 0 (11초 만에 내장 재생성, `Service` uid 동일) |
| `helm uninstall` | 2 / 3 | 2초 |
| 물리 호스트 1대 다운 (`h2`의 두 노드 `docker kill`, 프로브는 agent-0·server-0) | 24 / 22 (모두 처음 54초 안) | 5초. 이후 다운 상태 약 4분 동안 0, 남은 엔드포인트 3개가 UDP·TCP `NOERROR` + 답변 |

- `.skip` 배치와 `Deployment` 삭제에 k3s 재시작은 필요 없었다(서버 컨테이너 시작 시각 불변).
- `.skip`만 지우고 3분을 기다려도, `touch`만 해도 내장은 다시 생기지 않았다. `Addon` 삭제 + `touch`에서 생겼다. 서버 재시작으로도 생긴다.
- `NodeHosts`: `helm upgrade` 없이, 노드 추가 73초 뒤와 노드 IP 변경(컨테이너 재기동 포함) 121초 뒤에 `coredns-ha` 3개가 새 값을 응답했다. 노드 이름은 Docker DNS가 모르는 `--node-name`으로 확인했다.
- 서버를 재시작하거나 노드가 내려갔다 오면 파드가 한 호스트에 몰릴 수 있다(리허설에서 h2에 2개, h3에 0개). `rollout restart`로 맞춘다.
- 내장 `Corefile`과 같게 두려고 `health`에 `lameduck`을 넣지 않았다. `rollout restart`·`helm uninstall` 때의 1초 안팎 단발 실패는 남는다.
- `docker kill`은 실제 전원 차단과 같지 않다. `systemctl restart k3s`(실행 중 파드 유지)는 측정하지 않았다.
