{{/*
Flux HelmRepository and HelmRelease for an upstream chart, the same pattern as the pc-dae-gitops core addons. The
wrapper chart works out the upstream chart's values, so they can depend on global.corp, which Helm can't do for a
subchart, and the upstream chart is installed as its own Helm release in the release namespace.

Usage:
  include "obs.upstreamRelease" (dict "root" $ "upstream" .Values.upstream.grafana "name" "grafana-upstream"
    "values" $values "postRenderers" $postRenderers)

  upstream:      chart, version, repository (Helm repository URL), and optionally repositorySecretName (secret with
                 the repository's username and password, i.e. for a corporate Helm repository mirror) and timeout
  name:          HelmRepository, HelmRelease and Helm release name. It must differ from the wrapper's release name,
                 the Helm release records would clash
  values:        the upstream chart's values
  postRenderers: optional, Flux post renderers, for settings the upstream chart has no values for
*/}}
{{- define "obs.upstreamRelease" -}}
{{- $root := .root -}}
{{- $upstream := .upstream }}
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata:
  name: {{ .name }}
  namespace: {{ $root.Release.Namespace }}
  labels:
    app.kubernetes.io/managed-by: {{ $root.Release.Service }}
    app.kubernetes.io/instance: {{ $root.Release.Name }}
spec:
  interval: 1h0s
  url: {{ $upstream.repository }}
  {{- with $upstream.repositorySecretName }}
  secretRef:
    name: {{ . }}
  {{- end }}
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: {{ .name }}
  namespace: {{ $root.Release.Namespace }}
  labels:
    app.kubernetes.io/managed-by: {{ $root.Release.Service }}
    app.kubernetes.io/instance: {{ $root.Release.Name }}
spec:
  interval: 5m0s
  timeout: {{ $upstream.timeout | default "5m" }}
  releaseName: {{ .name }}
  install:
    crds: CreateReplace
    {{- if $upstream.disableWait }}
    disableWait: true
    {{- end }}
    remediation:
      retries: -1
  upgrade:
    crds: CreateReplace
    {{- if $upstream.disableWait }}
    disableWait: true
    {{- end }}
    remediation:
      retries: -1
      remediateLastFailure: true
  chart:
    spec:
      chart: {{ $upstream.chart }}
      version: {{ $upstream.version | quote }}
      sourceRef:
        kind: HelmRepository
        name: {{ .name }}
  {{- with .postRenderers }}
  postRenderers:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  values:
    {{- toYaml .values | nindent 4 }}
{{- end -}}

{{/*
Set a value at a path in a values dict, creating the dicts on the path. Usage:
  {{- include "obs.set" (dict "values" $values "path" (list "global" "imageRegistry") "value" $mirror) }}
*/}}
{{- define "obs.set" -}}
{{- $d := .values -}}
{{- range (initial .path) -}}
{{- if not (kindIs "map" (get $d .)) -}}
{{- $_ := set $d . dict -}}
{{- end -}}
{{- $d = get $d . -}}
{{- end -}}
{{- $_ := set $d (last .path) .value -}}
{{- end -}}

{{/*
Append items to the list at a path in a values dict, keeping the items already there. Nothing is changed if there
are no items. Usage:
  {{- include "obs.append" (dict "values" $values "path" (list "global" "imagePullSecrets") "items" $pullSecrets) }}
*/}}
{{- define "obs.append" -}}
{{- if .items -}}
{{- $d := .values -}}
{{- range (initial .path) -}}
{{- if not (kindIs "map" (get $d .)) -}}
{{- $_ := set $d . dict -}}
{{- end -}}
{{- $d = get $d . -}}
{{- end -}}
{{- $existing := get $d (last .path) -}}
{{- if not (kindIs "slice" $existing) -}}
{{- $existing = list -}}
{{- end -}}
{{- $_ := set $d (last .path) (concat $existing .items) -}}
{{- end -}}
{{- end -}}
