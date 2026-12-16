{{/*
alerting.github's contact points and notification policy, as YAML with contactPoints and policies, the contents of
Grafana's contactpoints.yaml and policies.yaml alerting provisioning files. It fails on invalid alerting.github values.
Usage:
  {{- $github := include "grafana.githubAlerting" (dict "root" $ "credentials" "$GITHUB_ALERTS_TOKEN") | fromYaml }}
credentials is each contact point's authorization_credentials: $GITHUB_ALERTS_TOKEN, an environment variable Grafana
expands, with a static token, or {{ .token }}, which the ExternalSecret's template fills in, with the GitHub App.
Two layers expand the payload template's text before Grafana's webhook notifier renders it, so it is escaped for both:
- a Go template: the upstream chart runs tpl on each alerting file, with a static token, and External Secrets
  Operator renders the ExternalSecret's template, with the GitHub App. So "{{" becomes {{"{{"}}
- Grafana expands $VAR environment variables in provisioning files, and $$ to $, so "$" becomes "$$"
*/}}
{{- define "grafana.githubAlerting" -}}
{{- $root := .root }}
{{- $github := $root.Values.alerting.github }}
{{- if not $github.repositories }}
{{- fail "alerting.github.repositories must list at least one configuration repository when alerting.github.enabled is true" }}
{{- end }}
{{- if not (has "cluster" $github.groupBy) }}
{{- fail (printf "alerting.github.groupBy must include cluster, so each notification is for one repository, it is %v" $github.groupBy) }}
{{- end }}
{{- range (list "contactpoints.yaml" "policies.yaml") }}
{{- if hasKey ($root.Values.grafana.alerting | default dict) . }}
{{- fail (printf "grafana.alerting.%s is set, alerting.github provisions it, turn one of them off" .) }}
{{- end }}
{{- end }}
{{- $payload := $root.Files.Get "files/github-dispatch-payload.tmpl" | replace "$" "$$" | replace "{{" "{{\"{{\"}}" }}
{{- $apiUrl := trimSuffix "/" $github.apiUrl }}
{{- $receivers := list }}
{{- $routes := list }}
{{- $names := list }}
{{- range $github.repositories }}
{{- if not (and .name .repository) }}
{{- fail (printf "each alerting.github.repositories entry needs a name and a repository, got %v" .) }}
{{- end }}
{{- if not (regexMatch "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$" .repository) }}
{{- fail (printf "alerting.github.repositories %s: repository must be <owner>/<repo>, got %s" .name .repository) }}
{{- end }}
{{- if has .name $names }}
{{- fail (printf "alerting.github.repositories has two entries named %s" .name) }}
{{- end }}
{{- $names = append $names .name }}
{{- $contactPoint := printf "github-%s" .name }}
{{- $settings := dict
      "url" (printf "%s/repos/%s/dispatches" $apiUrl .repository)
      "httpMethod" "POST"
      "maxAlerts" ($github.maxAlerts | int)
      "authorization_scheme" "Bearer"
      "authorization_credentials" $.credentials
      "headers" (dict "Accept" "application/vnd.github+json" "X-GitHub-Api-Version" "2022-11-28")
      "payload" (dict "template" $payload) }}
{{- $receivers = append $receivers (dict "orgId" 1 "name" $contactPoint "receivers" (list (dict
      "uid" $contactPoint "type" "webhook" "disableResolveMessage" false "settings" $settings))) }}
{{- with .clusters }}
{{- $matcher := list "cluster" "=" (first .) }}
{{- if gt (len .) 1 }}
{{- $quoted := list }}
{{- range . }}
{{- $quoted = append $quoted (regexQuoteMeta .) }}
{{- end }}
{{- $matcher = list "cluster" "=~" (join "|" $quoted) }}
{{- end }}
{{- $routes = append $routes (dict "receiver" $contactPoint "object_matchers" (list $matcher)) }}
{{- end }}
{{- with .clusterRegex }}
{{- $routes = append $routes (dict "receiver" $contactPoint "object_matchers" (list (list "cluster" "=~" .))) }}
{{- end }}
{{- end }}
{{- $default := $github.default | default (first $names) }}
{{- if not (has $default $names) }}
{{- fail (printf "alerting.github.default is %s, which is not the name of one of alerting.github.repositories %v" $default $names) }}
{{- end }}
{{- $policy := dict "orgId" 1 "receiver" (printf "github-%s" $default) "group_by" $github.groupBy
      "group_wait" $github.groupWait "group_interval" $github.groupInterval "repeat_interval" $github.repeatInterval }}
{{- with $routes }}
{{- $_ := set $policy "routes" . }}
{{- end }}
{{- toYaml (dict
      "contactPoints" (dict "apiVersion" 1 "contactPoints" $receivers)
      "policies" (dict "apiVersion" 1 "policies" (list $policy))) }}
{{- end -}}

{{/*
alerting.github.app's checked settings, as YAML: appId and installationId, as strings, secretName, the Secret the ExternalSecret writes the provisioning
files to, label and labelValue, the alerts sidecar's label the Secret has, owner and repositories, the configuration
repositories' owner and names, which the installation token is limited to. Fails on invalid values.
*/}}
{{- define "grafana.githubApp" -}}
{{- $root := . }}
{{- $github := $root.Values.alerting.github }}
{{- $app := $github.app }}
{{- /* Helm reads numbers in values as float64, which print as e.g. 1.234567e+06, so they're converted to int64 */}}
{{- $ids := dict }}
{{- range (list "appId" "installationId") }}
{{- $id := get $app . }}
{{- if or (kindIs "float64" $id) (kindIs "int64" $id) (kindIs "int" $id) }}
{{- $id = $id | int64 | toString }}
{{- end }}
{{- if not (regexMatch "^[0-9]+$" ($id | toString)) }}
{{- fail (printf "alerting.github.app.%s must be the GitHub App's numeric %s when alerting.github.app.enabled is true, got %v" . . (get $app .)) }}
{{- end }}
{{- $_ := set $ids . $id }}
{{- end }}
{{- if not (and $app.privateKeySecret.name $app.privateKeySecret.key) }}
{{- fail "alerting.github.app.privateKeySecret must name the Secret, and its key, holding the GitHub App's private key" }}
{{- end }}
{{- if not $app.secretName }}
{{- fail "alerting.github.app.secretName must name the Secret the ExternalSecret writes Grafana's provisioning files to" }}
{{- end }}
{{- $sidecar := dig "sidecar" "alerts" dict ($root.Values.grafana | default dict) }}
{{- if eq ($sidecar.resource | default "both") "configmap" }}
{{- fail "grafana.sidecar.alerts.resource is configmap, the GitHub App's token is in a Secret, set it to secret or both" }}
{{- end }}
{{- $owners := list }}
{{- $repositories := list }}
{{- range $github.repositories }}
{{- $parts := splitList "/" .repository }}
{{- $owners = append $owners (first $parts) | uniq }}
{{- $repositories = append $repositories (last $parts) | uniq }}
{{- end }}
{{- if ne (len $owners) 1 }}
{{- fail (printf "alerting.github.repositories are owned by %v, an App installation token is for one owner's repositories, so the repositories must all have the same owner" $owners) }}
{{- end }}
{{- toYaml (dict
      "appId" $ids.appId
      "installationId" $ids.installationId
      "secretName" $app.secretName
      "label" ($sidecar.label | default "grafana_alert")
      "labelValue" ($sidecar.labelValue | default "1")
      "owner" (first $owners)
      "repositories" $repositories) }}
{{- end -}}
