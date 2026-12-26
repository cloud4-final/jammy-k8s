{{- define "jammy.namespace" -}}
{{- if eq .Release.Namespace "default" -}}{{ .Values.global.namespace }}{{- else -}}{{ .Release.Namespace }}{{- end -}}
{{- end -}}

{{- define "jammy.name" -}}
{{- $prefixLength := int (sub 62 (len .component)) -}}
{{- printf "%s-%s" (.root.Release.Name | trunc $prefixLength | trimSuffix "-") .component -}}
{{- end -}}

{{- define "jammy.selector" -}}
app.kubernetes.io/name: jammy-platform
app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
app.kubernetes.io/component: {{ .component | quote }}
{{- end -}}

{{- define "jammy.image" -}}
{{- if .override -}}
  {{- if not (regexMatch "^[^[:space:]]+(:[0-9]+[.][0-9]+[.][0-9]+(-[a-f0-9]{7})?|@sha256:[a-f0-9]{64})$" .override) -}}
    {{- fail "image override must use a version, version-sha7, or sha256 digest" -}}
  {{- end -}}
  {{- .override -}}
{{- else -}}
{{- $tag := required "global.image.tag is required" .root.Values.global.image.tag -}}
{{- if not (regexMatch "^[0-9]+[.][0-9]+[.][0-9]+(-[a-f0-9]{7})?$" $tag) -}}
{{- fail "global.image.tag must be a version or version-sha7" -}}
{{- end -}}
{{- printf "%s/%s:%s" (.root.Values.global.image.registry | trimSuffix "/") .image $tag -}}
{{- end -}}
{{- end -}}

