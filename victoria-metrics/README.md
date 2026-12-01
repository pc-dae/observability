> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNREVIEWED

# VictoriaMetrics

The `victoria-metrics` Helm chart deploys a VictoriaMetrics metrics store as a metrics target for the otel gateway: a single node VMSingle on Kind clusters, or a horizontally scalable VMCluster on OpenShift and AWS EKS clusters, see [Cluster mode](#cluster-mode). It wraps the upstream [victoria-metrics-k8s-stack](https://github.com/VictoriaMetrics/helm-charts/tree/master/charts/victoria-metrics-k8s-stack) chart (0.95.0, VictoriaMetrics v1.153.0). Upstream settings go under the `victoria-metrics-k8s-stack:` key in `values.yaml`.

Grafana, the dashboards and the datasource come from the [grafana](../grafana/README.md) chart in this repository.

## What it deploys

| Component | Purpose |
| --- | --- |
| VictoriaMetrics operator | Manages the VMSingle or VMCluster resource |
| VMSingle `vm`, `mode: single` | Single node metrics store, 14 day retention, 10Gi volume. Its own metrics are scraped by the otel-cluster collector for the VictoriaMetrics - single-node dashboard. Self-scraping is disabled with `selfScrapeInterval: 0s`; set it to e.g. `30s` to store them without otel |
| VMCluster `vm`, `mode: cluster` | vmstorage, vminsert and vmselect, each with its own replicas, see [Cluster mode](#cluster-mode) |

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
means increasing `resources` (vertical) and/or storage capacity. To scale out, use
cluster mode.

Other upstream settings remain available under `victoria-metrics-k8s-stack:`. For
example, set a storage class with:

```yaml
victoria-metrics-k8s-stack:
  vmsingle:
    spec:
      storage:
        storageClassName: gp3
```

## Cluster mode

`mode: cluster` replaces the VMSingle with a [VMCluster](https://docs.victoriametrics.com/victoriametrics/cluster-victoriametrics/), managed by the same operator. Use it on OpenShift and EKS clusters; Kind clusters keep the default, `mode: single`, whose output is unchanged.

| Component | Kind | Service | Does |
| --- | --- | --- | --- |
| vmstorage | StatefulSet, one PVC per replica | `vmstorage-vm` | Stores the data. Each sample is written to `replicationFactor` vmstorage nodes |
| vminsert | Deployment | `vminsert-vm:8480` | Receives writes and spreads them over the vmstorage nodes |
| vmselect | StatefulSet, with a cache PVC | `vmselect-vm:8481` | Serves queries and vmui, reading from every vmstorage node |

The local `scaling.cluster` values set the replicas, storage and resources, and `retention.period` sets the retention:

```yaml
mode: cluster
retention:
  period: 14d
scaling:
  cluster:
    replicationFactor: 2  # Copies of each sample, must be <= vmstorage.replicas
    vmstorage:
      replicas: 3
      storage: 20Gi
      resources: {requests: {cpu: 250m, memory: 1Gi}, limits: {memory: 2Gi}}
    vminsert:
      replicas: 2
      resources: {requests: {cpu: 100m, memory: 256Mi}, limits: {memory: 1Gi}}
    vmselect:
      replicas: 2
      cacheStorage: 2Gi
      resources: {requests: {cpu: 100m, memory: 512Mi}, limits: {memory: 2Gi}}
```

`templates/release.yaml` maps them to `vmcluster.spec` in the upstream values. As in single mode, a path also set under `victoria-metrics-k8s-stack.vmcluster.spec` wins, e.g. a storage class, or a [horizontal pod autoscaler](https://docs.victoriametrics.com/operator/api/#vmcluster) for vminsert or vmselect:

```yaml
victoria-metrics-k8s-stack:
  vmcluster:
    spec:
      vmstorage:
        storage:
          volumeClaimTemplate:
            spec:
              storageClassName: gp3
      vminsert:
        hpa:
          minReplicas: 2
          maxReplicas: 6
          metrics:
            - type: Resource
              resource: {name: cpu, target: {type: Utilization, averageUtilization: 70}}
```

The VMSingle's flags are carried over: vminsert has `-opentelemetry.usePrometheusNaming=false`, and vmselect has `-search.maxConcurrentRequests=4`. With `replicationFactor` above 1, vmselect also has `-dedup.minScrapeInterval=1ms`, which removes the copies of each sample it reads from the vmstorage nodes. With replicationFactor 2 the cluster keeps all its data, and keeps accepting writes, with one vmstorage node down. Adding vmstorage replicas spreads new data over them, but existing data isn't moved.

Switching an existing cluster from single to cluster mode doesn't move the VMSingle's data; the VMCluster starts empty.

### URLs

Cluster mode URLs carry a tenant, `0`, and a component prefix:

| Use | In the cluster | Through the ingress |
| --- | --- | --- |
| Prometheus remote write, the otel gateway's `targets.victoriametrics.endpoint` | `http://vminsert-vm.victoria-metrics.svc:8480/insert/0/prometheus/api/v1/write` | `https://victoria-metrics.<domain>/insert/0/prometheus/api/v1/write` |
| OTLP, `targets.victoriametrics.otlpEndpoint` | `http://vminsert-vm.victoria-metrics.svc:8480/insert/0/opentelemetry/v1/metrics` | `https://victoria-metrics.<domain>/insert/0/opentelemetry/v1/metrics` |
| Prometheus query API, the Grafana datasource URL | `http://vmselect-vm.victoria-metrics.svc:8481/select/0/prometheus` | `https://victoria-metrics.<domain>/select/0/prometheus` |
| vmui | `http://vmselect-vm.victoria-metrics.svc:8481/select/0/vmui/` | `https://victoria-metrics.<domain>/select/0/vmui/` |

The `curl` examples in the [repository README](../README.md) work against the cluster with `vm=https://victoria-metrics.<domain>/select/0/prometheus`.

### Ingress and Routes

The host comes from the same `victoria-metrics-k8s-stack.vmsingle.ingress` values as in single mode, so an apps.yaml entry only needs `mode: cluster` added. `/insert` goes to vminsert and every other path to vmselect:

- On `osc`, `templates/route.yaml` renders two edge Routes for the host, `victoria-metrics` to vmselect and `victoria-metrics-insert`, path `/insert`, to vminsert, served by the cluster's default wildcard certificate.
- On other cluster types, `templates/ingress.yaml` renders one Ingress, `victoria-metrics`, with the `ingressClassName`, `annotations`, `hosts` and `tls` of `vmsingle.ingress`. The upstream chart's vmcluster ingresses aren't used, because they make one Ingress per component, and two Ingresses with the same TLS secret would make cert-manager issue the same certificate twice.

The VMSingle and its Ingress are disabled in cluster mode, whatever `vmsingle.enabled` says.

## Chart dependencies

The chart doesn't list the upstream victoria-metrics-k8s-stack chart as a dependency. Its `templates/release.yaml` renders a Flux HelmRepository and HelmRelease for it, called `<release>-upstream`, with the values under `victoria-metrics-k8s-stack:` and the corporate environment settings, see [obs-lib](../lib/obs-lib/README.md). The HelmRelease installs and updates the CRDs. Installing the chart therefore needs Flux. The upstream chart version is set by `upstream.victoria-metrics-k8s-stack`.

The chart depends on the `obs-lib` library chart. `charts/` and `Chart.lock` are excluded by `.gitignore`. To render the chart locally, run `helm dependency build victoria-metrics/victoria-metrics` first.

## Corporate environments

Set `global.corp.mirrorRegistry` and `global.corp.imagePullSecretName` to use a mirror registry and an image pull secret, see [obs-lib](../lib/obs-lib/README.md). The operator pulls the VMSingle or VMCluster images from the mirror, and the image pull secret is added to the VMSingle's or VMCluster's spec. VictoriaMetrics doesn't connect outside the cluster with the default values, so it doesn't need the proxy or additional root CAs. pc-dae-gitops sets them from the `cluster-config` ConfigMap.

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
