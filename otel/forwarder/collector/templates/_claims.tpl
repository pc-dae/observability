{{/*
The otel-forwarder StatefulSet's volumeClaimTemplates, as a YAML list of name, size and storageClassName, sized for the
persistent queues of the targets that are on. Used by the StatefulSet, statefulset.yaml, and by the hook that recreates
it when they change, recreate-statefulset.yaml, as a StatefulSet's volumeClaimTemplates are immutable.
Usage: include "otel.forwarderClaims" . | fromYamlArray
*/}}
{{- define "otel.forwarderClaims" -}}
{{- $logs := default dict $.Values.logs -}}
{{- $metrics := default dict $.Values.metrics -}}
{{- $victoriametrics := default dict $metrics.victoriametrics -}}
{{- $loki := default dict $logs.loki -}}
{{- $maxElapsedMinutes := int $.Values.maxElapsedMinutes -}}
{{- $rateHeadroomPct := float64 $.Values.rateHeadroomPct -}}
{{- $storageOverheadPct := float64 $.Values.storageOverheadPct -}}
{{- $logsMiBPerMinute := float64 $logs.MiBPerMinute -}}
{{- $metricsMiBPerMinute := float64 $metrics.MiBPerMinute -}}
{{- $victoriametricsMiBPerMinute := float64 $victoriametrics.MiBPerMinute -}}
{{- $lokiMiBPerMinute := float64 $loki.MiBPerMinute -}}
{{- $vmUsesPersistentStorage := include "otel.forwarderVMUsesPersistentStorage" . | eq "true" -}}
{{- $logsStoreQueueBytes := 0 -}}
{{- if $.Values.targets.splunk.enabled -}}
{{- $logsStoreQueueBytes = add $logsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "splunk_hec" "MiBPerMinute" $logsMiBPerMinute $logs) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- if (and $.Values.targets.newrelic.enabled (dig "logs" "enabled" false (default dict $.Values.targets.newrelic))) -}}
{{- /* The New Relic logs exporter, otlp_http/newrelic_logs */ -}}
{{- $logsStoreQueueBytes = add $logsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "newrelic" "MiBPerMinute" $logsMiBPerMinute $logs) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- $metricsStoreQueueBytes := include "otel.queueBytes" (dict "MiBPerMinute" (dig "metrics" "MiBPerMinute" $metricsMiBPerMinute $metrics) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int -}}
{{- if $.Values.targets.newrelic.enabled -}}
{{- $metricsStoreQueueBytes = add $metricsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "newrelic" "MiBPerMinute" $metricsMiBPerMinute $metrics) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- $victoriametricsStoreQueueBytes := 0 -}}
{{- if $vmUsesPersistentStorage -}}
{{- /* For PRW this is a WAL store budget; remote_write_queue.queue_size remains item-based. */ -}}
{{- $victoriametricsStoreQueueBytes = add $victoriametricsStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "victoriametrics" "MiBPerMinute" $victoriametricsMiBPerMinute $victoriametrics) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- $lokiStoreQueueBytes := 0 -}}
{{- if $.Values.targets.loki.enabled -}}
{{- $lokiStoreQueueBytes = add $lokiStoreQueueBytes (include "otel.queueBytes" (dict "MiBPerMinute" (dig "loki" "MiBPerMinute" $lokiMiBPerMinute $loki) "maxElapsedMinutes" $maxElapsedMinutes "rateHeadroomPct" $rateHeadroomPct) | int) -}}
{{- end -}}
{{- $logsFloorSize := default "50Gi" $logs.storage.size | toString -}}
{{- $metricsFloorSize := default "50Gi" $metrics.storage.size | toString -}}
{{- $victoriametricsFloorSize := default "5Gi" $victoriametrics.storage.size | toString -}}
{{- $lokiFloorSize := default "5Gi" $loki.storage.size | toString -}}
{{- $logsFloorGi := 50 -}}
{{- $metricsFloorGi := 50 -}}
{{- $victoriametricsFloorGi := 5 -}}
{{- $lokiFloorGi := 5 -}}
{{- if regexMatch "^[1-9][0-9]*Gi$" $logsFloorSize }}{{- $logsFloorGi = int (trimSuffix "Gi" $logsFloorSize) }}{{- end -}}
{{- if regexMatch "^[1-9][0-9]*Gi$" $metricsFloorSize }}{{- $metricsFloorGi = int (trimSuffix "Gi" $metricsFloorSize) }}{{- end -}}
{{- if regexMatch "^[1-9][0-9]*Gi$" $victoriametricsFloorSize }}{{- $victoriametricsFloorGi = int (trimSuffix "Gi" $victoriametricsFloorSize) }}{{- end -}}
{{- if regexMatch "^[1-9][0-9]*Gi$" $lokiFloorSize }}{{- $lokiFloorGi = int (trimSuffix "Gi" $lokiFloorSize) }}{{- end -}}
{{- $logsSizeGi := max $logsFloorGi (include "otel.pvcGi" (dict "sumBytes" $logsStoreQueueBytes "storageOverheadPct" $storageOverheadPct) | int) -}}
{{- $metricsSizeGi := max $metricsFloorGi (include "otel.pvcGi" (dict "sumBytes" $metricsStoreQueueBytes "storageOverheadPct" $storageOverheadPct) | int) -}}
{{- $victoriametricsSizeGi := max $victoriametricsFloorGi (include "otel.pvcGi" (dict "sumBytes" $victoriametricsStoreQueueBytes "storageOverheadPct" $storageOverheadPct) | int) -}}
{{- $lokiSizeGi := max $lokiFloorGi (include "otel.pvcGi" (dict "sumBytes" $lokiStoreQueueBytes "storageOverheadPct" $storageOverheadPct) | int) -}}
{{- $class := $.Values.storage.storageClassName | default "" | toString -}}
- {name: otel-logs-storage, size: {{ printf "%dGi" $logsSizeGi | quote }}, storageClassName: {{ $class | quote }}}
- {name: otel-metrics-storage, size: {{ printf "%dGi" $metricsSizeGi | quote }}, storageClassName: {{ $class | quote }}}
{{- if $vmUsesPersistentStorage }}
- {name: otel-victoriametrics-storage, size: {{ printf "%dGi" $victoriametricsSizeGi | quote }}, storageClassName: {{ $class | quote }}}
{{- end }}
{{- if $.Values.targets.loki.enabled }}
- {name: otel-loki-storage, size: {{ printf "%dGi" $lokiSizeGi | quote }}, storageClassName: {{ $class | quote }}}
{{- end }}
{{- end -}}

{{/*
"true" when the VictoriaMetrics target has a persistent queue or WAL, and so a volume claim template
*/}}
{{- define "otel.forwarderVMUsesPersistentStorage" -}}
{{- $vmProtocol := default "prometheusremotewrite" $.Values.targets.victoriametrics.protocol -}}
{{- and $.Values.targets.victoriametrics.enabled (or (eq $vmProtocol "otlp") $.Values.targets.victoriametrics.wal.enabled) | toString -}}
{{- end -}}
