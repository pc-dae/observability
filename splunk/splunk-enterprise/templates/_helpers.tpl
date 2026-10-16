{{/* Storage class, explicit value or the default for the cluster type */}}
{{- define "splunk.storageClassName" -}}
{{- .Values.storage.storageClassName | default (get .Values.storageClassDefaults .Values.clusterType) -}}
{{- end }}

{{/* Ingress class, explicit value or the default for the cluster type */}}
{{- define "splunk.ingressClassName" -}}
{{- .Values.ingress.className | default (ternary "alb" "nginx" (eq .Values.clusterType "eks")) -}}
{{- end }}

{{/* http or https */}}
{{- define "splunk.scheme" -}}
{{- ternary "https" "http" . -}}
{{- end }}
