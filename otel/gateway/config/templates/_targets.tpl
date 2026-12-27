{{/*
The gateway's remote targets, the enabled victoriametrics, mimir and loki targets, see otel.remoteTargets in obs-lib,
and tempo, as a space separated list. Only the gateway has a tempo target, so it isn't in obs-lib's list. Used by the
gateway's config and by otel-gateway's StatefulSet, for each target's authenticator, credentials and TLS files.
*/}}
{{- define "otel.gatewayRemoteTargets" -}}
{{- $names := include "otel.remoteTargets" . | splitList " " | compact }}
{{- if dig "tempo" "enabled" false .Values.targets }}
{{- $names = append $names "tempo" }}
{{- end }}
{{- join " " $names }}
{{- end }}

{{/*
true when the gateway receives traces, i.e. a traces target is enabled: targets.tempo, or targets.newrelic.traces with
targets.newrelic. Empty otherwise.
*/}}
{{- define "otel.gatewayTraces" -}}
{{- $tempo := dig "tempo" "enabled" false .Values.targets }}
{{- $nrTraces := and .Values.targets.newrelic.enabled (dig "newrelic" "traces" "enabled" false .Values.targets) }}
{{- if or $tempo $nrTraces }}true{{ end }}
{{- end }}
