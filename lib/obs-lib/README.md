> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNREVIEWED

# obs-lib

`obs-lib` is a Helm library chart shared by the charts in this repository. It does two things:

- It lets the charts run in corporate environments. These need a mirror registry, an image pull secret, a proxy and additional root CAs, such as Zscaler's.
- It deploys the upstream charts that the grafana, loki, victoria-metrics, nr-agent and nr-otel charts wrap.

It follows the pattern of the `addon-lib` chart that the pc-dae-gitops core addons use, in `mac-k8s/local-cluster/core/charts/lib`.

## Corporate environment settings

Every chart takes the same global values:

```yaml
global:
  corp:
    mirrorRegistry: ""      # registry mirroring docker.io and the other upstream registries
    imagePullSecretName: "" # docker-registry secret used to pull images
    proxy: false            # use the proxy-config ConfigMap for outbound connections
    certs: false            # trust the custom-ca ConfigMap's root CAs
```

Values can be strings, `"true"` or `"false"`, because pc-dae-gitops sets them from ConfigMap data. Each setting needs the following:

| Setting | Effect | Needs in the release namespace |
| --- | --- | --- |
| `mirrorRegistry` | Images are pulled from the mirror. The image path is unchanged, so `docker.io/otel/opentelemetry-collector-contrib` becomes `<mirror>/otel/opentelemetry-collector-contrib`, and `registry.k8s.io/kubectl` becomes `<mirror>/kubectl`. Images in a `localhost` registry, such as a Kind cluster's local registry, are not mirrored. | |
| `imagePullSecretName` | Added to the `imagePullSecrets` of every pod. | The docker-registry secret |
| `proxy` | `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY` are set from the `proxy-config` ConfigMap, for the components that connect outside the cluster. `NO_PROXY` is extended with the Kubernetes API server, `localhost`, `.svc` and `.cluster.local`. | `proxy-config` ConfigMap, keys `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY` |
| `certs` | The `custom-ca` ConfigMap's `ca-bundle.crt` is mounted at `/etc/ssl/certs/custom-ca.crt` in the same components. Go programs trust every file in `/etc/ssl/certs` as well as the public roots. | `custom-ca` ConfigMap, key `ca-bundle.crt` |

Add the cluster's node, pod and service CIDRs, and any internal registries, to `NO_PROXY` in `proxy-config`.

### What each chart does with them

Every chart applies the mirror and the image pull secret to all of its pods. The proxy and the root CAs only go to components that connect outside the cluster:

| Chart | Proxy and root CAs |
| --- | --- |
| `otel-gateway`, `otel-forwarder` | The collector, which sends to the targets. They replace the OpenShift (`osc`) proxy settings when `proxy` is true. `customCA` is unchanged: it still sets the exporters' `ca_file`. |
| `otel-node`, `otel-cluster`, `splunk-enterprise` | Not used. They only connect within the cluster. |
| `grafana` | Grafana, which downloads plugins and connects to datasources. The download-dashboards init container, which downloads dashboards from grafana.com, gets the proxy only. Its curl uses `-k` by default, see `defaultCurlOptions`. |
| `loki`, `victoria-metrics` | Not used. They don't connect outside the cluster with the default values. The victoria-metrics `syncJob` downloads from GitHub if it's enabled. |
| `nr-agent` | The proxy goes into nri-bundle's `global.proxy`, which the agents use to send to New Relic. It's read from the `proxy-config` ConfigMap's `HTTPS_PROXY` when the chart is installed, so `helm template` doesn't set it. The root CAs go to the newrelic-infrastructure pods, and to the nri-kube-events forwarder through a post renderer, because nri-kube-events has no values for extra volumes. |
| `nr-otel` | The collectors. The DaemonSet collector's `NO_PROXY` also includes the kubelet it scrapes, `$(KUBE_NODE_NAME)`, and `$(HOST_IP)`. |

## Upstream charts deployed by Flux

Helm can't set a subchart's values from the parent chart's values. So the wrapper charts don't list the upstream chart as a dependency. Instead, `obs.upstreamRelease` renders a Flux `HelmRepository` and `HelmRelease` for it, with values that the wrapper works out, in the same way as the core addons. Each wrapper's `templates/release.yaml` adds the `global.corp` settings to its upstream values, such as `.Values.grafana`, and passes the result to the upstream chart.

