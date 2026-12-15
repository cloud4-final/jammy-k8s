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

## 3. 내장 CoreDNS를 자체 관리 CoreDNS(`deploy/coredns`)로 무중단 교체

k3s 내장 `Deployment/coredns`(replicas 1)를 `deploy/coredns` 차트의 `Deployment/coredns-ha`(3 replicas, 물리 호스트 단위 강제 분산)로 교체한다. 기존 `Service/kube-dns`(`10.43.0.10`, selector `k8s-app=kube-dns`)는 그대로 쓴다. 차트는 파드 템플릿에만 `k8s-app=kube-dns`를 붙이고 Deployment selector는 `app.kubernetes.io/name=coredns-ha`만 쓰므로 내장 CoreDNS와 selector가 겹치지 않는다.

> k3d 리허설 실측은 §3g에 있다. 실클러스터에는 아직 적용하지 않았다.

**원칙**
- 어느 단계에서도 `kube-dns` 엔드포인트가 0개가 되면 안 된다. 순서는 설치(둘 다 서비스) → `Service` orphan → k3s `disable` → 내장 제거다.
- k3s는 addon을 `disable`하면 그 addon이 만든 모든 객체(`Service/kube-dns` 포함)를 삭제한다(k3s `v1.37.2+k3s1` `pkg/deploy/controller.go`의 `delete`: 빈 객체 집합을 owner와 함께 apply). 따라서 `disable` 전에 `Service/kube-dns`에서 k3s ownership 메타데이터를 제거한다.
- `disable: [coredns]`이면 k3s가 `ConfigMap/coredns`의 `NodeHosts`를 더 이상 갱신하지 않는다(`pkg/server/server.go`: `node.Register(..., !Skips["coredns"], ...)`, `pkg/node/controller.go`: `h.modCoreDNS && node != nil`일 때만 갱신). 노드 이름 해석은 차트 `values.yaml`의 `nodeHosts` 정적 목록이 담당하며 노드 추가·삭제·IP 변경 시 직접 갱신한다(§3h).
- **중단 기준: 어느 프로브(UDP 또는 TCP)에서 `FAIL`이 3회 연속이면 즉시 해당 단계 롤백을 실행한다.** 리허설에서 정상 전환 중에도 연속 2회(3초)까지는 발생했다.

### 사전 준비

- 클러스터: k3s `v1.37.2+k3s1` 이상. 운영 머신: `helm` v3.x 이상, `kubectl`, 이 저장소 체크아웃. `cp-main`에는 `helm`이 없으므로 `cp-main`에서 실행하지 않는다.
- kubeconfig 확보 (내용을 화면에 출력하거나 저장소·채팅·로그에 남기지 않는다):
  1. `cp-main`의 `/etc/rancher/k3s/k3s.yaml`(root 소유)을 `scp`/`rsync` 등 SSH 보안 채널로 운영 머신의 `~/.kube/jammy-site-a.yaml`로 복사한다 (`sudo` 필요 시 `cp-main`에서 임시 읽기 가능 사본을 만들고 전송 직후 삭제한다).
  2. 복사본의 `server:` 값 `https://127.0.0.1:6443`를 `https://<cp-main 주소>:6443`로 편집한다.
  3. `chmod 600 ~/.kube/jammy-site-a.yaml` 후 `export KUBECONFIG=~/.kube/jammy-site-a.yaml`.
  4. `kubectl get nodes`로 6개 노드(`cp-main`, `cp-a1`, `cp-a2`, `app-main`, `app-a1`, `app-a2`)를 확인한다.
- 노드 라벨 `jammy.io/host`(§2)가 6개 노드 모두에 있어야 한다. 없으면 `DoNotSchedule` 때문에 `coredns-ha` 파드가 `Pending`이다.
- 각 서버의 `/etc/rancher/k3s/config.yaml`에는 이미 `disable: [traefik]`이 있다. `disable` 키를 새로 만들지 말고 목록에 `coredns`를 추가한다.

### a. 사전 점검 및 연속 DNS 프로브 시작

```sh
kubectl get nodes -L jammy.io/host
kubectl -n kube-system get deploy/coredns svc/kube-dns endpoints/kube-dns -o wide
kubectl -n kube-system get svc kube-dns -o jsonpath='{.metadata.annotations}{"\n"}{.metadata.labels}{"\n"}' > kube-dns-ownership.before
kubectl -n kube-system get svc kube-dns -o jsonpath='{.metadata.labels.objectset\.rio\.cattle\.io/hash}' > kube-dns-hash.before
cat kube-dns-hash.before
```

