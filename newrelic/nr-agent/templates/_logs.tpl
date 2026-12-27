{{- /*
Filters the logs newrelic-logging sends, to keep the data sent to New Relic small, see values.yaml's logs.
Container log files are /var/log/containers/<pod>_<namespace>_<container>-<id>.log, so the namespaces are selected by
the tail input's Path, and excluded by its Exclude_Path, before Fluent Bit reads them. Lines matching
logs.excludeLines are dropped by a grep filter, after the Kubernetes filters, on the line's log key.
Usage: {{- include "nr-agent.logs" (dict "values" $values "logs" .Values.logs) }}, $values being the nri-bundle values
*/}}
{{- define "nr-agent.logs" -}}
{{- $logging := index .values "newrelic-logging" -}}
{{- $fluentBit := $logging.fluentBit | default dict -}}
{{- $_ := set $logging "fluentBit" $fluentBit -}}
{{- $dir := "/var/log/containers" -}}
{{- with .logs.namespaces -}}
{{- $paths := list -}}
{{- range . }}{{ $paths = append $paths (printf "%s/*_%s_*.log" $dir .) }}{{ end -}}
{{- $_ := set $fluentBit "path" (join "," $paths) -}}
{{- end -}}
{{- with .logs.excludeNamespaces -}}
{{- $config := $fluentBit.config | default dict -}}
{{- $_ := set $fluentBit "config" $config -}}
{{- if not $config.inputs -}}
{{- fail "nri-bundle.newrelic-logging.fluentBit.config.inputs must be set for logs.excludeNamespaces, see values.yaml" -}}
{{- end -}}
{{- $paths := list -}}
{{- range . }}{{ $paths = append $paths (printf "%s/*_%s_*.log" $dir .) }}{{ end -}}
{{- $_ := set $config "inputs" (printf "%s    Exclude_Path      %s\n" (trimSuffix "\n" $config.inputs | printf "%s\n") (join "," $paths)) -}}
{{- end -}}
{{- with .logs.excludeLines -}}
{{- $config := $fluentBit.config | default dict -}}
{{- $_ := set $fluentBit "config" $config -}}
{{- $filter := "[FILTER]\n    Name   grep\n    Alias  nr-agent-exclude-lines\n    Match  kube.*\n" -}}
{{- range . }}{{ $filter = printf "%s    Exclude log %s\n" $filter . }}{{ end -}}
{{- $_ := set $config "extraFilters" (printf "%s%s" ($config.extraFilters | default "") $filter) -}}
{{- end -}}
{{- end -}}
