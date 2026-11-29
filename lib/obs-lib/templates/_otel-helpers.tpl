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
{{- /* Inputs from the caller's dict, available here as "." */ -}}
{{- /* Bytes held by the prometheus_remote_write in-memory queue, 0 unless it is used without its WAL */ -}}
{{- $prwBytes := int .prwBytes -}}
{{- /* Chart's default memory request */ -}}
{{- $requestMemoryBytes := int .requestMemoryBytes -}}
{{- /* Smallest memory limit to set, 1Gi unless the caller gives one */ -}}
{{- $limitFloorBytes := int (default 1073741824 .limitFloorBytes) -}}
{{- /* The limit is rounded up to a multiple of 256Mi */ -}}
{{- $chunkBytes := 268435456 -}}
{{- $miBytes := 1048576 -}}
{{- /* Size the limit from the request actually used: resources.requests.memory from values when set, otherwise the default */ -}}
{{- $effectiveRequestMemoryBytes := $requestMemoryBytes -}}
{{- with dig "requests" "memory" "" (default dict .override) -}}
{{- $effectiveRequestMemoryBytes = include "otel.memoryBytes" . | float64 | ceil | int -}}
{{- end -}}
{{- /* Limit = twice the request, for working headroom, plus the in-memory PRW queue, and at least the floor */ -}}
{{- $memLimitRawBytes := max $limitFloorBytes (add (mul $effectiveRequestMemoryBytes 2) $prwBytes) -}}
{{- /* Round up to the next 256Mi: (raw + 256Mi - 1) / 256Mi, integer division, × 256Mi */ -}}
{{- $memLimitBytes := mul (int (div (add $memLimitRawBytes (sub $chunkBytes 1)) $chunkBytes)) $chunkBytes -}}
{{- /* Default request in Mi; an override's request replaces it in the merge below */ -}}
{{- $memRequestMi := int (div $requestMemoryBytes $miBytes) -}}
{{- /* CPU request as millicores, e.g. 250m, or whole cores, e.g. 1, when it is a multiple of 1000 */ -}}
{{- $cpuRequestMillicores := int .cpuRequestMillicores -}}
{{- $cpuRequest := printf "%dm" $cpuRequestMillicores -}}
{{- if eq (mod $cpuRequestMillicores 1000) 0 -}}
{{- $cpuRequest = printf "%d" (div $cpuRequestMillicores 1000) -}}
{{- end -}}
{{- /* Computed resources: CPU and memory requests and a memory limit, with no CPU limit so the collector is never throttled */ -}}
{{- $computed := dict
      "requests" (dict "cpu" $cpuRequest "memory" (printf "%dMi" $memRequestMi))
      "limits" (dict "memory" (printf "%dMi" (div $memLimitBytes $miBytes))) -}}
{{- /* Fields set in values (resources) replace the computed ones individually; deepCopy keeps $computed unchanged */ -}}
{{- $override := default dict .override -}}
{{- $resources := mergeOverwrite (deepCopy $computed) $override -}}
{{- /* Fail rendering if the final memory request is above the final limit, which Kubernetes would reject */ -}}
{{- $requestMemory := get (get $resources "requests") "memory" -}}
{{- $limitMemory := get (get $resources "limits") "memory" -}}
{{- if and $limitMemory (gt (include "otel.memoryBytes" $requestMemory | float64) (include "otel.memoryBytes" $limitMemory | float64)) -}}
{{- fail (printf "resources.requests.memory (%s) must not exceed resources.limits.memory (%s)" $requestMemory $limitMemory) -}}
{{- end -}}
{{- /* Returned as YAML; callers turn it back into a dict with fromYaml */ -}}
{{- $resources | toYaml -}}
{{- end }}

{{/*
Init container that repairs the prometheus_remote_write exporter's WAL before the collector opens it. A SIGKILL, e.g.
an OOM kill, during a write leaves a partial entry at the end of the tail segment, and the exporter then fails to start
with "log corrupt". Entries are a uvarint length followed by the data, so truncating the tail segment after its last
complete entry repairs it, losing only the write in progress. The caller supplies root, the WAL directory, and the
volume holding it, mounted at /var/lib/otelcol/victoriametrics.
*/}}
{{- define "otel.walRepairContainer" -}}
- name: repair-wal
  image: {{ include "corp.image" (list .root "docker.io/library/busybox:stable-musl") }}
  command:
    - sh
    - -c
    - |
      set -u
      WAL={{ printf "%s/prom_remotewrite" .directory | quote }}
      [ -d "$WAL" ] || { echo "No WAL at $WAL"; exit 0; }
      cd "$WAL" || exit 1
      rm -f ./*.TEMP
      TAIL=$(ls | grep -E '^[0-9]{20}(\.START|\.END)?$' | sort | tail -n 1)
      [ -n "$TAIL" ] || { echo "WAL $WAL is empty"; exit 0; }
      SIZE=$(stat -c %s "$TAIL")
      OFF=0
      while [ "$OFF" -lt "$SIZE" ]; do
        LEN=0; SHIFT=0; N=0; DONE=0
        for B in $(od -An -v -tu1 -j "$OFF" -N 10 "$TAIL"); do
          N=$((N + 1)); LEN=$((LEN + ((B & 127) << SHIFT))); SHIFT=$((SHIFT + 7))
          if [ "$B" -lt 128 ]; then DONE=1; break; fi
        done
        [ "$DONE" -eq 1 ] || break
        END=$((OFF + N + LEN))
        [ "$END" -le "$SIZE" ] || break
        OFF=$END
      done
      if [ "$OFF" -lt "$SIZE" ]; then
        echo "Truncating partial entry at the end of $WAL/$TAIL from $SIZE to $OFF bytes"
        truncate -s "$OFF" "$TAIL"
      else
        echo "WAL $WAL tail segment $TAIL is intact"
      fi
  volumeMounts:
    - name: {{ .volume }}
      mountPath: /var/lib/otelcol/victoriametrics
  securityContext:
    allowPrivilegeEscalation: false
    capabilities:
      drop:
        - ALL
    readOnlyRootFilesystem: true
    runAsNonRoot: true
    seccompProfile:
      type: RuntimeDefault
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