`kube-dns-hash.before`는 40자리 값이어야 하며 롤백(§3i)에 필요하므로 지우지 않는다.

프로브는 `docs/coredns-probe.sh`를 쓴다. 서로 다른 두 노드에서 실행하며(재시작 대상이 아니고 `coredns` 파드가 없는 `app-*` 노드), UDP와 TCP를 각각 1초에 1회 조회한다. 조회는 `status: NOERROR`이고 답변 A 레코드가 비어 있지 않을 때만 성공이다(`dig` 종료 코드만으로 판단하지 않는다).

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

롤백(이 단계): `helm uninstall coredns -n kube-system --wait`. 내장이 계속 서비스하므로 중단이 없다.

### c. `Service/kube-dns` orphan (k3s ownership 제거)

```sh
kubectl -n kube-system annotate svc kube-dns \
  objectset.rio.cattle.io/applied- objectset.rio.cattle.io/id- \
  objectset.rio.cattle.io/owner-gvk- objectset.rio.cattle.io/owner-name- objectset.rio.cattle.io/owner-namespace-
kubectl -n kube-system label svc kube-dns objectset.rio.cattle.io/hash-
kubectl -n kube-system get svc kube-dns -o yaml | grep -c objectset
kubectl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}{"\n"}'
```

`grep -c`가 `0`이고 `clusterIP`가 `10.43.0.10`이어야 한다. 이 상태에서는 k3s가 이 `Service`를 삭제하지 않는다.

롤백(이 단계): §3i의 "ownership 복원" 명령을 실행한다. ownership은 자동으로 다시 붙지 않는다. orphan 상태에서 k3s가 `coredns` addon을 다시 apply하면 `Service "kube-dns" is invalid: spec.clusterIPs`로 `ApplyManifestFailed`가 반복된다. 서비스에는 영향이 없지만 이 상태를 오래 두지 말고 §3c와 §3d는 같은 작업 창에서 진행한다.

### d. k3s `disable: [coredns]` 서버별 롤링 적용 (`cp-a1` → `cp-a2` → `cp-main`, 한 번에 하나)

각 서버에서 다음을 실행한다.

```sh
sudo cp -a /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.bak.$(date +%Y%m%d%H%M%S)
sudoedit /etc/rancher/k3s/config.yaml
```

`disable:` 목록에 `coredns`를 추가한다.

```yaml
disable:
  - traefik
  - coredns
```

```sh
sudo systemctl restart k3s
```

다음 서버로 넘어가기 전 확인:

```sh
kubectl get nodes
kubectl get --raw='/readyz'
kubectl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}{"\n"}'
kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
kubectl -n default logs dns-probe-1 --tail=20
kubectl -n default logs dns-probe-2 --tail=20
```

`coredns-ha` 3개가 `Ready`이고 엔드포인트가 0개가 아니어야 한다.

롤백(이 단계): §3i 전체 롤백을 따른다. 백업 복원만으로는 orphan된 `Service` 때문에 k3s의 addon apply가 실패한다.

### e. 내장 제거 확인

```sh
kubectl -n kube-system get deploy,cm,sa -l app.kubernetes.io/name!=coredns-ha | grep -i coredns
kubectl -n kube-system get deploy coredns-ha
kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
```

내장 `Deployment/coredns`가 없고 `coredns-ha`만 서비스해야 한다. `coredns-custom` ConfigMap은 k3s가 만든 것이 아니므로 그대로 사용된다.

### f. 프로브 정리

```sh
kubectl -n default logs dns-probe-1 | grep -E 'FAIL|RECOVER|SUMMARY' | tail -20
kubectl -n default logs dns-probe-2 | grep -E 'FAIL|RECOVER|SUMMARY' | tail -20
kubectl -n default delete pod dns-probe-1 dns-probe-2
```

### g. k3d 리허설 실측 결과

환경: k3d `rancher/k3s:v1.37.2-k3s1`, server 3 + agent 2. 가짜 물리 호스트 `h1`={server-0, agent-0}, `h2`={server-1, agent-1}, `h3`={server-2}. 프로브 2개(agent-0, agent-1), UDP·TCP 각 약 1회/초, `status: NOERROR` + 답변 일치만 성공.

