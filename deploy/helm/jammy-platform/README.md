# JAMMY platform Helm chart

Use Helm `v4.3.2`, the version pinned in `.github/workflows/ci.yml`. The chart installs into the existing `jammy` namespace by default. Run Helm with `--namespace jammy` so the release and its resources use the same namespace.

| Values | Data path | Required node labels |
| --- | --- | --- |
| `values-mvp.yaml` | Direct PostgreSQL, one replica per enabled service | `role=main` |
| `values-split.yaml` | JetStream, two ingest instances and two dispatchers | Two `role=control` nodes. Ingest nodes use `role=ingest` and `jammy.io/ingest-instance=a1` or `a2`. |

Split control workloads tolerate `role=control:NoSchedule`. In the split profile the operator dashboard runs two replicas on the `role=ingest` nodes (A1 and A2) with `spread: true`, and `evt-relay` runs on a control node when enabled. Dispatcher replicas require distinct hostnames. The ingest instances create and use `raw-a1` and `raw-a2`; processor and archiver subscribe to both. Keep one replica per ingest instance for per-instance stream ownership. The profiles set `global.siteId: jammy-a`. Supply a different site ID in the overlay when deploying another site.

## Site values and secrets

Provide an overlay outside version control, for example `/path/to/site-values.yaml`.

