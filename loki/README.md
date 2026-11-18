> **Confidentiality:** Internal
> **Document Status:** DRAFT - REVIEWED BY AI

# Loki

The `loki` Helm chart deploys Grafana Loki on a Kind or AWS EKS cluster, as a logs target for the otel gateway. It runs as a single replica in monolithic mode. A Grafana Alloy DaemonSet that ships pod logs to it is available, but disabled by default.

The chart wraps two upstream charts:

- [loki](https://github.com/grafana-community/helm-charts/tree/main/charts/loki) 18.13.7 (Loki 3.7.8), configured under the `loki:` key in `values.yaml`
- [alloy](https://github.com/grafana/alloy/tree/main/operations/helm/charts/alloy) 1.13.0 (Alloy v1.20.0), configured under the `alloy:` key

The Loki chart now lives in the grafana-community repository; the copy in the `grafana` repository is no longer updated.

## What it deploys

| Component | Purpose |
| --- | --- |
| `loki` StatefulSet | Loki in monolithic mode: single tenant, filesystem storage on a 10Gi volume, 7 day retention. The push and query API is `http://loki.<namespace>.svc:3100` |
| `alloy-logs` DaemonSet | Disabled by default. When enabled, tails `/var/log/pods` on every node, including control plane nodes, and pushes the logs to Loki |

The memcached caches, gateway, canary and the read/write/backend components are off.

## Local configuration

The wrapper exposes stable local values for the common single-binary settings. They are mapped into the upstream Loki chart while all other upstream options under `loki:` continue to work.

| Local value | Default | Upstream value |
| --- | --- | --- |
| `resources.requests.cpu` | `100m` | `loki.singleBinary.resources.requests.cpu` |
| `resources.requests.memory` | `256Mi` | `loki.singleBinary.resources.requests.memory` |
| `resources.limits.memory` | `1Gi` | `loki.singleBinary.resources.limits.memory` |
| `scaling.replicas` | `1` | `loki.singleBinary.replicas` |
| `retention.period` | `168h` | `loki.loki.limits_config.retention_period` |

`retention.period` accepts a Go-duration string, for example `168h` for seven days or `720h` for 30 days. Retention remains enabled in Loki's compactor (`loki.loki.compactor.retention_enabled` is always `true`).

Existing overrides of the upstream values still work: if one of the upstream values in the table is also set under `loki:`, it wins over the local value.

> **Caveat:** `scaling.replicas > 1` is unsafe with the current filesystem storage. Monolithic Loki with multiple replicas needs a shared object store; this knob is exposed but defaults to `1`, and values greater than `1` require shared object storage.

## Endpoint for the otel gateway

The otel-gateway chart sends container logs and Kubernetes events here when `targets.loki` is enabled; see the [otel README](../otel/README.md). It uses the `otlp_http` exporter with the endpoint `http://loki.<namespace>.svc:3100/otlp`, and the exporter adds `/v1/logs`. Kubernetes events have `service_name="kubernetes-events"`.

Loki turns a fixed set of resource attributes into index labels, replacing dots with underscores: e.g. `service.name`, `k8s.namespace.name`, `k8s.pod.name` and `k8s.container.name`. It keeps the other attributes as structured metadata. `allow_structured_metadata` is enabled.

In the Kind test, a log sent with `service.name` and `k8s.namespace.name` could be queried with `{service_name="otel-gateway", k8s_namespace_name="otel"}`.

## Alloy log collection

Set `alloy.enabled: true` to collect logs without otel. Alloy labels every log stream with `cluster`, `namespace`, `pod`, `container`, `node`, `app` and `job`. Set `alloy.clusterName` to fill in the `cluster` label; it defaults to `unknown`.

## Storage

Loki uses the cluster's default storage class. You can set `loki.singleBinary.persistence.storageClass` to choose one.

On EKS, S3 is a better fit for the chunk store. The following values are a starting point but haven't been tested. They need an S3 bucket and an IAM role for the service account (IRSA) with access to it:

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

## Verification

The chart was installed with `helm install` on a Kind v0.33.0 cluster (Kubernetes v1.37.0, arm64), alongside the victoria-metrics and grafana charts. The test confirmed that:

- with the default values, only the Loki pod is deployed, and it becomes ready about 60 seconds after starting
- `telemetrygen` logs sent over OTLP/HTTP to `/otlp/v1/logs` could be queried through the Grafana Loki datasource, with the labels described above

In an earlier test with Alloy enabled, Alloy tailed the pod logs of every namespace with no push errors. The Flux HelmRelease, EKS and S3 storage have not been tested.
