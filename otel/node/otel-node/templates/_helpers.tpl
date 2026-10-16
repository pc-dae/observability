{{/*
Helpers shared by the otel-node, otel-cluster and otel-gateway charts, keep the copies in each chart the same.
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

