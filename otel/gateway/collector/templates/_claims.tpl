{{/*
The otel-gateway StatefulSet's volumeClaimTemplates, as a YAML list of name, size and storageClassName, sized for the
persistent queues of the targets that are on. Used by the StatefulSet, statefulset.yaml, and by the hook that recreates
it when they change, recreate-statefulset.yaml, as a StatefulSet's volumeClaimTemplates are immutable.
Usage: include "otel.gatewayClaims" . | fromYamlArray
*/}}
{{- define "otel.gatewayClaims" -}}
{{- $logs := default dict $.Values.logs -}}
{{- $metrics := default dict $.Values.metrics -}}
{{- $victoriametrics := default dict $metrics.victoriametrics -}}
{{- $loki := default dict $logs.loki -}}
{{- $mimir := default dict $metrics.mimir -}}
{{- $maxElapsedMinutes := int $.Values.maxElapsedMinutes -}}
{{- $rateHeadroomPct := float64 $.Values.rateHeadroomPct -}}
{{- $storageOverheadPct := float64 $.Values.storageOverheadPct -}}
{{- $logsMiBPerMinute := float64 $logs.MiBPerMinute -}}
{{- $metricsMiBPerMinute := float64 $metrics.MiBPerMinute -}}
{{- $victoriametricsMiBPerMinute := float64 $victoriametrics.MiBPerMinute -}}
{{- $lokiMiBPerMinute := float64 $loki.MiBPerMinute -}}
{{- $mimirMiBPerMinute := float64 (default $metrics.MiBPerMinute $mimir.MiBPerMinute) -}}
{{- $mimirEnabled := dig "mimir" "enabled" false $.Values.targets -}}
{{- $vmValues := default dict $.Values.targets.victoriametrics -}}
{{- $vmWal := default dict $vmValues.wal -}}
{{- $vmProtocol := default "prometheusremotewrite" $vmValues.protocol -}}
{{- $vmWALEnabled := dig "enabled" true $vmWal -}}
{{- $vmUsesPersistentStorage := and $vmValues.enabled (or (eq $.Values.mode "forward") (and (eq $.Values.mode "direct") (or (eq $vmProtocol "otlp") $vmWALEnabled))) -}}
{{- $logsStoreQueueBytes := 0 -}}
{{- if $.Values.targets.splunk.enabled -}}
{{- if eq $.Values.mode "forward" -}}
{{- $logsStoreQueueBytes = add $logsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "forward_logs" "MiBPerMinute" $logsMiBPerMinute $logs) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- else -}}
{{- $logsStoreQueueBytes = add $logsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "splunk_hec" "MiBPerMinute" $logsMiBPerMinute $logs) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- end -}}
{{- if (and $.Values.targets.newrelic.enabled (dig "logs" "enabled" false (default dict $.Values.targets.newrelic))) -}}
{{- /* The New Relic logs exporter, otlp_http/newrelic_container_logs or, in forward mode, otlp_http/forward_newrelic_container_logs */ -}}
{{- $logsStoreQueueBytes = add $logsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "newrelic" "MiBPerMinute" $logsMiBPerMinute $logs) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- $metricsStoreQueueBytes := 0 -}}
{{- if $.Values.targets.newrelic.enabled -}}
{{- if eq $.Values.mode "forward" -}}
{{- $metricsStoreQueueBytes = add $metricsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "forward_metrics" "MiBPerMinute" $metricsMiBPerMinute $metrics) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) (include "otel.queueBytes" (dict "MiBPerMinute" (dig "newrelic_logs" "MiBPerMinute" $metricsMiBPerMinute $metrics) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- else -}}
{{- $metricsStoreQueueBytes = add $metricsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "newrelic" "MiBPerMinute" $metricsMiBPerMinute $metrics) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- end -}}
{{- $victoriametricsStoreQueueBytes := 0 -}}
{{- if $vmUsesPersistentStorage -}}
{{- if eq $.Values.mode "forward" -}}
{{- $victoriametricsStoreQueueBytes = add $victoriametricsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "forward_victoriametrics" "MiBPerMinute" $victoriametricsMiBPerMinute $victoriametrics) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- else -}}
{{- /* For PRW this is a WAL store budget; remote_write_queue.queue_size remains item-based. */ -}}
{{- $victoriametricsStoreQueueBytes = add $victoriametricsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "victoriametrics" "MiBPerMinute" $victoriametricsMiBPerMinute $victoriametrics) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- end -}}
{{- $lokiStoreQueueBytes := 0 -}}
{{- if $.Values.targets.loki.enabled -}}
{{- if eq $.Values.mode "forward" -}}
{{- $lokiStoreQueueBytes = add $lokiStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "forward_loki" "MiBPerMinute" $lokiMiBPerMinute $loki) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- else -}}
{{- $lokiStoreQueueBytes = add $lokiStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "loki" "MiBPerMinute" $lokiMiBPerMinute $loki) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- end -}}
{{- $mimirStoreQueueBytes := 0 -}}
{{- if $mimirEnabled -}}
{{- $mimirStoreQueueBytes = include "otel.queueBytes" (dict "MiBPerMinute" $mimirMiBPerMinute "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int -}}
{{- end -}}
{{- $logsFloorSize := default "5Gi" $logs.storage.size | toString -}}
{{- $metricsFloorSize := default "5Gi" $metrics.storage.size | toString -}}
{{- $victoriametricsFloorSize := default "5Gi" $victoriametrics.storage.size | toString -}}
{{- $lokiFloorSize := default "5Gi" $loki.storage.size | toString -}}
{{- $mimirFloorSize := default "5Gi" (dig "storage" "size" "" $mimir) | toString -}}
{{- $logsFloorGi := 5 -}}
{{- $metricsFloorGi := 5 -}}
{{- $victoriametricsFloorGi := 5 -}}
{{- $lokiFloorGi := 5 -}}
{{- $mimirFloorGi := 5 -}}
{{- if regexMatch "^[1-9][0-9]*Gi$" $logsFloorSize }}{{- $logsFloorGi = int (trimSuffix "Gi" $logsFloorSize) }}{{- end -}}
{{- if regexMatch "^[1-9][0-9]*Gi$" $metricsFloorSize }}{{- $metricsFloorGi = int (trimSuffix "Gi" $metricsFloorSize) }}{{- end -}}
{{- if regexMatch "^[1-9][0-9]*Gi$" $victoriametricsFloorSize }}{{- $victoriametricsFloorGi = int (trimSuffix "Gi" $victoriametricsFloorSize) }}{{- end -}}
{{- if regexMatch "^[1-9][0-9]*Gi$" $lokiFloorSize }}{{- $lokiFloorGi = int (trimSuffix "Gi" $lokiFloorSize) }}{{- end -}}
{{- if regexMatch "^[1-9][0-9]*Gi$" $mimirFloorSize }}{{- $mimirFloorGi = int (trimSuffix "Gi" $mimirFloorSize) }}{{- end -}}
{{- $logsSizeGi := max $logsFloorGi (include "otel.pvcGi" (dict "sumBytes" $logsStoreQueueBytes "storageOverheadPct" $storageOverheadPct) | int) -}}
{{- $metricsSizeGi := max $metricsFloorGi (include "otel.pvcGi" (dict "sumBytes" $metricsStoreQueueBytes "storageOverheadPct" $storageOverheadPct) | int) -}}
{{- $victoriametricsSizeGi := max $victoriametricsFloorGi (include "otel.pvcGi" (dict "sumBytes" $victoriametricsStoreQueueBytes "storageOverheadPct" $storageOverheadPct) | int) -}}
{{- $lokiSizeGi := max $lokiFloorGi (include "otel.pvcGi" (dict "sumBytes" $lokiStoreQueueBytes "storageOverheadPct" $storageOverheadPct) | int) -}}
{{- $mimirSizeGi := max $mimirFloorGi (include "otel.pvcGi" (dict "sumBytes" $mimirStoreQueueBytes "storageOverheadPct" $storageOverheadPct) | int) -}}
{{- $class := $.Values.storage.storageClassName | default "" | toString -}}
- {name: otel-logs-storage, size: {{ printf "%dGi" $logsSizeGi | quote }}, storageClassName: {{ $class | quote }}}
- {name: otel-metrics-storage, size: {{ printf "%dGi" $metricsSizeGi | quote }}, storageClassName: {{ $class | quote }}}
{{- if $vmUsesPersistentStorage }}
- {name: otel-victoriametrics-storage, size: {{ printf "%dGi" $victoriametricsSizeGi | quote }}, storageClassName: {{ $class | quote }}}
{{- end }}
{{- if $mimirEnabled }}
- {name: otel-mimir-storage, size: {{ printf "%dGi" $mimirSizeGi | quote }}, storageClassName: {{ $class | quote }}}
{{- end }}
{{- if $.Values.targets.loki.enabled }}
- {name: otel-loki-storage, size: {{ printf "%dGi" $lokiSizeGi | quote }}, storageClassName: {{ $class | quote }}}
{{- end }}
{{- end -}}
