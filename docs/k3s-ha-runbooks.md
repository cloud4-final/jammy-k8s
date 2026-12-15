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

k3s 내장 `Deployment/coredns` 하나만 유지한 채 `deploy/coredns-autoscaler` 차트(`cluster-proportional-autoscaler`)를 설치해 `replicas: 2`를 지속적으로 유지한다.
내장 `coredns`의 `topologySpreadConstraints`는 `kubernetes.io/hostname` `DoNotSchedule`(노드 단위 강제)과 `topology.kubernetes.io/zone` `ScheduleAnyway`(물리 서버 단위 선호)다. 따라서 서로 다른 Kubernetes 노드(VM) 2곳 분산은 강제되지만, 서로 다른 물리 서버 분산은 **best-effort**이며 보장되지 않는다. 같은 물리 서버의 `cp-*`와 `app-*` VM에 함께 배치될 수 있으므로 설치 후 배치를 반드시 확인한다(§3c).
`coredns-autoscaler`는 replica 수만 조정하며 배치 정책은 바꾸지 않는다. 물리 서버 분산을 강제하려면 k3s addon `Deployment/coredns`의 constraint를 바꿔야 하는데, 이는 이 변경의 범위가 아니다.
k3s 설정 변경이나 재시작은 필요 없다. k3s가 애드온 매니페스트를 재적용해 `replicas: 1`로 되돌려도 `coredns-autoscaler`(10초 주기)가 `2`로 복구한다. 재시작 시 실제 동작과 복구 시간은 §3e 실측 결과를 따른다.
**중단 기준(Stop & Rollback Rule): 어느 한 프로브에서 `FAIL`이 2회 연속 출력되면 즉시 원복한다.** 프로브 1회 주기는 최대 3초(UDP `+time=1` + TCP `+time=1` + `sleep 1`)이므로, 장애 발생 후 두 번째 `FAIL`이 로그에 찍히기까지 최악 약 6초가 걸리고 여기에 로그 확인 지연이 더해진다. 두 프로브 로그를 `kubectl logs -f`로 계속 지켜본다.

### 사전 준비

- 클러스터: k3s `v1.37.2+k3s1` 이상 (`kubectl get nodes -o wide`의 `VERSION` 열 확인).
- 운영 머신: `helm` v3.x, `kubectl`, 이 저장소 체크아웃. `cp-main`에는 `helm`이 없으므로 `cp-main`에서 실행하지 않는다.
- kubeconfig 확보 (내용을 화면에 출력하거나 저장소·채팅·로그에 남기지 않는다):
  1. `cp-main`의 `/etc/rancher/k3s/k3s.yaml`(root 소유)을 `scp`/`rsync` 등 SSH 보안 채널로 운영 머신의 `~/.kube/jammy-site-a.yaml`로 복사한다 (`sudo` 필요 시 `cp-main`에서 임시 읽기 가능 사본을 만들고 전송 직후 삭제한다).
  2. 복사본의 `server:` 값 `https://127.0.0.1:6443`를 `cp-main`의 접근 가능한 주소(`https://<cp-main 주소>:6443`)로 편집한다.
  3. `chmod 600 ~/.kube/jammy-site-a.yaml` 후 `export KUBECONFIG=~/.kube/jammy-site-a.yaml`.
  4. `kubectl get nodes`로 6개 노드(`cp-main`, `cp-a1`, `cp-a2`, `app-main`, `app-a1`, `app-a2`)가 보이는지 확인한다.

### a. 사전 점검 및 물리 서버 `zone` 라벨 부여

```sh
helm version --short
kubectl -n kube-system get deploy/coredns svc/kube-dns endpoints/kube-dns -o wide
# 기존 zone 라벨 값을 먼저 기록한다 (--overwrite가 덮어쓰므로 롤백 시 이 값으로 복원)
kubectl get nodes -L topology.kubernetes.io/zone
# 물리 서버 단위 분산을 위해 zone 라벨 부여 (k3s 재시작 시에도 유지됨)
kubectl label node cp-main app-main topology.kubernetes.io/zone=main --overwrite
kubectl label node cp-a1 app-a1 topology.kubernetes.io/zone=a1 --overwrite
kubectl label node cp-a2 app-a2 topology.kubernetes.io/zone=a2 --overwrite
```

### b. 연속 DNS 프로브 시작 (서로 다른 두 노드, UDP·TCP 기대 IP `10.43.0.1` 검증)

```sh
EXPECTED_IP=$(kubectl -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')
for PROBE in "dns-probe-1 app-a1" "dns-probe-2 app-a2"; do set -- $PROBE
kubectl -n default run $1 \
  --image=registry.k8s.io/e2e-test-images/agnhost:2.45 \
  --restart=Never \
  --overrides='{"spec":{"nodeSelector":{"kubernetes.io/hostname":"'$2'"}}}' \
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
done
kubectl -n default wait --for=condition=Ready pod/dns-probe-1 pod/dns-probe-2 --timeout=60s
```

- 프로브는 `dig`가 포함된 `agnhost:2.45`(alpine + `bind-tools`)를 사용하며, 실행 전 `kubectl -n default exec dns-probe-1 -- dig -v`로 확인한다.
- 프로브 노드(`app-a1`, `app-a2`)는 현재 `coredns` 파드가 없고 재시작 대상이 아닌 노드로 고른다. `kubectl -n kube-system get pod -l k8s-app=kube-dns -o wide`로 확인해 겹치면 다른 `app-*` 노드로 바꾼다.
- 조회가 성공(OK)으로 세어지려면 `dig` 종료 코드 0, `status: NOERROR`, 답변 A 레코드가 기대 IP일 때만 해당한다. 응답이 `NOERROR`여도 답변이 비어 있거나 틀리면 `FAIL`이다.

### c. 설치: `coredns-autoscaler` 배포 및 배치 확인

```sh
helm install coredns-autoscaler deploy/coredns-autoscaler -n kube-system --wait
kubectl -n kube-system rollout status deploy/coredns --timeout=60s
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
kubectl get nodes -L topology.kubernetes.io/zone
kubectl -n kube-system get endpoints kube-dns
```

설치 직후 배치를 확인한다. 두 `coredns` 파드의 `NODE`는 서로 달라야 하고(강제), 두 노드의 `topology.kubernetes.io/zone`(= 물리 서버 `main` / `a1` / `a2`)도 서로 달라야 한다(best-effort).

```sh
kubectl -n kube-system get pod -l k8s-app=kube-dns -o wide
kubectl get nodes -L topology.kubernetes.io/zone,jammy.io/host
```

두 파드가 같은 zone(같은 물리 서버)의 노드에 있으면 재배치한다.

```sh
kubectl -n kube-system rollout restart deploy/coredns
kubectl -n kube-system rollout status deploy/coredns --timeout=60s
kubectl -n kube-system get pod -l k8s-app=kube-dns -o wide
```

재배치 후에도 같은 zone이면 반복 실행한다. k3s 재시작이나 노드 장애로 파드가 재생성된 뒤에도 같은 확인을 반복한다. 이 확인은 자동화되어 있지 않다.

### d. 프로브 확인 및 정리

```sh
kubectl -n default logs dns-probe-1 --tail=30
kubectl -n default logs dns-probe-2 --tail=30
kubectl -n default delete pod dns-probe-1 dns-probe-2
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
