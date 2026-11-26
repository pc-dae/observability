{{/*
Helpers shared by the otel charts.
*/}}

{{/*
Cluster types: crc for OpenShift Local, osc for OpenShift, eks for AWS EKS, k8s for any other Kubernetes cluster.
Cluster roles: hst hosted, acm ACM hub, mvm management cluster for VMs, mks management cluster for hosted Kubernetes
clusters. The roles are used for osc clusters, but may be used for other cluster types in the future.
Fails rendering if clusterType or clusterRole is not one of these.
*/}}
{{- define "otel.validateCluster" -}}
{{- $types := list "crc" "osc" "eks" "k8s" }}
{{- if not (has .Values.clusterType $types) }}
{{- fail (printf "clusterType %q is not one of %s, use osc in place of tks and k8s in place of kind" (toString .Values.clusterType) (join ", " $types)) }}
{{- end }}
{{- $roles := list "hst" "acm" "mvm" "mks" }}
{{- if not (has .Values.clusterRole $roles) }}
{{- fail (printf "clusterRole %q is not one of %s" (toString .Values.clusterRole) (join ", " $roles)) }}
{{- end }}
{{- end }}

{{/*
Convert a Kubernetes memory quantity to bytes for comparing resource requests and limits.
*/}}
{{- define "otel.memoryBytes" -}}
{{- $value := toString . -}}
{{- if not (regexMatch `^[0-9]+(\.[0-9]+)?([EPTGMK]i?|k|m)?$` $value) -}}
{{- fail (printf "memory quantity %q must use a plain, decimal-SI, or binary-SI value" $value) -}}
{{- end -}}
{{- $suffix := regexFind `([EPTGMK]i?|k|m)$` $value -}}
{{- $number := trimSuffix $suffix $value | float64 -}}
{{- $factors := dict "" 1.0 "m" 0.001 "k" 1000.0 "K" 1000.0 "M" 1000000.0 "G" 1000000000.0 "T" 1000000000000.0 "P" 1000000000000000.0 "E" 1000000000000000000.0 "Ki" 1024.0 "Mi" 1048576.0 "Gi" 1073741824.0 "Ti" 1099511627776.0 "Pi" 1125899906842624.0 "Ei" 1152921504606846976.0 -}}
{{- mulf $number (index $factors $suffix) -}}
{{- end }}

{{/*
Persistent sending-queue byte budget from a binary-MiB/minute rate, retry window, and traffic headroom.
*/}}
{{- define "otel.queueBytes" -}}
{{- $rateMiBPerMinute := float64 .MiBPerMinute -}}
{{- $maxElapsedMinutes := int .maxElapsedMinutes -}}
{{- $rateHeadroomPct := float64 .rateHeadroomPct -}}
{{- ceil (mulf $rateMiBPerMinute 1048576.0 (float64 $maxElapsedMinutes) (addf 1.0 (divf $rateHeadroomPct 100.0))) | int64 -}}
{{- end }}

{{/*
PVC Gi required for a store's queue/WAL byte budget after bbolt/WAL storage overhead. The caller applies its floor.
*/}}
{{- define "otel.pvcGi" -}}
{{- $sumBytes := float64 .sumBytes -}}
{{- $storageOverheadPct := float64 .storageOverheadPct -}}
{{- ceil (divf (mulf $sumBytes (addf 1.0 (divf $storageOverheadPct 100.0))) 1073741824.0) | int64 -}}
{{- end }}