{{- define "jammy.security" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: [ALL]
{{- end -}}

{{- define "jammy.nodeLossTolerations" -}}
- key: node.kubernetes.io/not-ready
  operator: Exists
  effect: NoExecute
  tolerationSeconds: 30
- key: node.kubernetes.io/unreachable
  operator: Exists
  effect: NoExecute
  tolerationSeconds: 30
{{- end -}}

{{- define "jammy.podSettings" -}}
{{- with .serviceAccount }}
serviceAccountName: {{ . | quote }}
automountServiceAccountToken: true
{{- else }}
automountServiceAccountToken: false
{{- end }}
securityContext:
  runAsNonRoot: true
  seccompProfile:
    type: RuntimeDefault
  {{- if or .stageDir .awsRolesAnywhere }}
  fsGroup: 65532
  {{- end }}
{{- with .root.Values.global.imagePullSecrets }}
imagePullSecrets:
  {{- range . }}
  - name: {{ . | quote }}
  {{- end }}
{{- end }}
{{- with .nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- $tolerations := .app.tolerations -}}
{{- if hasKey . "tolerations" -}}
{{- $tolerations = .tolerations -}}
{{- end -}}
{{- with $tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}

{{- define "jammy.secretEnv" -}}
{{- $secretName := .secretName -}}
{{- if not $secretName -}}
  {{- $secretName = required "global.existingSecret is required for the enabled services" .global.existingSecret -}}
{{- end -}}
- name: {{ default .key .envKey }}
  valueFrom:
    secretKeyRef:
      name: {{ $secretName | quote }}
      key: {{ .key }}
      {{- if .optional }}
      optional: true
      {{- end }}
{{- end -}}

{{- define "jammy.validateSecretEnv" -}}
{{- range $key := list "DATABASE_URL" "HMAC_KEYS" "DASHBOARD_USERS" "DASHBOARD_HMAC_SECRET" "DASHBOARD_SESSION_KEY" "NATS_CREDS" "AWS_ACCESS_KEY_ID" "AWS_SECRET_ACCESS_KEY" "AWS_SESSION_TOKEN" "S3_PRIMARY_ACCESS_KEY_ID" "S3_PRIMARY_SECRET_ACCESS_KEY" }}
  {{- if hasKey $.env $key }}
    {{- fail (printf "%s.env.%s must be supplied through a Secret" $.service $key) }}
  {{- end }}
{{- end }}
{{- end -}}

{{- define "jammy.httpPort" -}}8080{{- end -}}
{{- define "jammy.adminPort" -}}9090{{- end -}}
{{- define "jammy.portalCopyPort" -}}8081{{- end -}}

{{- define "jammy.serviceCapabilities" -}}
{{- $services := dict
  "ingest" (dict "pipeline" true "http" true)
  "processor" (dict "pipeline" true "database" true)
  "archiver" (dict "pipeline" true "s3" true)
  "instruction-api" (dict "database" true "hmac" true "http" true)
  "operator-dashboard" (dict "database" true "http" true "dashboard" true)
  "dispatcher" (dict "database" true)
  "portal-publisher" (dict "database" true "s3" true)
  "evt-relay" (dict "database" true "nats" true)
-}}
{{- index $services . | toJson -}}
{{- end -}}

{{- /* The secondary AWS helper needs public roots even when Garage sets AWS_CA_BUNDLE. */ -}}
{{- define "jammy.dispatcherAwsConfig" -}}
[{{ if eq .profile "default" }}default{{ else }}profile {{ .profile }}{{ end }}]
region = {{ .region }}
credential_process = {{ if .useSystemTrust }}AWS_CA_BUNDLE= {{ end }}{{ .helperPath }} credential-process --certificate {{ .certMountPath }}/tls.crt --private-key {{ .certMountPath }}/tls.key --trust-anchor-arn {{ .trustAnchorArn }} --profile-arn {{ .profileArn }} --role-arn {{ .roleArn }}
{{- end -}}

{{- define "jammy.workload" -}}
{{- $root := .root -}}
{{- $global := $root.Values.global -}}
{{- $svc := .service -}}
{{- $app := .app -}}
{{- $natsUrlSecretKey := default $global.nats.urlSecretKey .natsUrlSecretKey -}}
{{- $capabilities := include "jammy.serviceCapabilities" $svc | fromJson -}}
{{- $pipeline := $capabilities.pipeline -}}
{{- $jetstream := and $pipeline (eq $global.pipelineMode "jetstream") -}}
{{- /* Ingest reads the site lease when either lease gate is on. Instance env wins over ingest.env. */ -}}
{{- $mergedEnv := mergeOverwrite (deepCopy $app.env) (default dict .instanceEnv) -}}
{{- $leaseGate := and (eq $svc "ingest") (or (eq (toString $mergedEnv.INGEST_LEASE_GATE) "true") (eq (toString $mergedEnv.INGEST_FLEX_ACTIVE_LEASE) "true")) -}}
{{- $database := or $capabilities.database (and $pipeline (not $jetstream)) $leaseGate -}}
{{- $awsPortal := and (eq $svc "portal-publisher") (default false (get (default dict $app.awsPortal) "enabled")) -}}
{{- $awsPortalOnly := and $awsPortal (default false (get (default dict $app.awsPortal) "awsOnly")) -}}
{{- $s3 := and $capabilities.s3 (not $awsPortalOnly) -}}
{{- $archiveAws := and (eq $svc "archiver") (eq (toString $global.archive.store) "aws") -}}
{{- $secondary := $root.Values.archiver.secondary -}}
{{- $dualWrite := and (eq $svc "archiver") $secondary.enabled -}}
{{- $s3Secret := $global.s3.existingSecret -}}
{{- $s3Ca := and $s3 $global.s3.caConfigMap (not $archiveAws) -}}
{{- /* The dispatcher verifies the command router's signature on SQS messages with the instruction-api keys. */ -}}
{{- $hmac := or $capabilities.hmac (and (eq $svc "dispatcher") (not (empty $app.env.SQS_QUEUE_URL))) -}}
{{- $dashboard := $capabilities.dashboard -}}
{{- $controlEvents := $global.controlEvents.enabled -}}
{{- $dispatcherEvents := and $controlEvents (eq $svc "dispatcher") -}}
{{- $nats := or $jetstream $dispatcherEvents $capabilities.nats $dualWrite -}}
{{- $natsCreds := and $nats $global.nats.existingSecret -}}
{{- $http := $capabilities.http -}}
{{- $dispatcherHA := and (eq $svc "dispatcher") (gt (int $app.replicas) 1) -}}
{{- /* dispatcher and archiver opt in to IAM Roles Anywhere with their own <service>.aws.rolesAnywhere. */ -}}
{{- $roles := dict -}}
{{- if has $svc (list "dispatcher" "archiver" "portal-publisher") }}
  {{- $roles = default dict (get (default dict (index $root.Values $svc).aws) "rolesAnywhere") -}}
{{- end }}
{{- $useSystemTrust := or $dualWrite (eq $svc "portal-publisher") -}}
{{- $awsRolesAnywhere := default false $roles.enabled -}}
{{- $imageOverride := default "" $app.image -}}
{{- $ingestReplayKeysSecret := "" -}}
{{- if eq $svc "ingest" -}}
  {{- $ingestReplayKeysSecret = default "" (default $app.replayKeysSecret .replayKeysSecret) -}}
{{- end -}}
{{- $apiHA := and (eq $svc "instruction-api") (gt (int $app.replicas) 1) -}}
{{- $image := $svc -}}
{{- if $pipeline }}
  {{- $image = printf "%s-%s" $svc $app.impl }}
{{- end }}
{{- $httpPort := include "jammy.httpPort" . -}}
{{- $adminPort := include "jammy.adminPort" . -}}
{{- $env := deepCopy $mergedEnv -}}
{{- if and $root.Values.siteAResources.meterTracingEnabled (or (eq .component "ingest-a1") (has $svc (list "processor" "archiver"))) -}}
  {{- $_ := set $env "OTEL_EXPORTER_OTLP_ENDPOINT" (printf "http://alloy-otlp.%s.svc.cluster.local:4317" $global.monitoringNamespace) -}}
  {{- $_ := set $env "OTEL_LOGS_EXPORTER" "none" -}}
  {{- $_ := set $env "OTEL_TRACES_SAMPLER" "parentbased_traceidratio" -}}
  {{- $_ := set $env "OTEL_TRACES_SAMPLER_ARG" "0.1" -}}
{{- end -}}
{{- if $awsRolesAnywhere -}}
  {{- range $key := list "AWS_ACCESS_KEY_ID" "AWS_SECRET_ACCESS_KEY" "AWS_SESSION_TOKEN" "AWS_ROLE_ARN" "AWS_WEB_IDENTITY_TOKEN_FILE" "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI" "AWS_CONTAINER_CREDENTIALS_FULL_URI" -}}
    {{- if hasKey $env $key -}}
      {{- fail (printf "%s.env.%s conflicts with Roles Anywhere" $svc $key) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- include "jammy.validateSecretEnv" (dict "service" $svc "env" $env) -}}
{{- if and (hasKey $env "SHUTDOWN_TIMEOUT_SECONDS") (not (regexMatch "^0*([0-9]|[12][0-9])$" (toString $env.SHUTDOWN_TIMEOUT_SECONDS))) -}}
  {{- fail (printf "%s.env.SHUTDOWN_TIMEOUT_SECONDS must be an integer from 0 to 29" $svc) -}}
{{- end -}}
{{- if eq $svc "ingest" }}
  {{- range $key := list "JS_REPLICAS" "JS_RETENTION" "JS_DISCARD" "QUARANTINE_REPLICAS" "QUARANTINE_MAX_AGE" "QUARANTINE_MAX_BYTES" }}
    {{- if hasKey $env $key }}
      {{- fail (printf "set %s through ingest.jetstream, not ingest.env" $key) }}
    {{- end }}
  {{- end }}
{{- end }}
{{- if and $pipeline $app.goMemLimit }}
  {{- $_ := set $env "GOMEMLIMIT" $app.goMemLimit }}
{{- end }}
{{- $_ := set $env "ADMIN_PORT" $adminPort -}}
{{- if has $svc (list "ingest" "processor") }}
  {{- with $global.gateMaxPast }}
    {{- if not (hasKey $env "GATE_MAX_PAST") }}
      {{- $_ := set $env "GATE_MAX_PAST" . }}
    {{- end }}
  {{- end }}
{{- end }}
{{- if has $svc (list "dispatcher" "instruction-api") }}
  {{- range $key, $field := dict "LEASE_FENCE_SECONDS" "fenceSeconds" "LEASE_TTL_SECONDS" "ttlSeconds" }}
    {{- $shared := default (get (default dict $global.lease) $field) (get $root.Values.dispatcher.env $key) }}
    {{- if $shared }}
      {{- $_ := set $env $key $shared }}
    {{- end }}
  {{- end }}
{{- end }}
{{- $_ := set $env "OTEL_RESOURCE_ATTRIBUTES" (printf "service.version=%s,deployment.environment=%s" $global.image.tag $global.environment) -}}
{{- if $http }}
  {{- $_ := set $env "HTTP_PORT" $httpPort }}
{{- end }}
{{- if $pipeline }}
  {{- $_ := set $env "PIPELINE_MODE" $global.pipelineMode }}
{{- end }}
{{- if $jetstream }}
  {{- if not $natsUrlSecretKey }}
    {{- $_ := set $env "NATS_URL" (required "global.nats.url is required in jetstream mode" $global.nats.url) }}
  {{- else }}
    {{- $_ := unset $env "NATS_URL" }}
  {{- end }}
  {{- if eq $svc "ingest" }}
    {{- $_ := set $env "INGEST_STREAM" (required "each ingest instance needs a stream in jetstream mode" .stream) }}
    {{- $js := $app.jetstream }}
    {{- $_ := set $env "JS_REPLICAS" $js.replicas }}
    {{- with $js.retention }}
      {{- $_ := set $env "JS_RETENTION" . }}
    {{- end }}
    {{- with $js.discard }}
      {{- $_ := set $env "JS_DISCARD" . }}
    {{- end }}
    {{- with $js.maxAge }}
      {{- if not (hasKey $env "JS_MAX_AGE") }}
        {{- $_ := set $env "JS_MAX_AGE" . }}
      {{- end }}
    {{- end }}
    {{- with $js.maxBytes }}
      {{- if not (hasKey $env "JS_MAX_BYTES") }}
        {{- $_ := set $env "JS_MAX_BYTES" . }}
      {{- end }}
    {{- end }}
    {{- with $js.quarantine.replicas }}
      {{- $_ := set $env "QUARANTINE_REPLICAS" . }}
    {{- end }}
    {{- with $js.quarantine.maxAge }}
      {{- $_ := set $env "QUARANTINE_MAX_AGE" . }}
    {{- end }}
    {{- with $js.quarantine.maxBytes }}
      {{- $_ := set $env "QUARANTINE_MAX_BYTES" . }}
    {{- end }}
  {{- else if .stream }}
    {{- $_ := set $env "NATS_STREAMS" .stream }}
  {{- else }}
    {{- $streams := list }}
    {{- range $root.Values.ingest.instances }}
      {{- $streams = append $streams (required "each ingest instance needs a stream in jetstream mode" .stream) }}
    {{- end }}
    {{- $_ := set $env "NATS_STREAMS" (join "," $streams) }}
  {{- end }}
{{- end }}
{{- if or $capabilities.nats (and $dualWrite (not $jetstream)) }}
  {{- if not $natsUrlSecretKey }}
    {{- $_ := set $env "NATS_URL" (required (printf "global.nats.url is required for %s" $svc) $global.nats.url) }}
  {{- else }}
    {{- $_ := unset $env "NATS_URL" }}
  {{- end }}
{{- end }}
{{- if and $controlEvents (has $svc (list "instruction-api" "dispatcher")) }}
  {{- $_ := set $env "CONTROL_EVENTS_ENABLED" "true" }}
{{- end }}
{{- if and $global.writeFence (or (eq $svc "instruction-api") (eq $svc "processor") (and (eq $svc "ingest") (not $jetstream))) }}
  {{- if not (hasKey $env "WRITE_FENCE") }}
    {{- $_ := set $env "WRITE_FENCE" "true" }}
  {{- end }}
{{- end }}
{{- if $dispatcherEvents }}
  {{- if not $natsUrlSecretKey }}
    {{- $_ := set $env "NATS_URL" (required "global.nats.url is required when global.controlEvents.enabled" $global.nats.url) }}
  {{- else }}
    {{- $_ := unset $env "NATS_URL" }}
  {{- end }}
  {{- $_ := set $env "CONTROL_EVENTS_STREAM" (default (printf "control-%s" $global.siteId) $global.controlEvents.stream) }}
  {{- with $global.controlEvents.replicas }}
    {{- $_ := set $env "CONTROL_EVENTS_REPLICAS" . }}
  {{- end }}
  {{- with $global.controlEvents.maxAge }}
    {{- $_ := set $env "CONTROL_EVENTS_MAX_AGE" . }}
  {{- end }}
  {{- with $global.controlEvents.maxBytes }}
    {{- $_ := set $env "CONTROL_EVENTS_MAX_BYTES" . }}
  {{- end }}
{{- end }}
{{- if $natsCreds }}
  {{- $_ := set $env "NATS_CREDS_FILE" "/var/run/jammy/nats/credentials" }}
{{- end }}
{{- if $s3 }}
  {{- if and (eq $svc "portal-publisher") $awsPortal }}
    {{- with $global.s3.bucket }}
      {{- $_ := set $env "S3_BUCKET" . }}
    {{- else }}
      {{- $_ := unset $env "S3_BUCKET" }}
    {{- end }}
  {{- else }}
    {{- $_ := set $env "S3_BUCKET" (required "global.s3.bucket is required for S3 services" $global.s3.bucket) }}
  {{- end }}
  {{- with $global.s3.prefix }}
    {{- $_ := set $env "S3_PREFIX" . }}
  {{- else }}
    {{- $_ := unset $env "S3_PREFIX" }}
  {{- end }}
  {{- if and $global.s3.endpoint (not $archiveAws) }}
    {{- $_ := set $env "S3_ENDPOINT" $global.s3.endpoint }}
  {{- else }}
    {{- $_ := unset $env "S3_ENDPOINT" }}
  {{- end }}
  {{- $_ := set $env "S3_REGION" (ternary $global.archive.region $global.s3.region $archiveAws) }}
  {{- $_ := set $env "S3_FORCE_PATH_STYLE" (ternary false $global.s3.forcePathStyle $archiveAws) }}
  {{- if $s3Ca }}
    {{- $_ := set $env "AWS_CA_BUNDLE" "/var/run/jammy/s3-ca/ca.crt" }}
  {{- end }}
{{- end }}
{{- if eq $svc "dispatcher" }}
  {{- if and (hasKey $env "ALLOCATION_MODE") (not (has $env.ALLOCATION_MODE (list "proportional" "ranking"))) }}
    {{- fail "dispatcher.env.ALLOCATION_MODE must be proportional or ranking" }}
  {{- end }}
  {{- $mode := required "dispatcher.env.LEASE_MODE is required" $app.env.LEASE_MODE }}
  {{- if not (has $mode (list "disabled" "dynamodb")) }}
    {{- fail "dispatcher.env.LEASE_MODE must be disabled or dynamodb" }}
  {{- end }}
  {{- $_ := required "dispatcher.env.PLANT_GATEWAY_URL is required" $app.env.PLANT_GATEWAY_URL }}
  {{- if eq $mode "dynamodb" }}
    {{- $_ := required "dispatcher.env.LEASE_TABLE is required in dynamodb mode" $app.env.LEASE_TABLE }}
    {{- if not (has (toString $app.env.LEASE_AUTO_ACQUIRE) (list "true" "false")) }}
      {{- fail "dispatcher.env.LEASE_AUTO_ACQUIRE must be true or false in dynamodb mode" }}
    {{- end }}
  {{- end }}
{{- end }}
{{- if $hmac }}
  {{- $_ := set $env "HMAC_KEYS_FILE" "/var/run/jammy/hmac/keys.json" }}
{{- end }}
{{- if $ingestReplayKeysSecret }}
  {{- $_ := set $env "INGEST_REPLAY_KEYS_FILE" "/var/run/jammy/replay/keys.json" }}
{{- end }}
{{- if $dashboard }}
  {{- if not (index $root.Values "instruction-api").enabled }}
    {{- fail "operator-dashboard requires instruction-api" }}
  {{- end }}
  {{- $upstream := include "jammy.name" (dict "root" $root "component" "instruction-api") }}
  {{- $_ := set $env "INSTRUCTION_API_URL" (printf "http://%s:%s" $upstream $httpPort) }}
  {{- $_ := set $env "DASHBOARD_USERS_FILE" "/var/run/jammy/dashboard/users.json" }}
  {{- $_ := set $env "DASHBOARD_HMAC_SECRET_FILE" "/var/run/jammy/dashboard/hmac-secret" }}
  {{- if $app.assetSitesConfigMapName }}
    {{- $_ := set $env "DASHBOARD_ASSET_SITES_FILE" "/var/run/jammy/dashboard-sites/plants.json" }}
  {{- end }}
  {{- if $app.settlementLineageSecretName }}
    {{- $_ := set $env "DASHBOARD_OPENMETADATA_PASSWORD_FILE" "/var/run/jammy/settlement-lineage/password" }}
    {{- $_ := set $env "SSL_CERT_FILE" "/var/run/jammy/settlement-lineage/ca-bundle.pem" }}
  {{- end }}
  {{- if $app.flexScheduleSecretName }}
    {{- $_ := set $env "DASHBOARD_FLEX_TOKEN_FILE" "/var/run/jammy/flex-schedules/token" }}
    {{- $_ := set $env "SSL_CERT_FILE" "/var/run/jammy/flex-schedules/ca-bundle.pem" }}
  {{- end }}
{{- end }}
{{- $stageDir := "" -}}
{{- if eq $svc "archiver" }}
  {{- $stageDir = default "/stage" $app.env.STAGE_DIR }}
  {{- $_ := set $env "STAGE_DIR" $stageDir }}
{{- end }}
{{- if $dualWrite }}
  {{- if and $secondary.existingSecret (eq $secondary.existingSecret (default $global.existingSecret $s3Secret)) }}
    {{- fail "archiver.secondary.existingSecret must differ from the primary S3 Secret" }}
  {{- end }}
  {{- $_ := set $env "ARCHIVE_SECONDARY_ENABLED" true }}
  {{- $_ := set $env "S3_SECONDARY_REGION" $secondary.region }}
  {{- $_ := set $env "S3_SECONDARY_BUCKET" $secondary.bucket }}
  {{- $_ := set $env "S3_SECONDARY_ENDPOINT" $secondary.endpoint }}
  {{- $_ := set $env "S3_SECONDARY_FORCE_PATH_STYLE" $secondary.forcePathStyle }}
  {{- $_ := set $env "S3_SECONDARY_STORAGE_CLASS" $secondary.storageClass }}
  {{- $_ := set $env "ARCHIVE_SECONDARY_MAX_BYTES" (ternary $secondary.maxBytes (int64 $secondary.maxBytes) (kindIs "string" $secondary.maxBytes)) }}
  {{- $_ := set $env "ARCHIVE_SECONDARY_CACHE_BYTES" (ternary $secondary.cacheBytes (int64 $secondary.cacheBytes) (kindIs "string" $secondary.cacheBytes)) }}
  {{- $_ := set $env "ARCHIVE_SECONDARY_CONCURRENCY" $secondary.concurrency }}
  {{- with $secondary.prefix }}
    {{- $_ := set $env "S3_SECONDARY_PREFIX" . }}
  {{- end }}
  {{- with $secondary.stream }}
    {{- $_ := set $env "ARCHIVE_SECONDARY_STREAM" . }}
  {{- end }}
{{- end }}
{{- if $awsPortalOnly }}
  {{- range $key := list "S3_BUCKET" "S3_PREFIX" "S3_ENDPOINT" "S3_REGION" "S3_FORCE_PATH_STYLE" "AWS_CA_BUNDLE" }}
    {{- $_ := unset $env $key }}
    {{- $_ := unset $env (printf "%s_FILE" $key) }}
  {{- end }}
{{- end }}
{{- if and (eq $svc "portal-publisher") $root.Values.portalWeb.awsCopyFallback }}
  {{- $_ := set $env "PORTAL_RELAY_ADDR" (printf "0.0.0.0:%s" (include "jammy.portalCopyPort" $root)) }}
{{- end }}
{{- if $awsPortal }}
  {{- if not $awsRolesAnywhere }}
    {{- fail "portal-publisher.awsPortal requires portal-publisher.aws.rolesAnywhere.enabled" }}
  {{- end }}
  {{- $_ := set $env "PORTAL_AWS_BUCKET" (required "portal-publisher.awsPortal.bucket is required" $app.awsPortal.bucket) }}
  {{- $_ := set $env "PORTAL_AWS_REGION" (required "portal-publisher.awsPortal.region is required" $app.awsPortal.region) }}
  {{- $_ := set $env "PORTAL_AWS_LEASE_TABLE" (required "portal-publisher.awsPortal.leaseTable is required" $app.awsPortal.leaseTable) }}
  {{- $_ := set $env "PORTAL_AWS_LEASE_HOLDER" (required "portal-publisher.awsPortal.leaseHolder is required" $app.awsPortal.leaseHolder) }}
  {{- $_ := set $env "PORTAL_AWS_PROFILE" $roles.profile }}
{{- end }}
{{- $lease := and (eq $svc "dispatcher") (eq (toString $app.env.LEASE_MODE) "dynamodb") -}}
{{- if $awsRolesAnywhere }}
  {{- if and (eq $svc "dispatcher") (not (or $lease $app.env.SQS_QUEUE_URL)) }}
    {{- fail "dispatcher.aws.rolesAnywhere requires DynamoDB lease or SQS" }}
  {{- end }}
  {{- if and (eq $svc "archiver") (not (or $archiveAws $dualWrite)) }}
    {{- fail "archiver.aws.rolesAnywhere requires global.archive.store aws or archiver.secondary.enabled" }}
  {{- end }}
  {{- if and (eq $svc "portal-publisher") (not $awsPortal) }}
    {{- fail "portal-publisher.aws.rolesAnywhere requires portal-publisher.awsPortal.enabled" }}
  {{- end }}
  {{- if $dualWrite }}
    {{- if $archiveAws }}
      {{- fail "archiver Roles Anywhere with dual write requires Garage as the primary store" }}
    {{- end }}
    {{- if ne $app.impl "go" }}
      {{- fail "archiver Roles Anywhere with dual write requires archiver.impl go" }}
    {{- end }}
    {{- if not (and $global.s3.endpoint $s3Secret) }}
      {{- fail "archiver Roles Anywhere with dual write requires the primary Garage endpoint and S3 Secret" }}
    {{- end }}
    {{- if $secondary.existingSecret }}
      {{- fail "archiver.secondary.existingSecret conflicts with Roles Anywhere" }}
    {{- end }}
    {{- if $secondary.endpoint }}
      {{- fail "archiver Roles Anywhere with dual write uses the regional AWS endpoint" }}
    {{- end }}
    {{- if eq $roles.certSecretName $root.Values.dispatcher.aws.rolesAnywhere.certSecretName }}
      {{- fail "archiver Roles Anywhere with dual write requires a certificate Secret separate from dispatcher" }}
    {{- end }}
  {{- end }}
  {{- if or (hasPrefix (printf "%s/" $roles.configMountPath) (printf "%s/" $roles.certMountPath)) (hasPrefix (printf "%s/" $roles.certMountPath) (printf "%s/" $roles.configMountPath)) }}
    {{- fail (printf "%s AWS config and certificate mount paths must not overlap" $svc) }}
  {{- end }}
  {{- $_ := set $env "AWS_REGION" $roles.region }}
  {{- $_ := set $env "AWS_PROFILE" $roles.profile }}
  {{- $_ := set $env "AWS_CONFIG_FILE" (printf "%s/config" $roles.configMountPath) }}
  {{- $_ := set $env "AWS_SHARED_CREDENTIALS_FILE" "/dev/null" }}
  {{- $_ := set $env "AWS_EC2_METADATA_DISABLED" "true" }}
  {{- $imageOverride = $roles.image }}
{{- end }}
{{- $leaderElection := has $svc (list "portal-publisher") -}}
{{- $serviceAccount := "" -}}
{{- if $leaderElection }}
  {{- $serviceAccount = include "jammy.name" . }}
  {{- $_ := set $env "LEADER_ELECTION" "kubernetes" }}
  {{- $_ := set $env "LEADER_ELECTION_LEASE" (include "jammy.name" .) }}
{{- end }}
{{- $tolerations := concat (default list $app.tolerations) (include "jammy.nodeLossTolerations" . | fromYamlArray) -}}
{{- $priorityClass := "" -}}
{{- if has $svc (list "instruction-api" "dispatcher") }}
  {{- $priorityClass = "jammy-control" }}
{{- else if has $svc (list "ingest" "processor" "archiver") }}
  {{- $priorityClass = "jammy-data" }}
{{- end }}
{{- with $app.priorityClassName }}
  {{- $priorityClass = . }}
{{- end }}
{{- if and (eq $svc "evt-relay") (ne (int $app.replicas) 1) }}
  {{- fail "evt-relay.replicas must be 1" }}
{{- end }}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ include "jammy.name" . }}
  namespace: {{ include "jammy.namespace" $root }}
  labels:
    {{- include "jammy.selector" . | nindent 4 }}
spec:
  replicas: {{ $app.replicas }}
  selector:
    matchLabels:
      {{- include "jammy.selector" . | nindent 6 }}
  {{- if or (and (eq $svc "ingest") (ne .strategy "RollingUpdate")) (and (eq $svc "archiver") .stream) (eq $svc "evt-relay") }}
  strategy:
    type: Recreate
  {{- else if $leaderElection }}
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
  {{- else if $dispatcherHA }}
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 0
      maxUnavailable: 1
  {{- else }}
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
  {{- end }}
  template:
    metadata:
      labels:
        {{- include "jammy.selector" . | nindent 8 }}
        jammy.io/service: {{ $image | quote }}
        {{- if .ingestHostSpread }}
        jammy.io/shard: {{ .component | quote }}
        {{- end }}
      annotations:
        jammy.io/site: {{ required "global.siteId is required" $global.siteId | quote }}
        jammy.io/scrape: "true"
        jammy.io/port: {{ $adminPort | quote }}
        checksum/config: {{ include "jammy.configData" $root | sha256sum }}
        {{- if $awsRolesAnywhere }}
        checksum/{{ $svc }}-aws-config: {{ include "jammy.dispatcherAwsConfig" (merge (dict "useSystemTrust" $useSystemTrust) $roles) | sha256sum }}
        {{- end }}
    spec:
      {{- include "jammy.podSettings" (merge (dict "stageDir" $stageDir "tolerations" $tolerations "serviceAccount" $serviceAccount "awsRolesAnywhere" $awsRolesAnywhere) .) | nindent 6 }}
      {{- with $priorityClass }}
      priorityClassName: {{ . }}
      {{- end }}
      terminationGracePeriodSeconds: {{ if $http }}35{{ else }}30{{ end }}
      {{- $instanceSpreadTopologyKey := "" }}
      {{- if and (eq $svc "archiver") .stream $app.instanceSpread }}
        {{- $instanceSpreadTopologyKey = default "" $app.instanceSpreadTopologyKey }}
      {{- end }}
      {{- if $instanceSpreadTopologyKey }}
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: {{ $instanceSpreadTopologyKey | quote }}
          whenUnsatisfiable: DoNotSchedule
          nodeTaintsPolicy: Honor
          labelSelector:
            matchLabels:
              jammy.io/service: {{ $image | quote }}
      {{- else if $app.spread }}
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: {{ default "kubernetes.io/hostname" $app.spreadTopologyKey }}
          whenUnsatisfiable: {{ default "ScheduleAnyway" $app.spreadWhenUnsatisfiable }}
          {{- if or (eq (default "ScheduleAnyway" $app.spreadWhenUnsatisfiable) "DoNotSchedule") $app.spreadNodeTaintsPolicy }}
          matchLabelKeys:
            - pod-template-hash
          {{- end }}
          {{- with $app.spreadNodeTaintsPolicy }}
          nodeTaintsPolicy: {{ . }}
          {{- end }}
          labelSelector:
            matchLabels:
              {{- if .ingestHostSpread }}
              jammy.io/shard: {{ .component | quote }}
              {{- else }}
              {{- include "jammy.selector" . | nindent 14 }}
              {{- end }}
      {{- end }}
      {{- if $dispatcherHA }}
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - topologyKey: kubernetes.io/hostname
              labelSelector:
                matchLabels:
                  {{- include "jammy.selector" . | nindent 18 }}
      {{- else if and $apiHA (not $app.spread) }}
      affinity:
        podAntiAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              podAffinityTerm:
                topologyKey: kubernetes.io/hostname
                labelSelector:
                  matchLabels:
                    {{- include "jammy.selector" . | nindent 20 }}
      {{- else if or .preferredNodeSelector (and $app.instanceSpread (not $instanceSpreadTopologyKey)) }}
      affinity:
        {{- with .preferredNodeSelector }}
        nodeAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              preference:
                matchExpressions:
                  {{- range $k, $v := . }}
                  - key: {{ $k | quote }}
                    operator: In
                    values:
                      - {{ $v | quote }}
                  {{- end }}
        {{- end }}
        {{- if and $app.instanceSpread (not $instanceSpreadTopologyKey) }}
        podAntiAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              podAffinityTerm:
                topologyKey: kubernetes.io/hostname
                labelSelector:
                  matchLabels:
                    jammy.io/service: {{ $image | quote }}
        {{- end }}
      {{- end }}
      containers:
        - name: {{ $svc }}
          image: {{ include "jammy.image" (dict "root" $root "image" $image "override" $imageOverride) | quote }}
          securityContext:
            {{- include "jammy.security" . | nindent 12 }}
          resources:
            {{- toYaml $app.resources | nindent 12 }}
          ports:
            {{- if $http }}
            - {name: http, containerPort: {{ $httpPort }}}
            {{- end }}
            {{- if and (eq $svc "portal-publisher") $root.Values.portalWeb.awsCopyFallback }}
            - {name: portal-copy, containerPort: {{ include "jammy.portalCopyPort" $root }}}
            {{- end }}
            - {name: admin, containerPort: {{ $adminPort }}}
          readinessProbe:
            httpGet: {path: /readyz, port: {{ $adminPort }}}
          livenessProbe:
            httpGet: {path: /livez, port: {{ $adminPort }}}
            {{- if eq $svc "dispatcher" }}
            periodSeconds: 5
            failureThreshold: 3
            terminationGracePeriodSeconds: 5
            {{- end }}
          {{- if $http }}
          lifecycle:
            preStop:
              sleep: {seconds: 5}
          {{- end }}
          envFrom:
            - configMapRef:
                name: {{ include "jammy.name" (dict "root" $root "component" "config") }}
          env:
            {{- range $key, $value := $env }}
            - name: {{ $key }}
              value: {{ $value | toString | quote }}
            {{- end }}
            {{- if $leaderElection }}
            - name: POD_NAMESPACE
              valueFrom: {fieldRef: {fieldPath: metadata.namespace}}
            {{- end }}
            {{- if $database }}
            {{- include "jammy.secretEnv" (dict "key" "DATABASE_URL" "global" $global) | nindent 12 }}
            {{- end }}
            {{- if and $dashboard $app.sessionSecretName }}
            {{- include "jammy.secretEnv" (dict "key" "DASHBOARD_SESSION_KEY" "global" $global "secretName" $app.sessionSecretName) | nindent 12 }}
            {{- end }}
            {{- if and $nats $natsUrlSecretKey }}
            {{- include "jammy.secretEnv" (dict "envKey" "NATS_URL" "key" $natsUrlSecretKey "global" $global) | nindent 12 }}
            {{- end }}
            {{- if $dualWrite }}
            {{- include "jammy.secretEnv" (dict "envKey" "S3_PRIMARY_ACCESS_KEY_ID" "key" "AWS_ACCESS_KEY_ID" "global" $global "secretName" $s3Secret) | nindent 12 }}
            {{- include "jammy.secretEnv" (dict "envKey" "S3_PRIMARY_SECRET_ACCESS_KEY" "key" "AWS_SECRET_ACCESS_KEY" "global" $global "secretName" $s3Secret) | nindent 12 }}
            {{- with $secondary.existingSecret }}
            {{- range list "AWS_ACCESS_KEY_ID" "AWS_SECRET_ACCESS_KEY" "AWS_SESSION_TOKEN" }}
            {{- include "jammy.secretEnv" (dict "key" . "global" $global "secretName" $secondary.existingSecret "optional" (eq . "AWS_SESSION_TOKEN")) | nindent 12 }}
            {{- end }}
            {{- end }}
            {{- else if and $s3 (or (not $awsRolesAnywhere) (and (eq $svc "portal-publisher") $s3Secret)) }}
            {{- range list "AWS_ACCESS_KEY_ID" "AWS_SECRET_ACCESS_KEY" }}
            {{- include "jammy.secretEnv" (dict "key" . "global" $global "secretName" $s3Secret "optional" (not $s3Secret)) | nindent 12 }}
            {{- end }}
            {{- else if and (not $awsRolesAnywhere) (or $lease (and (eq $svc "dispatcher") $app.env.SQS_QUEUE_URL)) }}
            {{- range list "AWS_ACCESS_KEY_ID" "AWS_SECRET_ACCESS_KEY" }}
            {{- include "jammy.secretEnv" (dict "key" . "global" $global "optional" true) | nindent 12 }}
            {{- end }}
            {{- end }}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            {{- if $stageDir }}
            - {name: stage, mountPath: {{ $stageDir | quote }}}
            {{- end }}
            {{- if $hmac }}
            - {name: hmac, mountPath: /var/run/jammy/hmac, readOnly: true}
            {{- end }}
            {{- if $ingestReplayKeysSecret }}
            - {name: replay-keys, mountPath: /var/run/jammy/replay, readOnly: true}
            {{- end }}
            {{- if $dashboard }}
            - {name: dashboard, mountPath: /var/run/jammy/dashboard, readOnly: true}
            {{- if $app.assetSitesConfigMapName }}
            - {name: dashboard-sites, mountPath: /var/run/jammy/dashboard-sites, readOnly: true}
            {{- end }}
            {{- if $app.settlementLineageSecretName }}
            - {name: settlement-lineage, mountPath: /var/run/jammy/settlement-lineage, readOnly: true}
            {{- end }}
            {{- if $app.flexScheduleSecretName }}
            - {name: flex-schedules, mountPath: /var/run/jammy/flex-schedules, readOnly: true}
            {{- end }}
            {{- end }}
            {{- if $natsCreds }}
            - {name: nats, mountPath: /var/run/jammy/nats, readOnly: true}
            {{- end }}
            {{- if $s3Ca }}
            - {name: s3-ca, mountPath: /var/run/jammy/s3-ca, readOnly: true}
            {{- end }}
            {{- if $awsRolesAnywhere }}
            - {name: {{ $svc }}-aws-config, mountPath: {{ $roles.configMountPath | quote }}, readOnly: true}
            - {name: {{ $svc }}-aws-cert, mountPath: {{ $roles.certMountPath | quote }}, readOnly: true}
            {{- end }}
      volumes:
        - name: tmp
          emptyDir: {}
        {{- if $stageDir }}
        - name: stage
          emptyDir: {}
        {{- end }}
        {{- if $hmac }}
        - name: hmac
          secret:
            secretName: {{ required (printf "global.existingSecret is required for %s" $svc) $global.existingSecret | quote }}
            items:
              - {key: HMAC_KEYS, path: keys.json}
        {{- end }}
        {{- if $ingestReplayKeysSecret }}
        - name: replay-keys
          secret:
            secretName: {{ $ingestReplayKeysSecret | quote }}
            items:
              - {key: REPLAY_HMAC_KEYS, path: keys.json}
        {{- end }}
        {{- if $dashboard }}
        - name: dashboard
          secret:
            secretName: {{ required "global.existingSecret is required for operator-dashboard" $global.existingSecret | quote }}
            items:
              - {key: DASHBOARD_USERS, path: users.json}
              - {key: DASHBOARD_HMAC_SECRET, path: hmac-secret}
        {{- with $app.assetSitesConfigMapName }}
        - name: dashboard-sites
          configMap:
            name: {{ . | quote }}
            optional: true
            items: [{key: plants.json, path: plants.json}]
        {{- end }}
        {{- with $app.settlementLineageSecretName }}
        - name: settlement-lineage
          secret:
            secretName: {{ . | quote }}
            items:
              - {key: password, path: password}
              - {key: ca-bundle.pem, path: ca-bundle.pem}
        {{- end }}
        {{- with $app.flexScheduleSecretName }}
        - name: flex-schedules
          secret:
            secretName: {{ . | quote }}
            items:
              - {key: token, path: token}
              - {key: ca-bundle.pem, path: ca-bundle.pem}
        {{- end }}
        {{- end }}
        {{- if $natsCreds }}
        - name: nats
          secret:
            secretName: {{ $global.nats.existingSecret | quote }}
            items:
              - {key: NATS_CREDS, path: credentials}
        {{- end }}
        {{- if $s3Ca }}
        - name: s3-ca
          configMap:
            name: {{ $global.s3.caConfigMap | quote }}
            items:
              - {key: {{ default "ca.crt" $global.s3.caConfigMapKey | quote }}, path: ca.crt}
        {{- end }}
        {{- if $awsRolesAnywhere }}
        - name: {{ $svc }}-aws-config
          configMap:
            name: {{ include "jammy.name" (dict "root" $root "component" (printf "%s-aws" $svc)) }}
            items:
              - {key: config, path: config}
        - name: {{ $svc }}-aws-cert
          secret:
            secretName: {{ $roles.certSecretName | quote }}
            defaultMode: 0440
            optional: false
            items:
              - {key: tls.crt, path: tls.crt}
              - {key: tls.key, path: tls.key}
        {{- end }}
{{- end -}}

{{- define "jammy.service" -}}
{{- $capabilities := include "jammy.serviceCapabilities" .service | fromJson -}}
apiVersion: v1
kind: Service
metadata:
  name: {{ include "jammy.name" . }}
  namespace: {{ include "jammy.namespace" .root }}
  labels:
    {{- include "jammy.selector" . | nindent 4 }}
spec:
  type: {{ .type }}
  selector:
    {{- include "jammy.selector" . | nindent 4 }}
  ports:
    {{- if $capabilities.http }}
    - name: http
      port: {{ include "jammy.httpPort" . }}
      targetPort: http
      {{- with .nodePort }}
      nodePort: {{ . }}
      {{- end }}
    {{- end }}
    {{- if eq .type "ClusterIP" }}
    - name: admin
      port: {{ include "jammy.adminPort" . }}
      targetPort: admin
    {{- end }}
{{- end -}}

{{- define "jammy.pdb" -}}
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ include "jammy.name" . }}
  namespace: {{ include "jammy.namespace" .root }}
  labels:
    {{- include "jammy.selector" . | nindent 4 }}
spec:
  maxUnavailable: 1
  selector:
    matchLabels:
      {{- include "jammy.selector" . | nindent 6 }}
{{- end -}}

{{- define "jammy.configData" -}}
SITE_ID: {{ required "global.siteId is required" .Values.global.siteId | quote }}
LOG_LEVEL: {{ .Values.global.logLevel | quote }}
SHUTDOWN_TIMEOUT_SECONDS: {{ .Values.global.shutdownTimeoutSeconds | quote }}
OTEL_EXPORTER_OTLP_ENDPOINT: {{ .Values.global.otlpEndpoint | quote }}
{{- end -}}
