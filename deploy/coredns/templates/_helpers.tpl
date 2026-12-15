{{- define "coredns.deploymentName" -}}
{{- default "coredns" .Values.nameOverride -}}
{{- end -}}

{{- define "coredns.labels" -}}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
