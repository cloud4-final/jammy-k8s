{{- define "monitoring.containerSecurity" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: [ALL]
{{- end -}}

{{- define "monitoring.exporterScheduling" -}}
{{- $root := .root -}}
{{- $infraNodes := .infraNodes | default list -}}
affinity:
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values:
                {{- if $infraNodes }}
                {{- range $infraNodes }}
                - {{ . | quote }}
                {{- end }}
                {{- else }}
                {{- if eq $root.Values.site "jammy-a" }}
                - {{ $root.Values.nodes.main | quote }}
                {{- end }}
                - {{ $root.Values.nodes.a1 | quote }}
                - {{ $root.Values.nodes.a2 | quote }}
                {{- end }}
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: DoNotSchedule
    nodeTaintsPolicy: Honor
    {{- if .spreadPerRevision }}
    matchLabelKeys:
      - pod-template-hash
    {{- end }}
    labelSelector:
      matchLabels:
        app.kubernetes.io/name: {{ .name }}
tolerations:
  {{- if $infraNodes }}
  - key: jammy.io/role
    operator: Equal
    value: infra
    effect: NoSchedule
  {{- end }}
  - key: node.kubernetes.io/not-ready
    operator: Exists
    effect: NoExecute
    tolerationSeconds: 30
  - key: node.kubernetes.io/unreachable
    operator: Exists
    effect: NoExecute
    tolerationSeconds: 30
{{- end -}}
