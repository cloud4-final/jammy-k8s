{{- define "coredns.name" -}}
{{- default "coredns-ha" .Values.nameOverride -}}
{{- end -}}

{{- define "coredns.selectorLabels" -}}
app.kubernetes.io/name: {{ include "coredns.name" . }}
{{- end -}}

{{- define "coredns.labels" -}}
{{ include "coredns.selectorLabels" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
