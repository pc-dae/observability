> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNREVIEWED

# Mimir

The `mimir` Helm chart deploys Grafana Mimir, a metrics target for the otel gateway, beside or instead of VictoriaMetrics. By default, `mode: distributed`, for OpenShift (osc) and AWS EKS clusters, it runs in microservices mode, so each component scales on its own, with bundled MinIO object storage and Kafka ingest storage.

On Kind and other small clusters set `mode: monolithic` instead, one Mimir process with its blocks on its own volume, see [Monolithic mode](#monolithic-mode).

The chart wraps the upstream [mimir-distributed](https://github.com/grafana/mimir/tree/main/operations/helm/charts/mimir-distributed) chart 6.2.3 (Mimir 3.2.7), configured under the `mimir-distributed:` key in `values.yaml`.

## What it deploys

| Component | Default replicas | Purpose |
| --- | --- | --- |
| `mimir-gateway` | 2 | nginx in front of the other components, the only entry point: `http://mimir-gateway.<namespace>.svc` (port 80) |
| `mimir-distributor` | 2 | Receives OTLP and remote write pushes, validates them and writes them to Kafka |
| `mimir-kafka` | 1 | Ingest storage, one Kafka broker, 10Gi volume, keeps 24 hours of writes |
| `mimir-ingester-zone-a/b/c` | 3, one per zone | Read the writes from Kafka, keep the recent samples, upload blocks to MinIO every 2 hours |
| `mimir-store-gateway-zone-a/b/c` | 3, one per zone | Serve the blocks in MinIO to the queriers |
| `mimir-query-frontend`, `mimir-query-scheduler`, `mimir-querier` | 2 each | Split, queue and run PromQL queries |
| `mimir-compactor` | 1 | Compacts the blocks in MinIO and deletes those older than the retention period |
| `<release>-upstream-minio` | 1 | S3 compatible object storage for the blocks, 50Gi volume |
| `<release>-upstream-rollout-operator` | 1 | Restarts the zoned ingesters and store-gateways one zone at a time |

Mimir is single tenant: `multitenancy_enabled` is false, so clients don't send an `X-Scope-OrgID` header and every series is stored as tenant `anonymous`. Alertmanager, the ruler, the overrides exporter, the memcached caches, meta-monitoring and the continuous test are off. Grafana only queries Mimir, so it doesn't need them.

### Zone-aware replication

The ingesters and store-gateways are spread over three logical zones, as in the upstream chart's defaults. Every series goes to an ingester in each zone, so a whole zone can restart or fail without losing data or failing queries. `scaling.ingester` and `scaling.store_gateway` are totals across the zones, so use a multiple of 3. The zones are logical: to tie them to the cluster's availability zones, set `mimir-distributed.ingester.zoneAwareReplication.zones` with node selectors, see the comments in the upstream `values.yaml`.

### Single instances

MinIO and Kafka are single pods with persistent volumes. They aren't highly available, so losing the MinIO volume loses the blocks, and while Kafka is down Mimir can't accept writes. The otel gateway retries until Kafka is back. For production, use an external S3 bucket, see [External S3](#external-s3), and a replicated Kafka.

## Monolithic mode

`mode: monolithic` runs every Mimir component in one process, `-target=all`, Mimir's [monolithic mode](https://grafana.com/docs/mimir/latest/references/architecture/deployment-modes/#monolithic-mode). The chart renders it itself, [`templates/monolithic.yaml`](mimir/templates/monolithic.yaml), there's no upstream chart, Flux HelmRelease, MinIO, Kafka or rollout-operator:

| Resource | Purpose |
| --- | --- |
| StatefulSet `mimir`, one replica | Mimir, image `grafana/mimir` at the chart's `appVersion`. The blocks, the ingester's TSDB and WAL and the compactor's working files are on its `data` volume, `monolithic.storage.size`, 10Gi |
| Service `mimir-gateway`, port 80 | The same name and port as distributed mode's nginx gateway, so the [endpoints](#endpoints) are the same and the otel gateway's `targets.mimir.endpoint` and the grafana chart's `datasources.mimir.url` defaults work in both modes |
| ConfigMap `mimir-config` | Mimir's configuration |
| Ingress `mimir` | When `mimir-distributed.gateway.ingress.enabled` is true, from the same values as distributed mode, every path to `mimir-gateway`. On osc the Route in `templates/route.yaml` instead |

The rings are in memory and the blocks on the pod's own volume, so it only runs one replica and scales vertically, with `monolithic.resources`, 512Mi requested and a 2Gi limit by default, and `GOMEMLIMIT` at `monolithic.goMemLimitPercentage`, 85%, of the limit. Mimir writes the samples to the WAL, so a restart doesn't lose them, but while the pod is down the otel gateway queues the metrics and retries. It's for Kind and small clusters, not production.

The `data` volume's claim is kept when the StatefulSet is deleted or scaled down, Kubernetes' default, so a new StatefulSet reuses it. Set `monolithic.storage.persistentVolumeClaimRetentionPolicy`, the StatefulSet's [`persistentVolumeClaimRetentionPolicy`](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/#persistentvolumeclaim-retention), `whenDeleted` and `whenScaled`, each `Retain` or `Delete`, to change that. With `whenDeleted: Delete`, deleting the StatefulSet deletes its volume and all of Mimir's data, e.g. to move it to another `monolithic.storage.storageClass`, which can't be changed on an existing claim template, without deleting the PVC by hand:

```yaml
monolithic:
  storage:
    storageClass: local-node
    persistentVolumeClaimRetentionPolicy:
      whenDeleted: Delete
```

Its configuration is the monolithic defaults, then `mimir-distributed.mimir.structuredConfig`, so the single tenant, usage statistics and [limits](#limits) settings are the same as distributed mode's, then `retention.period`, then `monolithic.structuredConfig`, which wins. `scaling`, `resources` and `storage` are distributed mode only. The ruler runs too, as `-target=all` includes it, with no rules it does nothing. The pod has the `app.kubernetes.io/name: mimir` and `app.kubernetes.io/component: monolithic` labels and serves its metrics on port 8080, as distributed mode's components do, so add `monolithic` to otel-cluster's `backends` entry for Mimir's components to scrape it, see [otel](../otel/README.md#victoriametrics-and-loki-metrics) and the example below.

For a Kind cluster, sending the otel gateway's metrics to Mimir only, with Mimir Grafana's default data source:

```yaml
# mimir chart
mode: monolithic
mimir-distributed:
  gateway:
    ingress:
      enabled: true # Optional, the same values as distributed mode, see Endpoints
# otel-gateway
targets:
  victoriametrics:
    enabled: false
  mimir:
    enabled: true # http://mimir-gateway.mimir.svc/otlp
# otel-node and otel-cluster keep targets.victoriametrics enabled, it makes them send the Prometheus format metrics to the
# gateway. otel-cluster's backends: turn off victoria-metrics and victoria-metrics-operator, add
#   mimir: {enabled: true, target: victoriametrics, namespace: mimir, podLabel: app.kubernetes.io/component, podLabelValue: monolithic, port: 8080}
# grafana
datasources:
  default: mimir
  victoriametrics:
    enabled: false
  mimir:
    enabled: true # http://mimir-gateway.mimir.svc/prometheus
```

The New Relic Comparison dashboards and `metrics-tests` use MetricsQL, so they only work with VictoriaMetrics, see the repository's [README](../README.md#mimir-and-scaling-victoriametrics-and-loki).

## Local configuration

In distributed mode the wrapper exposes stable local values, which are mapped onto the upstream values. If one of the upstream values is also set under `mimir-distributed:`, the upstream value wins.

| Local value | Default | Upstream value |
| --- | --- | --- |
| `scaling.<component>` | see the table above | `mimir-distributed.<component>.replicas` |
| `resources.<component>` | none, the upstream defaults | `mimir-distributed.<component>.resources` |
| `storage.minio.size` | `50Gi` | `mimir-distributed.minio.persistence.size` |
| `storage.kafka.size` | `10Gi` | `mimir-distributed.kafka.persistence.size` |
| `storage.ingester.size` | `10Gi` | `mimir-distributed.ingester.persistentVolume.size` |
| `retention.period` | `14d` | `mimir-distributed.mimir.structuredConfig.limits.compactor_blocks_retention_period` |

The components in `scaling` are `distributor`, `ingester`, `querier`, `query_frontend`, `query_scheduler`, `store_gateway`, `compactor` and `gateway`. To scale the nginx gateway with a HorizontalPodAutoscaler instead, set `mimir-distributed.gateway.autoscaling.enabled: true` and its `minReplicas` and `maxReplicas`.

MinIO holds every block for the retention period, so size `storage.minio.size` for it. Watch `cortex_ingester_memory_series` and the pods' memory, and raise `resources.ingester` as the number of series grows.

### Limits

`mimir-distributed.mimir.structuredConfig.limits` changes these defaults:

| Limit | Value | Why |
| --- | --- | --- |
| `otel_metric_suffixes_enabled` | `true` | Adds the unit and `_total` suffixes to OTLP metric names, as the otel gateway's `prometheus_remote_write` exporter does for VictoriaMetrics, so the same dashboards work with both data sources |
| `out_of_order_time_window` | `10m` | Accepts samples retried by the otel gateway after newer ones have arrived |
| `max_label_names_per_series` | `60` | kube-state-metrics and the k8s receivers add more labels than the default of 30 |
| `max_global_series_per_user` | `3000000` | The default, 150,000, is too small for a cluster's metrics |
| `ingestion_rate`, `ingestion_burst_size` | `200000`, `2000000` | Samples a second, the default is 10,000 |

`usage_stats` is disabled, so Mimir doesn't try to report to grafana.com.

## Endpoints

| Use | URL |
| --- | --- |
| OTLP push, used by the otel gateway's `otlp_http` exporter | `http://mimir-gateway.<namespace>.svc/otlp/v1/metrics`, or the exporter's `endpoint: http://mimir-gateway.<namespace>.svc/otlp`, which adds `/v1/metrics` |
| Prometheus remote write | `http://mimir-gateway.<namespace>.svc/api/v1/push` |
| Prometheus query API, the Grafana data source URL | `http://mimir-gateway.<namespace>.svc/prometheus` |

On osc, the chart renders an edge-terminated Route called `mimir` to the gateway for the first host in `mimir-distributed.gateway.ingress.hosts`, served by the cluster's default wildcard certificate, and disables the upstream Ingress. On eks and k8s, enable the upstream gateway Ingress in the HelmRelease values:

```yaml
mimir-distributed:
  gateway:
    ingress:
      enabled: true
      ingressClassName: ${ingressClassName}
      annotations:
        cert-manager.io/cluster-issuer: local-ca-issuer
      hosts:
        - host: mimir.${dnsSuffix}
          paths:
            - path: /
              pathType: Prefix # Required, the upstream chart leaves it empty
      tls:
        - secretName: mimir-tls
          hosts:
            - mimir.${dnsSuffix}
```

Then the otel gateway on another cluster sends to `https://mimir.<dnsSuffix>/otlp` and Grafana queries `https://mimir.<dnsSuffix>/prometheus`. The gateway has no authentication. To add basic authentication, set `mimir-distributed.gateway.nginx.basicAuth`.

## OpenShift

On crc and osc, the chart removes the upstream chart's fixed `runAsUser`, `runAsGroup` and `fsGroup`, 10001 for Mimir and the rollout-operator and 1001 for Kafka, and disables MinIO's security context, as the upstream chart's comments recommend. The restricted-v2 SCC then assigns a user and group from the namespace's range, so no extra SCC or RoleBinding is needed. This hasn't been tested on an OpenShift cluster yet.

The rollout-operator creates webhook configurations and a ClusterRole, so the HelmRelease needs cluster-admin, as Flux has.

## External S3

To use an S3 bucket instead of MinIO, disable MinIO and set the common storage. On EKS, use an IAM role for the service account (IRSA) with access to the bucket, and leave out the keys:

```yaml
mimir-distributed:
  minio:
    enabled: false
  serviceAccount:
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::<account>:role/<mimir role>
  mimir:
    structuredConfig:
      common:
        storage:
          backend: s3
          s3:
            endpoint: s3.<region>.amazonaws.com
            region: <region>
      blocks_storage:
        s3:
          bucket_name: <blocks bucket>
```

For other S3 compatible stores, add `access_key_id: ${AWS_ACCESS_KEY_ID}` and `secret_access_key: ${AWS_SECRET_ACCESS_KEY}` to `s3`, put the keys in a Secret, and inject them with `mimir-distributed.global.extraEnvFrom` and `-config.expand-env=true` in each component's `extraArgs`. With MinIO enabled, the upstream chart writes MinIO's root user and password, `grafana-mimir` and `supersecret` by default, into the Mimir ConfigMap. MinIO is only reachable inside the cluster, but set `mimir-distributed.minio.rootPassword` to change the password.

## Chart dependencies

The chart doesn't list the upstream chart as a dependency. Its `templates/release.yaml` renders a Flux HelmRepository and HelmRelease called `<release>-upstream`, with the values under `mimir-distributed:` and the corporate environment settings, see [obs-lib](../lib/obs-lib/README.md). Installing the chart therefore needs Flux. The upstream chart version is set by `upstream.mimir-distributed`.

The chart depends on the `obs-lib` library chart. `charts/` and `Chart.lock` are excluded by `.gitignore`. To render the chart locally, run `helm dependency build mimir/mimir` first.

## Corporate environments

Set `global.corp.mirrorRegistry` and `global.corp.imagePullSecretName` to use a mirror registry and an image pull secret, see [obs-lib](../lib/obs-lib/README.md). The upstream chart has no global registry, so the wrapper sets each image's registry or repository to its mirror path: Mimir, nginx, Kafka, MinIO, the rollout-operator and memcached. Mimir doesn't connect outside the cluster, so it doesn't need the proxy or additional root CAs. pc-dae-gitops sets them from the `cluster-config` ConfigMap.
