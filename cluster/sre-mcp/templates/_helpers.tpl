{{- define "sre-mcp.service" -}}
{{- required "kubeCluster is required" .Values.kubeCluster | printf "sre-mcp-%s" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* The Teleport app URI, which is also the token audience. */}}
{{- define "sre-mcp.uri" -}}
mcp+http://{{ include "sre-mcp.service" . }}.{{ .Release.Namespace }}.svc.cluster.local:8080/mcp
{{- end -}}
