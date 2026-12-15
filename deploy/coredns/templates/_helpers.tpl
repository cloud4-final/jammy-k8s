{{- define "coredns.deploymentName" -}}
{{- default "coredns-autoscaler" .Values.nameOverride -}}
{{- end -}}

{{- define "coredns.labels" -}}
app.kubernetes.io/name: {{ include "coredns.deploymentName" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
