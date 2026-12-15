{{- define "coredns-autoscaler.name" -}}
{{- default "coredns-autoscaler" .Values.nameOverride -}}
{{- end -}}

{{- define "coredns-autoscaler.labels" -}}
app.kubernetes.io/name: {{ include "coredns-autoscaler.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