| 단계 | 실패 조회 (프로브1 / 프로브2) | 최장 실패 구간 | 결과 |
| --- | --- | --- | --- |
| 내장만 (baseline) | 0 / 0 | 0 | |
| 차트 설치 (동시 서비스) | 0 / 0 | 0 | `coredns-ha` 3개가 h1·h2·h3에 1개씩, 엔드포인트 4개, 파드별 UDP·TCP `NOERROR` |
| `Service` orphan | 0 / 0 | 0 | `clusterIP` 유지 |
| `disable` 서버 3대 롤링 | 2 / 0 (UDP) | 1회, 1초 | 내장 `Deployment` 제거, `Service/kube-dns` 유지 |
| server-1 정지 → 기동 | 0 / 0 | 0 | 대체 파드가 같은 호스트의 agent-1에 배치 |
| server-2(h3 유일 노드) 정지 → 기동 | 0 / 0 | 0 | 대체 파드가 h2에 배치 (`Pending` 아님, h2에 2개) |
| `disable` 제거 3대 롤링 | 2 / 1 | 2회, 3초 | 내장 재생성. `Service` 재인수 실패, ownership 복원 후 `AppliedManifest` (uid 동일) |
| `helm uninstall` | 0 / 0 | 0 | 내장 파드만 엔드포인트 |
| 대조군: orphan 없이 `disable` | 183 / 184 | 124초 | `Service/kube-dns` 삭제, 자동 재생성 없음. `disable` 제거 후 새 uid로 생성 |

- 호스트 전체가 내려가면 `nodeTaintsPolicy: Honor`가 그 호스트를 분산 계산에서 빼므로 대체 파드는 다른 호스트에 뜬다. 호스트가 복귀해도 자동 재배치되지 않는다. 노드 복구 후 `kubectl -n kube-system get pods -l app.kubernetes.io/name=coredns-ha -o wide`로 확인하고 몰려 있으면 `kubectl -n kube-system rollout restart deploy/coredns-ha`를 실행한다 (리허설에서 3개 호스트로 재분산 확인).
- 내장 복구 직후 내장 파드는 `ConfigMap/coredns`에 `NodeHosts`가 채워질 때까지 `FailedMount`였고 `Ready`까지 약 4분이 걸렸다.
- `docker stop`은 정상 종료라 실제 장비 전원 차단의 감지 지연(`node-monitor-grace-period` + toleration 30초)은 측정하지 않았다. `systemctl restart k3s`는 실행 중인 파드를 유지하므로 컨테이너를 재시작한 리허설보다 영향이 작을 것으로 예상하지만 측정하지 않았다.

### h. 노드 변경 시 NodeHosts 갱신

노드를 추가·삭제하거나 IP를 바꾸면 `deploy/coredns/values.yaml`의 `nodeHosts`를 수정하고 업그레이드한다.

```sh
kubectl get nodes -o wide
helm upgrade coredns deploy/coredns -n kube-system --wait
```

`NodeHosts`는 `hosts` 플러그인이 15초 주기로 다시 읽으므로 파드 재시작이 필요 없다(차트 `checksum/config`로 롤링 재시작도 일어난다).

### i. 전체 롤백 (`disable` 제거 + 내장 복구 + 차트 제거)

1. 서버 3대에서 한 번에 하나씩 백업 설정을 복원하고 재시작한다.

```sh
sudo cp -a /etc/rancher/k3s/config.yaml.bak.<TIMESTAMP> /etc/rancher/k3s/config.yaml
sudo systemctl restart k3s
```

2. 3대 모두 복원한 뒤 ownership을 복원한다. `disable`이 남은 서버가 있는 동안에는 복원하지 않는다(그 서버가 재시작하면 `Service`를 삭제한다).

```sh
kubectl -n kube-system annotate --overwrite svc kube-dns objectset.rio.cattle.io/id= \
  'objectset.rio.cattle.io/owner-gvk=k3s.cattle.io/v1, Kind=Addon' \
  objectset.rio.cattle.io/owner-name=coredns objectset.rio.cattle.io/owner-namespace=kube-system
kubectl -n kube-system label --overwrite svc kube-dns objectset.rio.cattle.io/hash=$(cat kube-dns-hash.before)
kubectl -n kube-system get events --field-selector involvedObject.kind=Addon --sort-by=.lastTimestamp | grep coredns | tail -3
```

`AppliedManifest addon/coredns`가 보여야 한다.

3. 내장 `Deployment/coredns`가 `1/1`이고 엔드포인트에 내장 파드가 보인 뒤에만 차트를 제거한다(수 분 걸릴 수 있다).

```sh
kubectl -n kube-system rollout status deploy/coredns --timeout=600s
kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
helm uninstall coredns -n kube-system --wait
kubectl -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
```
