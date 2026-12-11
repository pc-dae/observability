{{/*
Helpers for the optional authentication and TLS settings of the victoriametrics, mimir and loki targets, used when they
are on another cluster. Each takes a dict with name, the target key, and root, the chart context.
*/}}

{{/*
The enabled victoriametrics, mimir and loki targets, as a space separated list. Only the gateway has a mimir target.
*/}}
{{- define "otel.remoteTargets" -}}
{{- $names := list }}
{{- range $name := list "victoriametrics" "mimir" "loki" }}
{{- if dig $name "enabled" false $.Values.targets }}
{{- $names = append $names $name }}
{{- end }}
{{- end }}
{{- join " " $names }}
{{- end }}

{{/*
Authentication type of the target, none, basic or bearer.
*/}}
{{- define "otel.targetAuthType" -}}
{{- $auth := default dict (index .root.Values.targets .name).auth }}
{{- $type := default "none" $auth.type }}
{{- if not (has $type (list "none" "basic" "bearer")) }}
{{- fail (printf "targets.%s.auth.type %q is not one of none, basic, bearer" .name $type) }}
{{- end }}
{{- if and (ne $type "none") (not $auth.secretName) }}
{{- fail (printf "targets.%s.auth.secretName must be set when auth.type is %s" .name $type) }}
{{- end }}
{{- $type -}}
{{- end }}

{{/*
Name of the authenticator extension of the target, empty when the target has no authentication.
*/}}
{{- define "otel.targetAuthenticator" -}}
{{- $type := include "otel.targetAuthType" . }}
{{- if eq $type "basic" }}basicauth/{{ .name }}
{{- else if eq $type "bearer" }}bearertokenauth/{{ .name }}
{{- end }}
{{- end }}

{{/*
Prefix of the environment variables holding the target's credentials, e.g. VICTORIAMETRICS.
*/}}
{{- define "otel.targetEnvPrefix" -}}
{{- upper .name -}}
{{- end }}

{{/*
Authenticator extension settings of the target.
*/}}
{{- define "otel.targetAuthExtension" -}}
{{- $type := include "otel.targetAuthType" . }}
{{- $env := include "otel.targetEnvPrefix" . }}
{{- if eq $type "basic" }}
basicauth/{{ .name }}:
  client_auth:
    username: "${env:{{ $env }}_USERNAME}"
    password: "${env:{{ $env }}_PASSWORD}"
{{- else if eq $type "bearer" }}
bearertokenauth/{{ .name }}:
  token: "${env:{{ $env }}_TOKEN}"
{{- end }}
{{- end }}

{{/*
Environment variables holding the target's credentials, read from auth.secretName.
*/}}
{{- define "otel.targetAuthEnv" -}}
{{- $type := include "otel.targetAuthType" . }}
{{- $auth := (index .root.Values.targets .name).auth }}
{{- $env := include "otel.targetEnvPrefix" . }}
{{- $keys := dict }}
{{- if eq $type "basic" }}
{{- $keys = dict "USERNAME" "username" "PASSWORD" "password" }}
{{- else if eq $type "bearer" }}
{{- $keys = dict "TOKEN" "token" }}
{{- end }}
{{- range $suffix, $key := $keys }}
- name: {{ $env }}_{{ $suffix }}
  valueFrom:
    secretKeyRef:
      name: {{ $auth.secretName }}
      key: {{ $key }}
{{- end }}
{{- end }}

{{/*
Exporter auth and tls settings of the target. The CA is taken from tls.caConfigMap, or from the custom-ca ConfigMap
when customCA is enabled and the endpoint uses https. Nothing is output for a target with none of these settings.
*/}}
{{- define "otel.targetExporterSecurity" -}}
{{- $target := index .root.Values.targets .name }}
{{- $tls := default dict $target.tls }}
{{- $authenticator := include "otel.targetAuthenticator" . }}
{{- $caFile := "" }}
{{- if $tls.caConfigMap }}
{{- $caFile = printf "/etc/otelcol/tls/%s/ca/ca.crt" .name }}
{{- else if and .root.Values.customCA.enabled (hasPrefix "https://" $target.endpoint) }}
{{- $caFile = "/etc/pki/tls/certs/ca-bundle.crt" }}
{{- end }}
{{- if $authenticator }}
auth:
  authenticator: {{ $authenticator }}
{{- end }}
{{- if or $caFile $tls.clientCertSecret $tls.insecureSkipVerify $tls.serverName }}
tls:
  {{- with $caFile }}
  ca_file: {{ . }}
  {{- end }}
  {{- if $tls.clientCertSecret }}
  cert_file: /etc/otelcol/tls/{{ .name }}/client/tls.crt
  key_file: /etc/otelcol/tls/{{ .name }}/client/tls.key
  {{- end }}
  {{- if $tls.insecureSkipVerify }}
  insecure_skip_verify: true
  {{- end }}
  {{- with $tls.serverName }}
  server_name_override: {{ . | quote }}
  {{- end }}
{{- end }}
{{- end }}

{{/*
Volumes for the target's CA ConfigMap and client certificate secret.
*/}}
{{- define "otel.targetTLSVolumes" -}}
{{- $tls := default dict (index .root.Values.targets .name).tls }}
{{- with $tls.caConfigMap }}
- name: {{ $.name }}-ca
  configMap:
    name: {{ . }}
    {{- with $tls.caKey }}
    items:
      - key: {{ . }}
        path: ca.crt
    {{- end }}
{{- end }}
{{- with $tls.clientCertSecret }}
- name: {{ $.name }}-client-cert
  secret:
    secretName: {{ . }}
{{- end }}
{{- end }}

{{/*
Volume mounts for the target's CA ConfigMap and client certificate secret.
*/}}
{{- define "otel.targetTLSVolumeMounts" -}}
{{- $tls := default dict (index .root.Values.targets .name).tls }}
{{- if $tls.caConfigMap }}
- name: {{ .name }}-ca
  mountPath: /etc/otelcol/tls/{{ .name }}/ca
  readOnly: true
{{- end }}
{{- if $tls.clientCertSecret }}
- name: {{ .name }}-client-cert
  mountPath: /etc/otelcol/tls/{{ .name }}/client
  readOnly: true
{{- end }}
{{- end }}
