# Jammy monitoring chart

This independent Helm release runs the in-cluster metrics and log collection in
the `monitoring` namespace. It owns VictoriaMetrics, two vmagent collectors, the
exporters, kube-state-metrics, the Alloy log DaemonSet, scrape RBAC, the additive
admin scrape NetworkPolicy in `jammy`, Services, and their ConfigMaps.

Live releases on 2026-12-10: Site A `monitoring` revision 10, Site B revision 8.

## Current setup

- Metrics: each vmagent writes to the in-cluster `vm` and, through
  `obs.metricsURL`, directly to VictoriaMetrics on the `jammy-obs` host.
- Host relays are not used, and the chart has no relay option. Values from
  older releases still carry `relays.*`; the chart ignores those keys.
- Logs: `alloyLogs.enabled: true` on both sites. The `alloy-logs` DaemonSet runs
  on every node (6 on Site A, 3 on Site B), reads Pod logs in `jammy`,
  `monitoring` and `kube-system` and the journal
  (`alloyLogs.journald.enabled: true`), and pushes to VictoriaLogs on
  `jammy-obs` (`alloyLogs.endpoint`).
- Traces (off by default): `alloyOtlp.enabled: true` adds an OTLP gRPC receiver
  on port 4317 to the same DaemonSet and a ClusterIP Service `alloy-otlp`.
  Alloy forwards traces only (no logs or metrics) to Tempo on `jammy-obs`
  (`alloyOtlp.tempoEndpoint`, `host:4317`, plaintext over Tailscale). Apps opt
  in separately (jammy-platform env `OTEL_EXPORTER_OTLP_ENDPOINT`).
- `federate.nodePort: 0` omits the optional `vm-federate` NodePort Service.

The vm Deployment is pinned to `nodes.main` and uses a 10Gi `local-path` claim
with 30-day retention. Each vmagent Deployment defaults to its matching node
(`nodes.a1`, `nodes.a2`). Set `vmagent.infraNodes.a1` or `vmagent.infraNodes.a2`
to pin that collector to the specified infra hostname, require the
`jammy.io/role=infra` label, and tolerate the matching `NoSchedule` taint.
KSM is one replica; NATS and PostgreSQL exporters use
two replicas spread across the `a1` and `a2` nodes with 30-second not-ready and
unreachable tolerations.

| Site | `nodes.main` | `nodes.a1` | `nodes.a2` | Exporter targets |
| --- | --- | --- | --- | --- |
| A | `app-main` | `app-a1` | `app-a2` | NATS `js-main`, `js-a1`, `js-a2`; PostgreSQL `db-main` (primary), `db-a1`, `db-a2`; node exporter on db, js and `s3-main`; Garage `s3-main` |
| B | `app-b1` | `app-b1` | `app-b2` | NATS `js-b1`; PostgreSQL `db-b2`; node exporter on the k8s nodes `app-b1`, `app-b2`, `cp-b2`, `infra-b1` (DaemonSet) and on `db-b1`, `db-b2`, `js-b1` |

The scrape jobs keep the names `jammy`, `nats`, `postgres`, `vm`,
`kube-state-metrics`, `kubelet`, and `cadvisor`. Pod discovery is scoped to
`jammy`. The `vm` job targets `vm:8428` and the two per-agent Services
on port 8429. `vmagent.names.a1` and `vmagent.names.a2` set the Deployment
and Service names. Site A's `vmagent-a1` and `vmagent-a2` run on `infra-a1` and
`infra-a2`. Site B's `vmagent-b1` runs on `infra-b1`; `vmagent-b2` stays
on `app-b2`.

## Values and Secrets