| Chart | Upstream values key | Upstream releases |
| --- | --- | --- |
| `grafana` | `grafana` | `<release>-upstream` |
| `loki` | `loki`, `alloy` | `<release>-upstream`, and `<release>-alloy` if `alloy.enabled` |
| `victoria-metrics` | `victoria-metrics-k8s-stack` | `<release>-upstream` |
| `nr-agent` | `nri-bundle` | `<release>-upstream` |
| `nr-otel` | `nr-k8s-otel-collector` | `<release>-upstream` |

The upstream release name must differ from the wrapper's release name, otherwise the Helm release records would clash. Set it with `upstream.<key>.releaseName`. Other settings under `upstream.<key>`:

- `chart`, `version` and `repository`: the upstream chart.
- `repositorySecretName`: a secret with the `username` and `password` for a corporate Helm repository mirror.
- `timeout`: how long Flux waits for the upstream release.

The wrapper's HelmRelease waits for the upstream HelmRelease to be ready.

Consequences of this design:

- **Flux is required.** Installing a wrapper chart with `helm install` creates the HelmRelease, which needs Flux's CRDs and controllers.
- **Some resource names have changed.** Names that the charts derive from the release name now use the upstream release name. For example, the nr-agent kubelet DaemonSet is now `nr-agent-upstream-nrk8s-kubelet`. nr-agent's OpenShift `staticUrl` and nr-otel's `ksmSelector` are now worked out from the upstream release name, so they no longer assume particular release names. grafana, loki, alloy and the VMSingle set `fullnameOverride`, so their names are unchanged; the VictoriaMetrics operator's name changes.
- **Upgrading deletes and recreates the upstream resources.** The wrapper release removes the resources it used to create from the subchart, and the upstream release creates them again. Loki's PersistentVolumeClaim, from its StatefulSet's `volumeClaimTemplates`, is kept. The VMSingle's PVC is kept too, unless `vmsingle.spec.removePvcAfterDelete` is set. If the VMSingle is deleted after the old operator has gone, it stays terminating until the new operator removes its finalizer. The upstream release fails until then, and Flux retries it.

## pc-dae-gitops

pc-dae-gitops (`mac-k8s`) sets the corporate settings from `.envrc` in the cluster repository. These are `CORP_MIRROR`, `IMAGE_PULL_SECRET_NAME`, `PROXY` and `CERTS`, which go through the `cluster-config` ConfigMap:

- Its `local-cluster/templates/helm-release` HelmRelease passes `cluster-config`'s `mirrorRegistry`, `imagePullSecretName`, `proxy` and `certs` to every app release as `global.corp` values.
- `deploy-apps.sh`, which `setup.sh` runs, creates the image pull secret and the `proxy-config` and `custom-ca` ConfigMaps in each app namespace, as `setup.sh` does for the core addon namespaces.

## Local use

The charts depend on `obs-lib` with a `file://` repository. Flux builds the dependency when it builds a chart from the GitRepository. To render a chart locally, run `helm dependency build <chart>` first, e.g. `helm dependency build otel/gateway/collector`. The otel collector charts also depend on their `config` chart, e.g. `otel/gateway/config`, so build that chart's dependencies first. `charts/` and `Chart.lock` are excluded by `.gitignore`.

## Helpers

| Helper | Output |
| --- | --- |
| `corp.image` | An image reference, using the mirror if one is set |
| `corp.imagePullSecrets`, `corp.proxyEnv`, `corp.caVolumes`, `corp.caVolumeMounts` | List items as YAML, or nothing if not required |
| `corp.settings` | All of the above as values for an upstream chart |
| `obs.upstreamRelease` | The HelmRepository and HelmRelease for an upstream chart |
| `obs.set`, `obs.append` | Set a value, or append to a list, at a path in a values dict |
| `otel.validateCluster`, `otel.platform`, `otel.platformValues`, `otel.dropMetricsFilter`, `otel.nodeNameStatements` | Cluster type and platform settings and processor settings shared by the otel charts, in `_otel-helpers.tpl` |
| `otel.remoteTargets`, `otel.targetAuthExtension`, `otel.targetExporterSecurity`, `otel.targetAuthEnv`, `otel.targetTLSVolumes`, `otel.targetTLSVolumeMounts` | Authentication and TLS settings of the otel victoriametrics and loki targets, in `_targets.tpl` |