{{/*
Collector CPU and memory resources computed from request defaults and the in-memory PRW queue. The caller
supplies CPU and memory request defaults and an optional partial resources override. The persistent queue lives on
disk (PVC), so it does not size memory. limits.memory = roundUp256Mi(max(limitFloorBytes, request memory × 2 +
prwBytes)), using the override's requests.memory when set. Returns YAML for use with fromYaml/toYaml.
*/}}
{{- define "otel.collectorResources" -}}
{{- $prwBytes := int .prwBytes -}}
{{- $requestMemoryBytes := int .requestMemoryBytes -}}
{{- $limitFloorBytes := int (default 1073741824 .limitFloorBytes) -}}
{{- $chunkBytes := 268435456 -}}
{{- $miBytes := 1048576 -}}
{{- $effectiveRequestMemoryBytes := $requestMemoryBytes -}}
{{- with dig "requests" "memory" "" (default dict .override) -}}
{{- $effectiveRequestMemoryBytes = include "otel.memoryBytes" . | float64 | ceil | int -}}
{{- end -}}
{{- $memLimitRawBytes := max $limitFloorBytes (add (mul $effectiveRequestMemoryBytes 2) $prwBytes) -}}
{{- $memLimitBytes := mul (int (div (add $memLimitRawBytes (sub $chunkBytes 1)) $chunkBytes)) $chunkBytes -}}
{{- $memRequestMi := int (div $requestMemoryBytes $miBytes) -}}
{{- $cpuRequestMillicores := int .cpuRequestMillicores -}}
{{- $cpuRequest := printf "%dm" $cpuRequestMillicores -}}
{{- if eq (mod $cpuRequestMillicores 1000) 0 -}}
{{- $cpuRequest = printf "%d" (div $cpuRequestMillicores 1000) -}}
{{- end -}}
{{- $computed := dict
      "requests" (dict "cpu" $cpuRequest "memory" (printf "%dMi" $memRequestMi))
      "limits" (dict "memory" (printf "%dMi" (div $memLimitBytes $miBytes))) -}}
{{- $override := default dict .override -}}
{{- $resources := mergeOverwrite (deepCopy $computed) $override -}}
{{- $requestMemory := get (get $resources "requests") "memory" -}}
{{- $limitMemory := get (get $resources "limits") "memory" -}}
{{- if and $limitMemory (gt (include "otel.memoryBytes" $requestMemory | float64) (include "otel.memoryBytes" $limitMemory | float64)) -}}
{{- fail (printf "resources.requests.memory (%s) must not exceed resources.limits.memory (%s)" $requestMemory $limitMemory) -}}
{{- end -}}
{{- $resources | toYaml -}}
{{- end }}

{{/*
Platform the cluster runs on, openshift for crc and osc clusters, kubernetes for eks and k8s clusters.
*/}}
{{- define "otel.platform" -}}
{{- ternary "openshift" "kubernetes" (has .Values.clusterType (list "crc" "osc")) -}}
{{- end }}

{{/*
Settings for the platform from .Values.platforms, as YAML, use with fromYaml.
*/}}
{{- define "otel.platformValues" -}}
{{- index .Values.platforms (include "otel.platform" .) | toYaml -}}
{{- end }}

{{/*
Filter processor conditions dropping metrics whose names fully match any of the regular expressions in .metrics,
equivalent to metric_relabel_configs drop rules. When .job is set only metrics from that scrape job are dropped.
Regular expressions must not contain backslashes or double quotes.
*/}}
{{- define "otel.dropMetricsConditions" -}}
{{- $job := .job }}
{{- range .metrics }}
- {{ printf "IsMatch(metric.name, \"^(%s)$\")%s" . (ternary (printf " and resource.attributes[\"service.name\"] == \"%s\"" $job) "" (not (empty $job))) | quote }}
{{- end }}
{{- end }}

{{/*
Filter processor settings dropping metrics whose names fully match any of the regular expressions in the list.
*/}}
{{- define "otel.dropMetricsFilter" -}}
metrics:
  metric:
    {{- include "otel.dropMetricsConditions" (dict "metrics" .) | nindent 4 }}
{{- end }}

{{/*
OTTL statements adding hostSuffix to the node name attributes in .paths, for transform processors, so data sent by
these collectors can be told apart from data sent by other collectors on the cluster, e.g. the New Relic agent. Each
entry in .paths has path, the OTTL path of the attribute, and optionally when, an extra condition. The suffix is only
added if the name doesn't already end with it, so the statements are safe to apply more than once. Outputs nothing
when hostSuffix is empty.
*/}}
{{- define "otel.nodeNameStatements" -}}
{{- with .root.Values.hostSuffix }}
{{- $suffix := . }}
{{- range $.paths }}
{{- $p := .path }}
{{- $when := ternary "" (printf " and %s" .when) (empty .when) }}
- set({{ $p }}, Concat([{{ $p }}, {{ $suffix | quote }}], "")) where {{ $p }} != nil{{ $when }} and not IsMatch({{ $p }}, {{ printf "%s$" (regexQuoteMeta $suffix) | quote }})
{{- end }}
{{- end }}
{{- end }}
