{{/*
Helpers shared by the observability charts, for corporate environments. The settings are global values, so a single
set is passed to every chart and its subcharts, see README.md:

  global:
    corp:
      mirrorRegistry:      registry mirroring the upstream registries, image paths are unchanged, i.e. the mirror
                           serves docker.io/otel/opentelemetry-collector-contrib as
                           <mirrorRegistry>/otel/opentelemetry-collector-contrib
      imagePullSecretName: docker-registry secret used to pull images, it must exist in the release namespace
      proxy:               true if a proxy is needed to access the internet, the proxy-config ConfigMap, keys
                           HTTP_PROXY, HTTPS_PROXY and NO_PROXY, must exist in the release namespace
      certs:               true if additional root CAs are needed, i.e. Zscaler, the custom-ca ConfigMap, key
                           ca-bundle.crt, must exist in the release namespace

pc-dae-gitops clusters set them from the cluster-config ConfigMap and create the ConfigMaps and secret.
Values may be strings, "true" and "false", as the HelmRelease sets them from ConfigMap data.
*/}}

{{- define "corp.values" -}}
{{- (.Values.global | default dict).corp | default dict | toYaml -}}
{{- end -}}

{{- define "corp.proxyEnabled" -}}
{{- if eq (toString (fromYaml (include "corp.values" .)).proxy) "true" }}true{{ end -}}
{{- end -}}

{{- define "corp.certsEnabled" -}}
{{- if eq (toString (fromYaml (include "corp.values" .)).certs) "true" }}true{{ end -}}
{{- end -}}

{{/*
Image reference, pulled from the mirror if set, otherwise unchanged. The registry is the first path element if it
contains a "." or ":" or is localhost, otherwise docker.io. Images in a localhost registry, i.e. a Kind cluster's
local registry, are not mirrored.
Usage: include "corp.image" (list . "docker.io/library/busybox:stable-musl")
*/}}
{{- define "corp.image" -}}
{{- $ctx := index . 0 -}}
{{- $image := index . 1 -}}
{{- $mirror := (fromYaml (include "corp.values" $ctx)).mirrorRegistry | default "" | toString | trimSuffix "/" -}}
{{- $parts := splitList "/" $image -}}
{{- $first := first $parts -}}
{{- $registry := "docker.io" -}}
{{- $path := $image -}}
{{- if and (gt (len $parts) 1) (or (contains "." $first) (contains ":" $first) (eq $first "localhost")) -}}
{{- $registry = $first -}}
{{- $path = rest $parts | join "/" -}}
{{- end -}}
{{- if and $mirror (not (hasPrefix "localhost" $registry)) -}}
{{- printf "%s/%s" $mirror $path -}}
{{- else -}}
{{- $image -}}
{{- end -}}
{{- end -}}

{{/*
List items, rendered as YAML, empty if not required. Usage:

      {{- with include "corp.imagePullSecrets" . }}
      imagePullSecrets:
        {{- . | nindent 8 }}
      {{- end }}
*/}}

{{- define "corp.imagePullSecrets" -}}
{{- with (fromYaml (include "corp.values" .)).imagePullSecretName -}}
- name: {{ . }}
{{- end -}}
{{- end -}}

{{/*
Proxy environment variables, NO_PROXY is extended with the kubernetes api server and cluster local destinations
*/}}
{{- define "corp.proxyEnv" -}}
{{- if include "corp.proxyEnabled" . -}}
- name: HTTP_PROXY
  valueFrom:
    configMapKeyRef:
      name: proxy-config
      key: HTTP_PROXY
- name: HTTPS_PROXY
  valueFrom:
    configMapKeyRef:
      name: proxy-config
      key: HTTPS_PROXY
- name: PROXY_CONFIG_NO_PROXY
  valueFrom:
    configMapKeyRef:
      name: proxy-config
      key: NO_PROXY
- name: NO_PROXY
  value: "$(PROXY_CONFIG_NO_PROXY),$(KUBERNETES_SERVICE_HOST),localhost,127.0.0.1,.svc,.cluster.local"
{{- end -}}
{{- end -}}

{{/*
Root CAs, added to the image's trusted certificates, Go reads every file in /etc/ssl/certs.
The volume is named corp-ca, so it doesn't clash with a chart's own custom-ca volume.
*/}}
{{- define "corp.caVolumes" -}}
{{- if include "corp.certsEnabled" . -}}
- name: corp-ca
  configMap:
    name: custom-ca
{{- end -}}
{{- end -}}

{{- define "corp.caVolumeMounts" -}}
{{- if include "corp.certsEnabled" . -}}
- name: corp-ca
  mountPath: /etc/ssl/certs/custom-ca.crt
  subPath: ca-bundle.crt
  readOnly: true
{{- end -}}
{{- end -}}

{{/*
The settings as values for an upstream chart, see obs.upstreamRelease. Lists are empty if not required.
Usage: {{- $corp := include "corp.settings" . | fromYaml }}
  mirror:            mirror registry or ""
  pullSecrets:       list of {name: <imagePullSecretName>}
  proxyEnv:          proxy environment variables, NO_PROXY extended with the cluster local destinations
  proxyEnvFrom:      proxy environment variables without the NO_PROXY extension, for charts that add env vars in
                     an order that $(PROXY_CONFIG_NO_PROXY) can't be used in
  caVolumes:         custom-ca volume, named corp-ca
  caVolumeMounts:    custom-ca mount, in /etc/ssl/certs
*/}}
{{- define "corp.settings" -}}
{{- $corp := fromYaml (include "corp.values" .) -}}
mirror: {{ $corp.mirrorRegistry | default "" | toString | trimSuffix "/" | quote }}
pullSecrets: {{ include "corp.imagePullSecrets" . | fromYamlArray | default list | toYaml | nindent 2 }}
proxyEnv: {{ include "corp.proxyEnv" . | fromYamlArray | default list | toYaml | nindent 2 }}
proxyEnvFrom: {{ include "corp.proxyEnvFrom" . | fromYamlArray | default list | toYaml | nindent 2 }}
caVolumes: {{ include "corp.caVolumes" . | fromYamlArray | default list | toYaml | nindent 2 }}
caVolumeMounts: {{ include "corp.caVolumeMounts" . | fromYamlArray | default list | toYaml | nindent 2 }}
{{- end -}}

{{/*
Proxy environment variables from the proxy-config ConfigMap as is
*/}}
{{- define "corp.proxyEnvFrom" -}}
{{- if include "corp.proxyEnabled" . -}}
{{- range list "HTTP_PROXY" "HTTPS_PROXY" "NO_PROXY" }}
- name: {{ . }}
  valueFrom:
    configMapKeyRef:
      name: proxy-config
      key: {{ . }}
{{- end }}
{{- end -}}
{{- end -}}
