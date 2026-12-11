{{- define "synthetic-prober.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "synthetic-prober.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name (include "synthetic-prober.name" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{- define "synthetic-prober.labels" -}}
app.kubernetes.io/name: {{ include "synthetic-prober.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | default .Values.image.tag | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "synthetic-prober.manager.fullname" -}}
{{- printf "%s-manager" (include "synthetic-prober.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "synthetic-prober.worker.fullname" -}}
{{- printf "%s-worker" (include "synthetic-prober.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "synthetic-prober.assignments.name" -}}
{{- printf "%s-assignments" (include "synthetic-prober.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