| Value | Input |
| --- | --- |
| `global.image.tag` | Published release tag or `<version>-<sha7>`. |
| `<service>.image` | Optional image reference for one service, with a version tag or a digest. It replaces the global tag for `instruction-api`, `operator-dashboard`, `dispatcher`, `ingest`, `processor`, `archiver`, and `portal-publisher`, so that one service can move or roll back alone. An enabled `aws.rolesAnywhere` uses its own `image`. |
| `global.existingSecret` | Name of the platform Secret in `jammy`. |
| `global.s3.bucket`, `global.s3.prefix`, `global.s3.endpoint` | Bucket, optional key prefix (`S3_PREFIX`), and optional endpoint for archiver and portal-publisher. Leave the endpoint empty to use the AWS default endpoint for the configured region. Set `region` and `forcePathStyle` as needed. Set `global.s3.existingSecret` to read S3 AWS keys from a dedicated Secret (separate from `global.existingSecret`), and `global.s3.caConfigMap` (key `caConfigMapKey`, default `ca.crt`) to mount a custom CA bundle (`AWS_CA_BUNDLE`) on S3 clients only. |
| `global.archive.store` | `garage` (default) or `aws`, archiver only. `garage` uses `global.s3.endpoint`, `region`, `forcePathStyle` and `caConfigMap`. `aws` drops `S3_ENDPOINT` and the CA bundle and sets `S3_REGION=ap-northeast-2`, `S3_FORCE_PATH_STYLE=false`. Bucket, prefix and credentials stay in `global.s3`. portal-publisher always uses `global.s3`. |
| `global.nats.url`, `global.nats.urlSecretKey` | NATS endpoint for JetStream mode, control events, and `evt-relay` in any pipeline mode. Set `global.nats.urlSecretKey` to read `NATS_URL` from a key in `global.existingSecret` instead of plain Helm values (per-instance `ingest.instances[].natsUrlSecretKey` overrides it). Set `global.nats.existingSecret` with key `NATS_CREDS` when credentials are required. |
| `global.controlEvents.enabled` | Defaults to `false`. Publishes [control events](https://github.com/cloud4-final/jammy-application/blob/main/contracts/CONTROL_EVENTS.md) and requires `global.nats.url` or `global.nats.urlSecretKey` in either pipeline mode. Optional `stream` (default `control-<global.siteId>`), `maxAge` and `maxBytes`. |
| `dispatcher.env.PLANT_GATEWAY_URL` | Plant gateway base URL. Required by the dispatcher. |
| `global.gateMaxPast` | Shared `GATE_MAX_PAST` for ingest and processor (for example `24h`). Empty renders nothing and each app uses its default (24h). `ingest.env.GATE_MAX_PAST` or `processor.env.GATE_MAX_PAST` wins for that service. Raising only one side makes processor fail on missing `summary_1m` partitions, so set it here. |
| `global.lease.fenceSeconds`, `global.lease.ttlSeconds` | Shared `LEASE_FENCE_SECONDS` and `LEASE_TTL_SECONDS` for dispatcher and instruction-api. Empty renders nothing (app defaults 10 and 15). `dispatcher.env.LEASE_FENCE_SECONDS` or `LEASE_TTL_SECONDS` wins and is copied to instruction-api, so the two cannot diverge. |
| `migrate.activeDeadlineSeconds`, `migrate.env.PGOPTIONS`, `migrate.env.PGCONNECT_TIMEOUT` | Migration Job deadline (default 300) and default Postgres client settings (`-c lock_timeout=3000 -c statement_timeout=10000`, connect timeout 3). Override per site in values. |
| `replayer.enabled`, `replayer.keysSecret`, `replayer.env` | Defaults to `false`: renders nothing. Site B Job that replays `raw-b` to Site A ingest after A returns ([replayer](https://github.com/cloud4-final/jammy-application/blob/main/apps/replayer-go/README.md)). Enable for one run, `helm upgrade`, wait for the Job, then disable. Requires `env.REPLAY_TARGETS`, `env.REPLAY_LEASE_HOLDER`, `env.LEASE_TABLE`, an AWS region, and `keysSecret`, a Secret whose key `REPLAY_HMAC_KEYS` holds `{"replay": "<secret>"}` (mounted as `REPLAY_KEYS_FILE`). AWS lease access can use `replayer.aws.rolesAnywhere` or the optional credentials in `global.existingSecret`. `backoffLimit: 0`, `activeDeadlineSeconds` default 43200. The replayer never deletes from `raw-b`. |
| `portalWeb` admin port | portal-web exposes `ADMIN_PORT` (9090) as container port `admin` and carries the `jammy.io/scrape` annotations. The `jammy-platform-ingress` policy already admits the monitoring namespace to port `admin`. Probes stay on `/healthz`; switch to the admin `/readyz` and `/livez` after the image with the admin listener is live. |
| `dispatcher.env.LEASE_MODE` | Choose `disabled` or `dynamodb`. DynamoDB mode also requires `LEASE_TABLE` and `LEASE_AUTO_ACQUIRE`. |
| `dispatcher.env.ALLOCATION_MODE` | Defaults to `proportional`. Set `ranking` to compute the curtailment ranking and allocate in rank order. |
| `operator-dashboard.enabled` | Defaults to `false`. Enable it with `instruction-api.enabled: true`. |
| `evt-relay.enabled` | Defaults to `false`. Publishes main-database changes to the `evt-*` JetStream streams and requires the `0007_evt_relay_cursor` migration. `evt-relay.replicas` must be 1 and the Deployment uses `Recreate`. It has no Service or PDB. `evt-relay.env` sets `DB_POOL_MAX` (`2`), `EVT_SUBJECT_SITE` (`a`), and `EVT_CREATE_STREAMS` (`false`). |
| `global.otlpEndpoint` | Optional OTLP exporter endpoint. |
| `global.monitoringNamespace` | Namespace where Alloy runs. Defaults to `monitoring`. |

Create the namespace and prepare the Secret before installation. The Secret uses `DATABASE_URL` for database users, `HMAC_KEYS` for the instruction API key map, and `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` when supplying AWS credentials through the chart. AWS keys may be omitted when the SDK obtains credentials through another provider. Prepare the `ghcr-pull` dockerconfigjson Secret in the same namespace for private image pulls.

The chart supplies the mode, stream names, probe ports, and standard Secret references. Use each service's `env` map for settings in [ENV.md](https://github.com/cloud4-final/jammy-application/blob/main/contracts/ENV.md), and its `resources` map to size each workload for the site. Default Services are ClusterIP. To expose `instruction-api` or an ingest instance externally, set its `service.type` to `NodePort` and optionally set `service.nodePort`. Admin probes and Alloy scrapes use pod port 9090. The ingress NetworkPolicy allows API port 8080 and allows pods in `global.monitoringNamespace` to reach admin port 9090.

## Shutdown

Services with an HTTP port (ingest, instruction-api, operator-dashboard) sleep 5 seconds in a `preStop` hook so endpoints drain before `SIGTERM`, and use a 35-second termination grace period. Other services keep 30 seconds. `ingest`, per-stream `archiver` instances and `evt-relay` use the `Recreate` strategy. `portal-publisher` shares a Kubernetes Lease and rolls with `maxSurge: 1` and `maxUnavailable: 0`. When `instruction-api.replicas` is greater than 1, it rolls with `maxSurge: 1` and `maxUnavailable: 0`, and prefers distinct hostnames unless `spread: true` is set.

## Stream replicas and memory

Set JetStream stream settings through `ingest.jetstream`, not `ingest.env`. The chart renders `JS_REPLICAS` for JetStream ingest and renders `QUARANTINE_REPLICAS`, `QUARANTINE_MAX_AGE` and `QUARANTINE_MAX_BYTES` only when the matching `ingest.jetstream.quarantine` value is set. The chart default is one replica; `values-split.yaml` sets three. Enable R3 in other site overlays:

```yaml
ingest:
  jetstream: {replicas: 3, quarantine: {maxBytes: 1GiB}}
  env: {JS_MAX_BYTES: 7GiB}
```

`site-a.yaml` runs every service, including both ingest instances, on the shared 3-server `NATS_URL` with `NATS_DONT_RANDOMIZE: "false"` on ingest (random server order). Ingest and archiver use `nodeSelector: {jammy.io/role: app}` and prefer their own instance node. Ingest uses preferred pod anti-affinity. Archiver uses `DoNotSchedule` spread on `jammy.io/host` and counts both stream deployments together. Label all Site A app nodes before applying. If only one host remains eligible, both archivers can run there. Pods already running there stay in place when a host returns until rescheduled.

`values-split.yaml` is the only profile that still reads each ingest instance's `NATS_URL` from `NATS_URL_A1` or `NATS_URL_A2` in `global.existingSecret` and sets `NATS_DONT_RANDOMIZE: "true"` on ingest only. List the instance's preferred NATS server first and the peers after it for failover. Processor, archiver, dispatcher and `evt-relay` keep the shared `NATS_URL` with random server order.

Each R3 stream is stored on every NATS server. With two ingest instances, keep `2×JS_MAX_BYTES + 2×QUARANTINE_MAX_BYTES` well below the per-server `max_storage`. Otherwise stream creation fails and ingest stays not ready.

Go pipeline services set `GOMEMLIMIT` from `goMemLimit` (ingest `1800MiB` with a `2Gi` limit, processor and archiver `900MiB` with a `1Gi` limit). Keep it below the container memory limit when resizing.

### Site A raw Interest retention

Site A expects `raw-a1` and `raw-a2` to use Interest retention with discard-old, 6 GiB and 6 hours per stream. The chart passes these settings to ingest-go and the stream owner applies them in JetStream. Ingest reports mismatches on existing streams and requires the owner to provision a missing Interest stream.

Before switching retention or recreating either stream, pause publishing and verify both `archiver` and `processor` durable pull consumers on that stream. For a new stream, the owner must provision it, then provision both durables before allowing ingest to publish. Use `nats stream info <stream> --json` to verify the stream configuration and `nats consumer info <stream> <durable> --json` for each durable. Use explicit ACK and the matching raw subject (`jammy.raw.raw-a1` or `jammy.raw.raw-a2`). When switching an existing stream, verify the durable ACK positions and pending backlog before and after the switch, and keep a verified recovery point.

With Interest, JetStream can acknowledge a publish even when no durable matches the subject and the message is immediately discarded. A matching message is eligible for removal after all interested consumers acknowledge it. The 6 GiB discard-old and 6-hour limits can also remove unacknowledged records. Keep both durables across consumer restarts. Ingest checks both at startup and during readiness checks, so its NATS credentials must be allowed to query consumer info. The checks are periodic. Pause producer traffic before deleting or recreating any stream or durable.

## Per-stream archiver instances

By default (`archiver.instances: []`), the chart runs a single `archiver` Deployment subscribed to all `ingest.instances` streams. In `jetstream` mode, set `archiver.instances` (each entry with `name`, `stream`, and optional `nodeSelector` merged over `archiver.nodeSelector`) to run one `archiver-<name>` Deployment (`strategy: Recreate`), Service, and PDB per stream. Every `ingest.instances` stream must be covered exactly once.

## Archiver on AWS S3 with Roles Anywhere

`archiver.aws.rolesAnywhere` takes the same keys as `dispatcher.aws.rolesAnywhere`. When enabled, the chart mounts the credential process configuration and certificate Secret, sets `AWS_CONFIG_FILE` and `AWS_PROFILE`, and uses the SDK credential chain for the AWS client. Use an archiver image that bundles `aws_signing_helper`.

- **AWS as the primary store:** set `global.archive.store: aws`. `deploy/helm/site-values/site-b.yaml` contains the disabled Site B DR example.
- **Garage primary with an AWS copy:** enable `archiver.secondary`, set its region, bucket, and IAM-approved prefix, and use the Go archiver. Set the primary Garage endpoint and Secret in `global.s3`. The chart supplies the Garage keys only to the primary client through `S3_PRIMARY_*` and keeps the existing Garage CA. Leave the secondary endpoint and static credential Secret empty. Set `archiver.aws.rolesAnywhere.certSecretName` to the dedicated archiver certificate Secret.

The current secondary uploader copies new Parquet objects. Manifests, seal files, and backfill require an additional copy procedure for settlement recovery. Test secondary backlog permissions and alert on backlog age and capacity before enabling dual write. A full or unwritable backlog can stop primary flushes.

### Replayer lease credentials

`replayer.aws.rolesAnywhere` is optional. Set `enabled`, the digest of a replayer image containing `aws_signing_helper`, `region`, `trustAnchorArn`, `profileArn`, `roleArn`, and `certSecretName` in the private Site B values. The role needs only `dynamodb:GetItem` on `jammy-lease` for `lease_id=db-primary` (or the configured lease key). Use a dedicated certificate Secret in the Job namespace, with `tls.crt` and `tls.key`. Keep it separate from the replay signing and NATS Secrets.

For the isolated Site B trial, render `templates/aws-config.yaml` and `templates/job-replayer.yaml` together into namespace `jammy`, with `replayer.nodeSelector` targeting `app-b2`. Compare the render against the baseline and select only the replayer Job and its `<release>-replayer-aws` ConfigMap for the trial. First verify the lease read with an empty trial stream. Then add the approved trial batch, run once, and rerun using the same trial stream, consumer and receipts bucket to check that A accepts it only once. Remove the completed trial Job between runs so the next run creates a new Job.

## Enable archiver dual write

Use a Go archiver image that supports `ARCHIVE_SECONDARY_ENABLED` and configure
`global.nats` with a JetStream connection for the secondary queue. Before enabling, confirm the destination
AWS S3 bucket and region with 홍석현, and obtain AWS credentials authorized to
write and inspect objects under the destination prefix. The primary Garage
Secret must already contain both access keys. Enabling dual write exposes those
keys to the archiver as `S3_PRIMARY_ACCESS_KEY_ID` and
`S3_PRIMARY_SECRET_ACCESS_KEY`.

For [Roles Anywhere](#archiver-on-aws-s3-with-roles-anywhere), enable
`archiver.aws.rolesAnywhere.enabled` and set `archiver.aws.rolesAnywhere.certSecretName`
to an archiver certificate Secret separate from the dispatcher's Secret.
Leave `archiver.secondary.existingSecret` and `archiver.secondary.endpoint`
empty. The chart mounts the `credential_process` configuration and certificate
Secret. Use a Go archiver image that bundles `aws_signing_helper`. Set
`archiver.secondary.prefix` to the IAM-approved object prefix in the private
Site A overrides.

For AWS environment credentials, create a dedicated Kubernetes Secret in the
release namespace and set `archiver.secondary.existingSecret` to its name.
Store `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in that Secret and include
`AWS_SESSION_TOKEN` for temporary credentials. Use a different Secret from the
primary S3 Secret. For SDK providers such as web identity, omit
`archiver.secondary.existingSecret` and configure the provider's integration
separately.

The following site override shows the AWS environment credentials option.

```yaml
archiver:
  secondary:
    enabled: true
    region: ap-northeast-2
    bucket: your-archive-bucket
    existingSecret: archiver-secondary-aws
```

Leave `endpoint` empty for the AWS regional endpoint. An empty `prefix`
inherits `global.s3.prefix`. Use that default only if the AWS role grants
access to the inherited prefix. Defaults are `forcePathStyle: false`,
`storageClass: STANDARD`, `stream: archive-secondary-<site>`,
`maxBytes: 1GiB`, `cacheBytes: 256MiB`, and `concurrency: 2`. Set
`cacheBytes: 0` to read objects from primary storage for every secondary upload. Review the
rendered archiver Deployments before an approved rollout.

After a new object is sealed, confirm that its expected key exists in both
stores and that `jammy_archiver_secondary_uploads_total{result="ok"}` increases
for the site. An idempotent replay can increase `result="skipped"`. Check that
`jammy_archiver_secondary_backlog_messages`,
`jammy_archiver_secondary_backlog_bytes`, and
`jammy_archiver_secondary_oldest_age_seconds` stay low or fall after delivery.
Confirm that `jammy_archiver_secondary_uploads_total{result="failed"}` stays
flat. The capacity alert compares backlog bytes with
`jetstream_stream_limit_bytes` for the same `site` and `stream_name`.

## Operator dashboard

Before enabling the dashboard, add these keys to the Secret named by `global.existingSecret`.

| Secret key | Value |
| --- | --- |
| `DASHBOARD_USERS` | JSON object mapping Basic auth usernames to passwords. |
| `DASHBOARD_HMAC_SECRET` | Dedicated signing secret for the dashboard. |
| `HMAC_KEYS` | Existing instruction API key map. Preserve its entries and add `"dashboard"` with the same value as `DASHBOARD_HMAC_SECRET`. When `dispatcher.env.SQS_QUEUE_URL` is set, the dispatcher also mounts it as `HMAC_KEYS_FILE` to verify the command router's signature on SQS messages; the router's key ID must be in this map. |

The dashboard receives the two dashboard keys as read-only files. The instruction API reads the key map at startup, so restart its Deployment after changing the key map on an existing installation.

Use the ClusterIP Service with a local port-forward. The example uses release `jammy-platform` in namespace `jammy`.

```sh
kubectl -n jammy port-forward svc/jammy-platform-operator-dashboard 8080:8080
```

Open `http://127.0.0.1:8080` and sign in with an account from `DASHBOARD_USERS`. The ranking view is populated by a dispatcher running in `ranking` mode.

## Staged ingest replay key rollout

Both `ingest-a1` and `ingest-a2` use `strategy: Recreate`. Setting `ingest.replayKeysSecret` rolls both Pods at the same time and interrupts intake. Roll out `jammy-replay-signing` one instance at a time:

1. Verify with `helm template` and `diff -u` that only `ingest-a1` changes when `replayKeysSecret` is set on the `a1` entry alone. Helm replaces the whole `ingest.instances` list, so the snippet repeats every field of the two entries in `site-a.yaml` and adds only `replayKeysSecret`:

```sh
diff -u \
  <(helm template jammy-platform deploy/helm/jammy-platform \
    -f deploy/helm/site-values/site-a.yaml \
    --set siteAResources.enabled=false \
    --set global.image.tag=0.1.0-1234567 \
    --set global.existingSecret=jammy-platform-secrets \
    --set global.s3.endpoint=http://s3-main:3900 \
    --set dispatcher.env.PLANT_GATEWAY_URL=http://jammy-load:8080) \
  <(helm template jammy-platform deploy/helm/jammy-platform \
    -f deploy/helm/site-values/site-a.yaml \
    -f <(cat <<'EOF'
ingest:
  instances:
    - name: a1
      stream: raw-a1
      replayKeysSecret: jammy-replay-signing
      preferredNodeSelector:
        jammy.io/ingest-instance: a1
      service:
        type: NodePort
        nodePort: 31801
    - name: a2
      stream: raw-a2
      preferredNodeSelector:
        jammy.io/ingest-instance: a2
      service:
        type: NodePort
        nodePort: 31802
EOF
) \
    --set siteAResources.enabled=false \
    --set global.image.tag=0.1.0-1234567 \
    --set global.existingSecret=jammy-platform-secrets \
    --set global.s3.endpoint=http://s3-main:3900 \
    --set dispatcher.env.PLANT_GATEWAY_URL=http://jammy-load:8080)
```

Expected diff (only `ingest-a1` receives `INGEST_REPLAY_KEYS_FILE`, the `replay-keys` `volumeMount`, and the `replay-keys` `volume`):

```diff
@@ -1542,6 +1542,8 @@
               value: "1800MiB"
             - name: HTTP_PORT
               value: "8080"
+            - name: INGEST_REPLAY_KEYS_FILE
+              value: "/var/run/jammy/replay/keys.json"
             - name: INGEST_STREAM
               value: "raw-a1"
             - name: JS_DISCARD
@@ -1573,9 +1575,15 @@
                   key: NATS_URL
           volumeMounts:
             - {name: tmp, mountPath: /tmp}
+            - {name: replay-keys, mountPath: /var/run/jammy/replay, readOnly: true}
       volumes:
         - name: tmp
           emptyDir: {}
+        - name: replay-keys
+          secret:
+            secretName: "jammy-replay-signing"
+            items:
+              - {key: REPLAY_HMAC_KEYS, path: keys.json}
```

2. Apply `replayKeysSecret: jammy-replay-signing` to `ingest.instances[0]` (`a1`) only and run `helm upgrade`.
3. Wait for `deploy/jammy-platform-ingest-a1` to become `Ready` and verify the mount without printing any secret contents:

```sh
kubectl -n jammy get deploy/jammy-platform-ingest-a1 -o jsonpath='{.spec.template.spec.volumes[?(@.name=="replay-keys")].secret.secretName}{"\n"}'
kubectl -n jammy exec deploy/jammy-platform-ingest-a1 -- test -s /var/run/jammy/replay/keys.json
```

Confirm sustained HTTP `202` responses on `ingest-a1` (for example via ingest access logs or `jammy_ingest_http_requests_total` / `202` status metrics) while `ingest-a2` continues serving uninterrupted.
4. Apply `replayKeysSecret: jammy-replay-signing` to `ingest.instances[1]` (`a2`), run `helm upgrade`, wait for `deploy/jammy-platform-ingest-a2` to become `Ready`, and run the same mount check and sustained `202` check on `ingest-a2`.
5. Optionally, once both instances are verified, move `replayKeysSecret: jammy-replay-signing` to the common `ingest.replayKeysSecret` field and remove the per-instance overrides (no Pod restart occurs because the rendered manifests are identical).

### Replay key rollback

Choose the procedure by where the key is set in the values file. Removing the key from an instance changes its pod template, so `helm upgrade` restarts that instance. With `Recreate`, intake on that instance stops until the new Pod is `Ready`. Both procedures use the example of rolling back `a1`. To roll back `a2`, swap `a1` and `a2`.

**Before the common field is used (steps 2 to 4, per-instance keys)**

1. Remove `replayKeysSecret` from the `a1` entry in `ingest.instances`. Leave the `a2` entry as it is.
2. Run `helm upgrade`. Only `ingest-a1` returns to the unmounted state. `ingest-a2` does not restart.

**After step 5 (common `ingest.replayKeysSecret` mounts both instances)**

1. Remove the common `ingest.replayKeysSecret` value, and in the same edit set `replayKeysSecret: jammy-replay-signing` (the Secret name used before) on the `a2` entry:

   ```yaml
   ingest:
     # replayKeysSecret is removed from this level
     instances:
       - name: a1
         # no replayKeysSecret
       - name: a2
         replayKeysSecret: jammy-replay-signing
   ```

   The snippet shows only the keys that change. Keep every other field of each entry, because Helm replaces the whole `instances` list.

2. Run `helm upgrade`. Only the `ingest-a1` mount disappears. `ingest-a2` renders the same as before and does not restart.

Removing only the common value unmounts both instances and restarts both Pods at the same time.

## Site A meter traces

Layer `deploy/helm/site-values/site-a-meter-traces.yaml` after the normal Site A values and preserve the existing Site A egress and CA values. The `siteAResources.meterTracingEnabled` switch enables OTLP traces for `ingest-a1`, processor and both Site A archivers. It uses the monitoring Alloy OTLP service and parent-based 10% sampling. These workloads continue to write logs to stdout. Before scheduling a trial, confirm that the Alloy OTLP Service has Ready endpoints and that an approved Grafana account can query Tempo.

Render the release against its current values before changing it. Expect rollouts for `ingest-a1`, processor and both archivers. The processor and archiver egress policies retain their existing rules and gain TCP 4317 only to Alloy pods in the configured monitoring namespace. During the trial, follow an existing test batch from ingest to consumer traces, then compare the DB processing receipt and Garage seal.

Roll back to the Helm revision before the trial or explicitly set `siteAResources.meterTracingEnabled=false` using the current release values. Omitting the overlay can leave the flag set when starting from captured values. Confirm the affected deployments return to Ready, the OTLP-only egress entries are removed, and ingest acceptance and archive queue progress return to the previous baseline.

## Install or render

This section is for a new install only. Flux manages the running sites; change them as described in the [operating README](../../../README.md#배포-명령). From the repository root, use the values in `deploy/helm/site-values/` and the private inputs listed in the [operating README](../../../README.md#클러스터-접근-kubeconfig).

```sh
helm upgrade --install jammy-platform deploy/helm/jammy-platform --namespace jammy \
  -f deploy/helm/site-values/site-a.yaml -f deploy/helm/site-values/site-a-portal.yaml \
  -f "$HOME/jammy-handover-secrets/site-A-platform-resources-values.yaml" \
  --set-string "global.image.tag=$IMAGE_TAG" \
  --set-string "global.s3.endpoint=$S3_ENDPOINT" \
  --set-string "dispatcher.env.PLANT_GATEWAY_URL=$PLANT_GATEWAY_URL" \
  --wait=watcher
kubectl -n jammy get deployments,pods,services
```

The Site A portal overlay also needs the `jammy-platform-portal-web` Secret (`PORTAL_USERS`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`) in `jammy` before this command.

For an image that supports the status card and asset map, set `portalWeb.publicStatusURL` to the approved receiver's HTTP(S) `/public/status` URL. Set `portalWeb.assetSitesConfigMapName` to the name of a ConfigMap in the portal namespace containing the `plants.json` key. The portal loads the map data at startup, so roll the portal after changing the file. An absent map ConfigMap leaves the map hidden and does not prevent the portal from starting. Leave the values empty to keep these features disabled. Before enabling, verify the source is reachable from the portal Pod and its response contains only public status fields.

Set `operator-dashboard.assetSitesConfigMapName` to show the same map in the operator console. It reads the same `plants.json` key from a ConfigMap in the release namespace and has the same startup and absence behavior.

Both portals sign their login cookie with a session key: 32 random bytes in base64. Set `portalWeb.sessionSecretName` to a Secret with the `PORTAL_SESSION_KEY` key, and `operator-dashboard.sessionSecretName` to a Secret with the `DASHBOARD_SESSION_KEY` key. Each Pod receives only its own key. Without a key each process makes its own, so a login works on one replica only and ends at a restart. Set the key before running more than one replica. A Pod does not start while the named Secret or key is missing. Changing a key signs everyone out.

Set `portalWeb.operatorConsoleURL` to the operator console address that browsers use, such as `http://127.0.0.1:18081` behind an SSH tunnel, to show the button that opens the operator console. The default is empty, which hides the button. Leave it empty on any portal reachable from the internet, because the public pages would expose the internal address. The operator console takes the reverse address from `operator-dashboard.env.BUSINESS_PORTAL_URL`.

Helm runs the migration Job before install and upgrade. To render instead, pass the same values and flags to `helm template`. Add `--show-only templates/job-migrate.yaml` to render just the Job, or `--set migrate.enabled=false` to render the workloads without the Job. Run the Job and wait for it to complete before applying the workloads.

## Verification

CI (`.github/workflows/ci.yml`) runs the unit tests, lints both profiles, and validates the full rendered resources against Kubernetes 1.37.2 schemas. The same checks locally, with the `helm-unittest` plugin and `kubeconform` installed:

```sh
helm unittest deploy/helm/jammy-platform
for arm in mvp split; do
  helm lint --strict deploy/helm/jammy-platform \
    -f deploy/helm/jammy-platform/values-$arm.yaml -f deploy/helm/jammy-platform/tests/site-values.yaml
  helm template jammy-platform deploy/helm/jammy-platform --namespace jammy \
    -f deploy/helm/jammy-platform/values-$arm.yaml -f deploy/helm/jammy-platform/tests/site-values.yaml |
    kubeconform -strict -summary -kubernetes-version 1.37.2
done
```
For a local cluster smoke, make the T3 Compose stack and the selected images available in Docker, then run `COMPOSE_DIR=/path/to/deploy/compose TAG=<published-tag> PLANT_GATEWAY_URL=<gateway-url> deploy/helm/k3d-smoke.sh`. It starts isolated Compose dependencies and k3d clusters, installs both profiles and waits for all app pods to become Ready. The smoke uses fixture credentials and deletes its own clusters and Compose volumes on exit.