`values-site-a.yaml` and `values-site-b.yaml` hold placeholder addresses
(`*.example.invalid`) and are for rendering and tests only. Applying them to a
live site breaks collection and removes `alloy-logs`. The live values, which
contain internal addresses, are in the SOPS-encrypted
`clusters/site-*/monitoring/secret-values.sops.yaml`. Flux applies them; see the
[root README](../../README.md#배포-명령).

PostgreSQL exporter DSNs come from an existing Secret named by
`postgresExporter.dsnSecretName` (Site A `pg-mon-prod` with keys
`DATA_SOURCE_NAME`, `DATA_SOURCE_NAME_A1`, `DATA_SOURCE_NAME_A2`; Site B
`pg-mon-b` with key `DATA_SOURCE_NAME`). The chart never renders a Secret or a
DSN value.

To scrape `jammy-solarsim` from Site A, add `solarsim.targets` to the live
Site A values (`~/jammy-handover-secrets/site-A-monitoring-values.yaml`):

```yaml
solarsim:
  targets:
    - address: "192.168.10.30:8080"
```

Do not add `solarsim.targets` to Site B; `192.168.10.30:8080` is not reachable
from Site B nodes.

## Render and offline validation

```sh
helm lint deploy/monitoring -f deploy/monitoring/values-site-a.yaml
helm template monitoring deploy/monitoring -n monitoring \
  -f deploy/monitoring/values-site-a.yaml
helm unittest deploy/monitoring
helm template monitoring deploy/monitoring -n monitoring \
  -f deploy/monitoring/values-site-a.yaml |
  kubeconform -strict -summary
```

The helm-unittest suite checks the service and job names, image tags, PVC count,
Secret references, affinity and spread rules, external labels, remote write
URLs, optional NodePort, and the Alloy DaemonSet.

## Site B node exporter rollout (vmagent reload)

The vmagent Deployments have no scrape ConfigMap checksum and no
`-promscrape.configCheckInterval`. A Flux upgrade that changes the
`vmagent-scrape` ConfigMap updates the mounted `/etc/vmagent/scrape.yml` but the
running vmagent processes keep the old jobs until they reload. The remote-write
buffer is an `emptyDir` (`/tmp/vmagent`), so a Pod restart loses queued data.
Reload each Pod on demand instead of restarting. `reloadAuthKey` is not set, so
the endpoint needs no key. Run from a host with `kubectl` (`ssh cp-b2` with
`sudo k3s kubectl`) after Flux reports the new release (`HelmRelease` `True`).

Baseline on 2026-12-21 (chart 0.1.15, release v28), identical on `vmagent-b1`
and `vmagent-b2`: 23 active targets, all `up`. By job: `cadvisor` 4, `flux` 4,
`jammy` 3, `kube-state-metrics` 1, `kubelet` 4, `nats` 1, `node_datavm` 2,
`postgres` 1, `vm` 3. `scrape.yml` has 9 `job_name` entries,
`vm_promscrape_config_reloads_total` is 0, `vmagent_http_requests_total{path="/-/reload"}`
is 0.

Expected after the rollout, on both Pods: 28 active targets, all `up`.
`node_k8s` 4 (`app-b1`, `app-b2`, `cp-b2`, `infra-b1` on port 9100) is new,
`node_datavm` becomes 3 (`db-b1`, `db-b2`, `js-b1`), and every other job is
unchanged. `scrape.yml` has 10 `job_name` entries. The `node-exporter`
DaemonSet needs 4 Pods `Ready` first, otherwise `node_k8s` targets are `down`.

```sh
K='sudo k3s kubectl -n monitoring'
P=/api/v1/namespaces/monitoring/services
chk() { # $1 = b1|b2
  $K get --raw "$P/vmagent-$1:8429/proxy/metrics" | \
    grep -E '^(vm_promscrape_config_(last_reload_successful|reloads_total|reloads_errors_total)|vmagent_http_requests_total\{path="/-/reload"\}|vmagent_remotewrite_packets_dropped_total|vm_persistentqueue_blocks_dropped_total|vmagent_remotewrite_pending_data_bytes)' | \
    sed -E 's/\{[^}]*\}//'
  $K get --raw "$P/vmagent-$1:8429/proxy/api/v1/targets?state=active" | python3 -c '
import sys,json,collections
t=json.load(sys.stdin)["data"]["activeTargets"]
print(len(t),sorted(collections.Counter((x["labels"]["job"],x["health"]) for x in t).items()))'
}
# 1. wait until the new config is mounted in both Pods (kubelet sync, up to ~2 min)
for a in b1 b2; do $K exec deploy/vmagent-$a -- sh -c 'grep -c "job_name: node_k8s" /etc/vmagent/scrape.yml'; done   # expect 1 each
# 2. B1 first: reload, then verify; keep B2 untouched
chk b1                                              # before: 23 targets
$K get --raw "$P/vmagent-b1:8429/proxy/-/reload"
sleep 20; chk b1                                    # after: 28 targets, all up
# 3. only if B1 passes: same for B2
chk b2
$K get --raw "$P/vmagent-b2:8429/proxy/-/reload"
sleep 20; chk b2
```

Pass signals per Pod: `vm_promscrape_config_last_reload_successful 1`,
`vm_promscrape_config_reloads_total` 0 to 1, `vm_promscrape_config_reloads_errors_total 0`,
`vmagent_http_requests_total{path="/-/reload"}` 0 to 1, target list 28 with
`node_k8s` 4 and `node_datavm` 3 all `up`, and `vmagent_remotewrite_packets_dropped_total`
and `vm_persistentqueue_blocks_dropped_total` still 0. Cross-check in
VictoriaMetrics that `up{job="node_k8s",site="jammy-b"}` has 4 series and
`up{job="node_datavm",site="jammy-b"}` has 3. A failed reload keeps the old
config (`last_reload_successful 0`, errors total up); fix the ConfigMap and
reload again. If the metrics or the target list are not as expected, stop and do
not reload B2.
The reload can also be sent as `kill -HUP` to the vmagent process; the Service
proxy GET above needs no exec access.

Rollback: revert the chart and overlay commit and let Flux reconcile (this
removes the `node-exporter` DaemonSet and the `node_k8s` and `db-b1` jobs from
the ConfigMap), wait for the projection (`grep -c "job_name: node_k8s"` is 0),
then reload B1 and B2 the same way and confirm 23 targets each. If a reload ever
leaves a vmagent unhealthy, `rollout restart` of only that Deployment is the last
resort and drops its un-sent remote-write queue.

## Node recovery re-spread

`nats-exporter` and `postgres-exporter` use `ScheduleAnyway` topology spread so
that when one app node goes down, the replacement pod schedules onto the
surviving node instead of staying `Pending`. After the downed node returns to
`Ready`, run a rollout restart to re-spread one replica per node and verify pod
placement:

```sh
kubectl -n monitoring rollout restart deploy/nats-exporter deploy/postgres-exporter
kubectl -n monitoring get pod -l app.kubernetes.io/name=nats-exporter -o wide
kubectl -n monitoring get pod -l app.kubernetes.io/name=postgres-exporter -o wide
```
