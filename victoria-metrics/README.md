> **Confidentiality:** Internal
> **Document Status:** DRAFT - REVIEWED BY AI

# VictoriaMetrics

The `victoria-metrics` Helm chart deploys a single node VictoriaMetrics metrics store on a Kind or AWS EKS cluster, as a metrics target for the otel gateway. It wraps the upstream [victoria-metrics-k8s-stack](https://github.com/VictoriaMetrics/helm-charts/tree/master/charts/victoria-metrics-k8s-stack) chart (0.95.0, VictoriaMetrics v1.153.0). Upstream settings go under the `victoria-metrics-k8s-stack:` key in `values.yaml`.

Grafana, the dashboards and the datasource come from the [grafana](../grafana/README.md) chart in this repository.

## What it deploys

| Component | Purpose |
| --- | --- |
| VictoriaMetrics operator | Manages the VMSingle resource |
| VMSingle `vm` | Single node metrics store, 14 day retention, 10Gi volume. Its own metrics are scraped by the otel-cluster collector for the VictoriaMetrics - single-node dashboard. Self-scraping is disabled with `selfScrapeInterval: 0s`; set it to e.g. `30s` to store them without otel |

### Metrics collection is off by default

The otel collectors collect the cluster's metrics, so the chart's own collection components are disabled: vmagent, the scrape targets (kubelet and cAdvisor, API server, CoreDNS), prometheus-node-exporter and kube-state-metrics. To collect metrics without otel, enable `vmagent`, the targets you need, `prometheus-node-exporter` and `kube-state-metrics` under `victoria-metrics-k8s-stack:`. On pc-dae-gitops Kind clusters, leave `kube-state-metrics` disabled, because it's already deployed in `kube-system`.

Alerting is also off: vmalert, alertmanager and the default rules. To add it, enable `vmalert`, `alertmanager` and `defaultRules`. Note that `defaultRules` and `syncJob` fetch rules from GitHub at deploy time.

## Endpoints for the otel gateway

All the endpoints are on `http://vmsingle-vm.<namespace>.svc:8428`:

| Protocol | Path | otel exporter |
| --- | --- | --- |
| OTLP over HTTP | `/opentelemetry/v1/metrics` | `otlphttp`, with `metrics_endpoint` set to the full URL |
| Prometheus remote write | `/api/v1/write` | `prometheusremotewrite` |

The otel gateway and forwarder default to the dashboard-safe, restart-safe Prometheus remote write path when `targets.victoriametrics` is enabled; see the [otel README](../otel/README.md). The `prometheusremotewrite` exporter's WAL is enabled on the VM PVC, persisting unsent writes so metrics survive collector restarts during a VM outage, with no change to metric names or labels. The `endpoint` is the remote-write URL. OTLP/HTTP is an opt-in alternative (`targets.victoriametrics.protocol: otlp`): it uses `otlp_http/victoriametrics` with a PVC-backed, byte-bounded persistent queue, so it is restart-safe, but it changes metric labels through resource-attribute promotion, missing `job`/`instance`, and churning `scope.*` labels. Before using OTLP in production, complete the required VM flag work (for example, `promoteAllResourceAttributes=false`, `promoteScopeMetadata=false`, `usePromCompatibleNaming=true`, and a transform to set `job`/`instance`) and validate the dashboards on a Kind cluster first. The node and cluster collectors send only Prometheus format metrics for VictoriaMetrics, i.e. kube-state-metrics, cAdvisor, kubelet, node-exporter, API server, CoreDNS, VictoriaMetrics, the VictoriaMetrics operator, Loki and the collectors' own metrics. Their labels are datapoint attributes, so they arrive with the names and labels the dashboards expect. The gateway adds a `cluster` label.

Two findings from the Kind tests explain this design:

- **Resource attribute conversion is left off.** With `resource_to_telemetry_conversion` enabled, every series got extra labels such as `k8s_pod_name`, `server_address` and `url_scheme`. Without it, metrics from OpenTelemetry receivers such as kubeletstats lose their pod labels, which is why those receivers only feed New Relic.
- **OTLP metric names are pinned.** VMSingle explicitly sets `-opentelemetry.usePrometheusNaming=false` for the opt-in OTLP path, so metric names stay in Prometheus form and counters do not get doubled suffixes such as `go_gc_cycles_gc_cycles_total_total`. This fixes names only; label behaviour still needs the validation above.

## Storage

VMSingle uses the cluster's default storage class. To choose one, e.g. on EKS, set:

```yaml
victoria-metrics-k8s-stack:
  vmsingle:
    spec:
      storage:
        storageClassName: gp3
```

## Local capacity and retention settings

Use these stable wrapper values for VMSingle's normal capacity and retention settings:

```yaml
resources:
  requests:
    cpu: 100m
    memory: 1Gi
  limits:
    memory: 2Gi
retention:
  period: 14d
scaling:
  storage: 10Gi
```

`resources` is passed to `vmsingle.spec.resources`, `retention.period` to
`vmsingle.spec.retentionPeriod`, and `scaling.storage` to
`vmsingle.spec.storage.resources.requests.storage` in the upstream chart values.
`retention.period` accepts VictoriaMetrics duration strings such as `14d`, `30d`,
or `12h`. Existing overrides of the upstream values still work: if one of these
upstream paths is also set under `victoria-metrics-k8s-stack:`, it wins over the
local value.

VMSingle does not horizontally scale — there is no replica knob; scaling VMSingle
means increasing `resources` (vertical) and/or storage capacity. Cluster mode
(`vmselect`/`vminsert`/`vmstorage`) is explicitly out of scope.

Other upstream settings remain available under `victoria-metrics-k8s-stack:`. For
example, set a storage class with:

```yaml
victoria-metrics-k8s-stack:
  vmsingle:
    spec:
      storage:
        storageClassName: gp3
```

## Chart dependencies

The chart doesn't list the upstream victoria-metrics-k8s-stack chart as a dependency. Its `templates/release.yaml` renders a Flux HelmRepository and HelmRelease for it, called `<release>-upstream`, with the values under `victoria-metrics-k8s-stack:` and the corporate environment settings, see [obs-lib](../lib/obs-lib/README.md). The HelmRelease installs and updates the CRDs. Installing the chart therefore needs Flux. The upstream chart version is set by `upstream.victoria-metrics-k8s-stack`.

The chart depends on the `obs-lib` library chart. `charts/` and `Chart.lock` are excluded by `.gitignore`. To render the chart locally, run `helm dependency build victoria-metrics/victoria-metrics` first.

## Corporate environments

Set `global.corp.mirrorRegistry` and `global.corp.imagePullSecretName` to use a mirror registry and an image pull secret, see [obs-lib](../lib/obs-lib/README.md). The operator pulls the VMSingle image from the mirror, and the image pull secret is added to the VMSingle's spec. VictoriaMetrics doesn't connect outside the cluster with the default values, so it doesn't need the proxy or additional root CAs. pc-dae-gitops sets them from the `cluster-config` ConfigMap.

## Deploying with pc-dae-gitops

Add the app to `resource-descriptions/apps.yaml`:

```yaml
  - name: victoria-metrics
    namespace: victoria-metrics
    config:
      observabilityGitHubServer: ${GITHUB_SERVER}
      observabilityGitHubOrg: pc-dae
      observabilityGitHubRepo: observability
      observabilityBranch: develop
```

In `mac-k8s`, add `local-cluster/apps/victoria-metrics` with the following:

- `source/`: a copy of `local-cluster/apps/otel/source`.
- `kustomization.yaml`, listing `release.yaml`.
- `release.yaml`:

```yaml
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: victoria-metrics
  namespace: ${nameSpace}
spec:
  interval: 1m
  timeout: 10m
  targetNamespace: ${nameSpace}
  install:
    crds: CreateReplace
    remediation:
      retries: -1
  upgrade:
    crds: CreateReplace
    remediation:
      retries: -1
      remediateLastFailure: true
  chart:
    spec:
      chart: ./victoria-metrics/victoria-metrics
      sourceRef:
        kind: GitRepository
        name: observability
        namespace: ${nameSpace}
  valuesFrom:
    - kind: ConfigMap
      name: victoria-metrics-values
      valuesKey: values.yaml
      optional: true
```

Deploy it in the `victoria-metrics` namespace. That's the namespace the Grafana datasource URL assumes; otherwise, change the URL in the Grafana values.

## Verification

The chart was installed with `helm install` on a Kind v0.33.0 cluster (Kubernetes v1.37.0, arm64), with the default values, alongside the loki and grafana charts. The test confirmed that:

- only the operator and VMSingle pods are deployed
- `telemetrygen` metrics sent over OTLP/HTTP to `/opentelemetry/v1/metrics` could be queried through the Grafana datasource
- VictoriaMetrics' own metrics (`vm_app_version`) were stored by self-scraping

The Prometheus remote write endpoint, the Flux HelmRelease, EKS and the optional collection components with these values have not been tested.
