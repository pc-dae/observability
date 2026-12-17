{{/*
alerting.rules' Grafana-managed alert rules, as YAML, the contents of Grafana's rules.yaml alerting provisioning file,
from files/kubernetes-alert-rules.yaml. It fails on invalid alerting.rules values.
Usage:
  {{- $rules := include "grafana.alertRules" (dict "root" $ "datasource" "victoriametrics" "logsDatasource" "loki") | fromYaml }}
datasource is the uid of the Prometheus type data source the metrics rules query, and logsDatasource the uid of the
Loki data source the rules with datasource: logs query, both checked by templates/release.yaml. When logsDatasource
is "" the logs rules are left out. A rule's thresholds names its alerting.rules values, logs.<name>'s window, count
and for, which replace __WINDOW__, __COUNT__ and __FOR__, or resources.<name>'s percent and for, which replace
__PERCENT__, __RATIO__, percent / 100, and __FOR__, in its expr, summary, description and logsQuery, and set its for.
Each rule is Prometheus style, like Grafana's own conversion of Prometheus rules: query A returns a series for each
thing that is wrong, B is 1 for each of A's series, whatever its value, and the threshold C fires for each. So when A
returns nothing, all is well, which is why noDataState defaults to OK, and the KubernetesMetricsMissing and
KubernetesMetricsAbsent rules alert when the metrics stop arriving.
The upstream chart runs tpl on each alerting file, so "{{" in the queries and annotations is escaped as {{"{{"}}.
Unlike the contact points' settings, Grafana doesn't expand $VAR environment variables in a rule's annotations and
query models, it reads them raw, so "$", e.g. in $labels or the math expression's $A, isn't escaped.
*/}}
{{- define "grafana.alertRules" -}}
{{- $root := .root }}
{{- $cfg := $root.Values.alerting.rules }}
{{- $defined := $root.Files.Get "files/kubernetes-alert-rules.yaml" | fromYaml }}
{{- $names := list }}
{{- range $defined.rules }}
{{- $names = append $names .name }}
{{- end }}
{{- range ($cfg.disabled | default list) }}
{{- if not (has . $names) }}
{{- fail (printf "alerting.rules.disabled has %s, which is not one of the rules %v" . $names) }}
{{- end }}
{{- end }}
{{- range (list "noDataState" "execErrState") }}
{{- if not (has (get $cfg .) (list "OK" "Alerting" "NoData" "Error" "KeepLast")) }}
{{- fail (printf "alerting.rules.%s must be OK, Alerting, NoData, Error or KeepLast, it is %v" . (get $cfg .)) }}
{{- end }}
{{- end }}
{{- if or (eq $cfg.execErrState "NoData") (eq $cfg.noDataState "Error") }}
{{- fail "alerting.rules.noDataState can't be Error, and execErrState can't be NoData" }}
{{- end }}
{{- $base := trimSuffix "/" ($cfg.runbookBaseUrl | default "") }}
{{- $rules := list }}
{{- range $defined.rules }}
{{- if not (has (.datasource | default "metrics") (list "metrics" "logs")) }}
{{- fail (printf "rule %s has datasource %s, it must be metrics or logs" .name .datasource) }}
{{- end }}
{{- $logs := eq (.datasource | default "metrics") "logs" }}
{{- if and (not (has .name ($cfg.disabled | default list))) (or (not $logs) $.logsDatasource) }}
{{- $def := . }}
{{- $for := .for }}
{{- $replace := dict }}
{{- if .thresholds }}
{{- $kind := first (splitList "." .thresholds) }}
{{- if not (has $kind (list "logs" "resources")) }}
{{- fail (printf "rule %s has thresholds %s, it must be logs.<name> or resources.<name>" .name .thresholds) }}
{{- end }}
{{- $t := get (get $cfg $kind | default dict) (trimPrefix (printf "%s." $kind) .thresholds) | default dict }}
{{- $path := printf "alerting.rules.%s" .thresholds }}
{{- $durations := list "for" }}
{{- if eq $kind "logs" }}
{{- $durations = list "window" "for" }}
{{- end }}
{{- range $key := $durations }}
{{- if not (regexMatch "^([0-9]+(ms|s|m|h|d|w|y))+$" (toString (get $t $key | default ""))) }}
{{- fail (printf "%s.%s must be a duration, e.g. 5m, it is %v" $path $key (get $t $key)) }}
{{- end }}
{{- end }}
{{- $for = toString $t.for }}
{{- if eq $kind "logs" }}
{{- if not (regexMatch "^[0-9]+$" (toString (get $t "count" | default ""))) }}
{{- fail (printf "%s.count must be a whole number of lines, e.g. 10, it is %v" $path (get $t "count")) }}
{{- end }}
{{- $replace = dict "__WINDOW__" (toString $t.window) "__COUNT__" (toString (int64 $t.count)) "__FOR__" $for }}
{{- else }}
{{- $percent := toString (get $t "percent" | default "") }}
{{- if or (not (regexMatch "^[0-9]+$" $percent)) (lt (int64 $percent) 1) (gt (int64 $percent) 100) }}
{{- fail (printf "%s.percent must be a whole number from 1 to 100, e.g. 75, it is %v" $path (get $t "percent")) }}
{{- end }}
{{- $replace = dict "__PERCENT__" (toString (int64 $percent)) "__RATIO__" (toString (divf (int64 $percent) 100)) "__FOR__" $for }}
{{- end }}
{{- end }}
{{- $rule := dict }}
{{- range $key := list "expr" "summary" "description" "logsQuery" }}
{{- $value := get $def $key | default "" | trim }}
{{- range $placeholder, $with := $replace }}
{{- $value = replace $placeholder $with $value }}
{{- end }}
{{- $_ := set $rule $key (include "grafana.escapeTpl" $value) }}
{{- end }}
{{- $labels := merge (dict "severity" .severity) ($cfg.labels | default dict) }}
{{- $annotations := dict
      "summary" $rule.summary
      "description" $rule.description
      "runbook_url" (.runbook | default (printf "%s/%s" $base (lower .name))) }}
{{- if $rule.logsQuery }}
{{- $_ := set $annotations "logs_query" $rule.logsQuery }}
{{- end }}
{{- $query := dict "refId" "A" "relativeTimeRange" (dict "from" 600 "to" 0) "datasourceUid" $.datasource
      "model" (dict "refId" "A" "expr" $rule.expr "instant" true "range" false "editorMode" "code"
        "intervalMs" 1000 "maxDataPoints" 43200 "datasource" (dict "type" "prometheus" "uid" $.datasource)) }}
{{- if $logs }}
{{- $query = dict "refId" "A" "relativeTimeRange" (dict "from" 600 "to" 0) "datasourceUid" $.logsDatasource
      "model" (dict "refId" "A" "expr" $rule.expr "queryType" "instant" "editorMode" "code"
        "intervalMs" 1000 "maxDataPoints" 43200 "datasource" (dict "type" "loki" "uid" $.logsDatasource)) }}
{{- end }}
{{- $math := dict "refId" "B" "datasourceUid" "__expr__"
      "model" (dict "refId" "B" "type" "math" "expression" "is_number($A) || is_nan($A) || is_inf($A)"
        "datasource" (dict "type" "__expr__" "uid" "__expr__")) }}
{{- $threshold := dict "refId" "C" "datasourceUid" "__expr__"
      "model" (dict "refId" "C" "type" "threshold" "expression" "B"
        "conditions" (list (dict "evaluator" (dict "type" "gt" "params" (list 0))))
        "datasource" (dict "type" "__expr__" "uid" "__expr__")) }}
{{- $rules = append $rules (dict
      "uid" (printf "k8s-%s" (lower .name))
      "title" .name
      "condition" "C"
      "data" (list $query $math $threshold)
      "noDataState" $cfg.noDataState
      "execErrState" $cfg.execErrState
      "for" $for
      "labels" $labels
      "annotations" $annotations
      "isPaused" false) }}
{{- end }}
{{- end }}
{{- $file := dict "apiVersion" 1 "groups" (list (dict
      "orgId" 1
      "name" $cfg.group
      "folder" $cfg.folder
      "interval" $cfg.interval
      "rules" $rules)) }}
{{- toYaml $file }}
{{- end -}}

{{/*
A string escaped for the upstream chart's tpl.
*/}}
{{- define "grafana.escapeTpl" -}}
{{- . | replace "{{" "{{\"{{\"}}" }}
{{- end -}}
