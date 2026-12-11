> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNREVIEWED

# Loki

The `loki` Helm chart deploys Grafana Loki as a logs target for the otel gateway. It has two modes, set by `mode`:

- `monolithic`, the default: a single Loki process with filesystem storage, for Kind and small clusters.
- `distributed`: Loki's microservices, each scaled separately, with chunks and indexes in object storage, for OpenShift (`osc`) and AWS EKS clusters. See [Distributed mode](#distributed-mode).

A Grafana Alloy DaemonSet that ships pod logs to Loki is available, but disabled by default.

The chart wraps two upstream charts:

- [loki](https://github.com/grafana-community/helm-charts/tree/main/charts/loki) 18.13.7 (Loki 3.7.8), configured under the `loki:` key in `values.yaml`
- [alloy](https://github.com/grafana/alloy/tree/main/operations/helm/charts/alloy) 1.13.0 (Alloy v1.20.0), configured under the `alloy:` key

The Loki chart now lives in the grafana-community repository; the copy in the `grafana` repository is no longer updated.

## What it deploys

In monolithic mode:

| Component | Purpose |
| --- | --- |
| `loki` StatefulSet | Loki in monolithic mode: single tenant, filesystem storage on a 10Gi volume, 7 day retention. The push and query API is `http://loki.<namespace>.svc:3100` |
| `alloy-logs` DaemonSet | Disabled by default. When enabled, tails `/var/log/pods` on every node, including control plane nodes, and pushes the logs to Loki |

The memcached caches, gateway, canary and the read/write/backend components are off. For distributed mode, see [Distributed mode](#distributed-mode).

## Local configuration

The wrapper exposes stable local values for the common single-binary settings. They are mapped into the upstream Loki chart while all other upstream options under `loki:` continue to work.

| Local value | Default | Upstream value |
| --- | --- | --- |
| `resources.requests.cpu` | `100m` | `loki.singleBinary.resources.requests.cpu` |
| `resources.requests.memory` | `256Mi` | `loki.singleBinary.resources.requests.memory` |
| `resources.limits.memory` | `1Gi` | `loki.singleBinary.resources.limits.memory` |
| `mode` | `monolithic` | `monolithic` or `distributed`, see [Distributed mode](#distributed-mode) |
| `scaling.replicas` | `1` | `loki.singleBinary.replicas`, monolithic mode only |
| `retention.period` | `168h` | `loki.loki.limits_config.retention_period` |

`retention.period` accepts a Go-duration string, for example `168h` for seven days or `720h` for 30 days. Retention remains enabled in Loki's compactor (`loki.loki.compactor.retention_enabled` is always `true`).

Existing overrides of the upstream values still work: if one of the upstream values in the table is also set under `loki:`, it wins over the local value.

> **Caveat:** `scaling.replicas > 1` is unsafe with the current filesystem storage. Monolithic Loki with multiple replicas needs a shared object store; this knob is exposed but defaults to `1`, and values greater than `1` require shared object storage.

## Distributed mode

Set `mode: distributed` on OpenShift and EKS clusters. The chart then deploys the upstream chart's microservices, `deploymentMode: Distributed`:

| Component | Default replicas | Purpose |
| --- | --- | --- |
| `loki-gateway` Deployment | 2 | nginx, the single entry point, the `loki-gateway:80` service. Routes each request path to its component |
| `loki-distributor` Deployment | 2 | Accepts pushes, including OTLP, and sends each stream to three ingesters |
| `loki-ingester` StatefulSet | 3 | Holds recent logs, with a 10Gi write-ahead log volume each, and flushes chunks to object storage |
| `loki-querier` Deployment | 2 | Runs queries against the ingesters and object storage |
| `loki-query-frontend` Deployment | 2 | Splits, queues and caches queries |
| `loki-query-scheduler` Deployment | 2 | Queues queries for the queriers |
| `loki-index-gateway` StatefulSet | 2 | Serves the TSDB index from object storage |
| `loki-compactor` StatefulSet | 1 | Compacts the index and applies retention and delete requests. Only one runs at a time |
| `loki-pattern-ingester` StatefulSet | 1 | Detects log patterns for the Grafana Logs Drilldown app |
| `loki-upstream-minio` StatefulSet | 1 | MinIO, the object storage, see below |

The ruler and the zone-aware ingester StatefulSets are off. The mode also changes these upstream values, which replace the monolithic ones under `loki:`: `deploymentMode`, `singleBinary.replicas: 0`, `gateway.enabled: true`, `loki.storage.type: s3`, `loki.commonConfig.replication_factor: 3`, `loki.compactor.delete_request_store: s3` and `object_store: s3` in every `loki.schemaConfig.configs` entry.

The local values below are merged into the upstream values in the same way as the monolithic ones, so a value set under `loki:`, e.g. `loki.querier.replicas`, wins:

| Local value | Default | Upstream value |
| --- | --- | --- |
| `scaling.distributed.<component>.replicas` | see the table above | `loki.<component>.replicas` |
| `scaling.distributed.<component>.resources` | `{}`, the upstream defaults | `loki.<component>.resources` |
| `storage.minio.size` | `50Gi` | `loki.minio.persistence.size` |
| `caches.enabled` | `false` | `loki.chunksCache.enabled` and `loki.resultsCache.enabled` |

The components are `ingester`, `distributor`, `querier`, `queryFrontend`, `queryScheduler`, `indexGateway`, `compactor`, `patternIngester` and `gateway`. Keep at least three ingesters, as each stream is written to three of them. The memcached caches need several GiB of memory each, enable them when queries are slow.

### Object storage

Distributed mode uses the upstream chart's bundled MinIO, a single-replica StatefulSet with two `storage.minio.size` volumes, erasure coded, so about `storage.minio.size` is usable. Its post-install job creates the `chunks` and `ruler` buckets. Helm runs it once the release is ready, but the compactor exits until its bucket exists, so the upstream release is installed and upgraded without waiting (`disableWait`), and the job runs straight away. The MinIO images on quay.io are no longer published, so the chart uses `pgsty/silo`, a MinIO fork with the same S3 API and the `mc` client. The mimir-distributed chart uses the same image.

> **Caveats:**
> - MinIO is a single pod, so it's the one part of the deployment that isn't highly available. If it's down, ingesters keep recent logs and retry their flushes, but queries for older logs fail.
> - The upstream chart has deprecated its MinIO dependency, the chart sets `ignoreMinioDeprecation: true`. Upgrading `upstream.loki.version` to a release without it needs an external S3 store, see [Storage](#storage).
> - The MinIO root user and password are the upstream defaults, set `loki.minio.rootUser` and `loki.minio.rootPassword` to change them. MinIO is only reachable inside the cluster.
> - Switching an existing deployment from monolithic to distributed doesn't move the logs in the filesystem volume to object storage.

### URLs

| Client | URL |
| --- | --- |
| otel gateway, OTLP push | `http://loki-gateway.<namespace>.svc/otlp`, the exporter adds `/v1/logs` |
| Alloy, Loki push | `http://loki-gateway.<namespace>.svc/loki/api/v1/push`. The chart points Alloy's `loki.write` at the gateway |
| Grafana datasource | `http://loki-gateway.<namespace>.svc` |
| External, through the ingress or Route | `https://loki.<dnsSuffix>`, with the same paths |

On `osc` the Route goes to the `loki-gateway` service. On other clusters the `loki.ingress` hosts, class, annotations and TLS are used for the gateway's Ingress, `loki.gateway.ingress`, which sends every path to the gateway. The upstream Ingress, which routes paths to each component's service, is disabled. On OpenShift the `loki-gateway` (uid 101), `minio-sa` (uid 1000) and `loki-memcached` (uid 11211) ServiceAccounts are bound to the `nonroot-v2` SCC, as well as `loki`.

## Endpoint for the otel gateway

The otel-gateway chart sends container logs and Kubernetes events here when `targets.loki` is enabled; see the [otel README](../otel/README.md). It uses the `otlp_http` exporter with the endpoint `http://loki.<namespace>.svc:3100/otlp`, or `http://loki-gateway.<namespace>.svc/otlp` in distributed mode, and the exporter adds `/v1/logs`. Kubernetes events have `service_name="kubernetes-events"`.

Loki turns a fixed set of resource attributes into index labels, replacing dots with underscores: e.g. `service.name`, `k8s.namespace.name`, `k8s.pod.name` and `k8s.container.name`. It keeps the other attributes as structured metadata. `allow_structured_metadata` is enabled.

In the Kind test, a log sent with `service.name` and `k8s.namespace.name` could be queried with `{service_name="otel-gateway", k8s_namespace_name="otel"}`.

## Alloy log collection

Set `alloy.enabled: true` to collect logs without otel. Alloy labels every log stream with `cluster`, `namespace`, `pod`, `container`, `node`, `app` and `job`. Set `alloy.clusterName` to fill in the `cluster` label; it defaults to `unknown`.

## Storage

Loki uses the cluster's default storage class. You can set `loki.singleBinary.persistence.storageClass` to choose one, or `loki.ingester.persistence.claims[0].storageClass` and `loki.minio.persistence.storageClass` in distributed mode.

On EKS, S3 can replace MinIO for the chunk store. The following values are a starting point but haven't been tested. They need an S3 bucket and an IAM role for the service account (IRSA) with access to it. In distributed mode also set `loki.minio.enabled: false`:

```yaml
loki:
  serviceAccount:
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::<account>:role/<loki role>
  loki:
    storage:
      type: s3
      bucketNames:
        chunks: <bucket>
        ruler: <bucket>
      s3:
        region: <region>
    schemaConfig:
      configs:
        - from: "2024-04-01"
          store: tsdb
          object_store: s3
          schema: v13
          index:
            prefix: loki_index_
            period: 24h
    compactor:
      retention_enabled: true
      delete_request_store: s3
```

## Chart dependencies

The chart doesn't list the upstream loki and alloy charts as dependencies. Its `templates/release.yaml` renders a Flux HelmRepository and HelmRelease for each, called `<release>-upstream` and `<release>-alloy`, with the values under `loki:` and `alloy:` and the corporate environment settings, see [obs-lib](../lib/obs-lib/README.md). Installing the chart therefore needs Flux. The upstream chart versions are set by `upstream.loki` and `upstream.alloy`.

The chart depends on the `obs-lib` library chart. `charts/` and `Chart.lock` are excluded by `.gitignore`. To render the chart locally, run `helm dependency build loki/loki` first.

## Corporate environments

Set `global.corp.mirrorRegistry` and `global.corp.imagePullSecretName` to use a mirror registry and an image pull secret, see [obs-lib](../lib/obs-lib/README.md). Loki and Alloy don't connect outside the cluster, so they don't need the proxy or additional root CAs. pc-dae-gitops sets them from the `cluster-config` ConfigMap.

## Deploying with pc-dae-gitops

Add a `loki` app in the `loki` namespace to `resource-descriptions/apps.yaml`, with the same `config` as the victoria-metrics app. In `mac-k8s`, add `local-cluster/apps/loki` with the following:

- `source/`: a copy of `local-cluster/apps/otel/source`.
- `kustomization.yaml`, listing `release.yaml`.
- `release.yaml`:

```yaml
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: loki
  namespace: ${nameSpace}
spec:
  interval: 1m
  timeout: 10m
  targetNamespace: ${nameSpace}
  install:
    remediation:
      retries: -1
  upgrade:
    remediation:
      retries: -1
      remediateLastFailure: true
  chart:
    spec:
      chart: ./loki/loki
      sourceRef:
        kind: GitRepository
        name: observability
        namespace: ${nameSpace}
  valuesFrom:
    - kind: ConfigMap
      name: loki-values
      valuesKey: values.yaml
      optional: true
```

Deploy it in the `loki` namespace. That's the namespace the Grafana datasource URL assumes; otherwise, change the URL in the Grafana values.

On an OpenShift or EKS cluster, set the distributed mode and the ingress in the release's values, e.g. in a pc-dae-gitops `apps.yaml` entry:

```yaml
values:
  clusterType: ${clusterType}
  mode: distributed
  storage:
    minio:
      size: 50Gi
  loki:
    ingress: # On osc, only hosts is used, for the Route
      enabled: true
      ingressClassName: ${ingressClassName}
      annotations:
        cert-manager.io/cluster-issuer: local-ca-issuer
      hosts:
        - loki.${dnsSuffix}
      tls:
        - secretName: loki-tls
          hosts:
            - loki.${dnsSuffix}
```

Then point the otel gateway's `targets.loki.endpoint` at `https://loki.${dnsSuffix}/otlp`, or `http://loki-gateway.loki.svc/otlp` on the same cluster, and the Grafana Loki datasource at `http://loki-gateway.loki.svc`.

## Verification

The chart was installed with `helm install` on a Kind v0.33.0 cluster (Kubernetes v1.37.0, arm64), alongside the victoria-metrics and grafana charts. The test confirmed that:

- with the default values, only the Loki pod is deployed, and it becomes ready about 60 seconds after starting
- `telemetrygen` logs sent over OTLP/HTTP to `/otlp/v1/logs` could be queried through the Grafana Loki datasource, with the labels described above

In an earlier test with Alloy enabled, Alloy tailed the pod logs of every namespace with no push errors. The Flux HelmRelease, EKS and S3 storage have not been tested.

Distributed mode has been rendered but not yet deployed. For `osc` and `eks`, the upstream chart rendered every component, and `loki -verify-config` (Loki 3.7.8) accepted the generated Loki configuration for each component target. The `pgsty/silo` image ran as a non-root, two-drive MinIO server, and `mc` created a bucket and stored an object in it. Monolithic mode renders the same as chart version 0.2.4.
