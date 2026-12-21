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
| B | `app-b1` | `app-b1` | `app-b2` | NATS `js-b1`; PostgreSQL `db-b2`; node exporter on `db-b2`, `js-b1` |

The scrape jobs keep the names `jammy`, `nats`, `postgres`, `vm`,
`kube-state-metrics`, `kubelet`, and `cadvisor`. Pod discovery is scoped to
`jammy`. The `vm` job targets `vm:8428` and the two per-agent Services
on port 8429. `vmagent.names.a1` and `vmagent.names.a2` set the Deployment
and Service names. The first rollout places Site A's `vmagent-a1` on
`infra-a1` and Site B's `vmagent-b1` on `infra-b1`. Their peers,
`vmagent-a2` and `vmagent-b2`, stay on `app-a2` and `app-b2` during
that rollout.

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
