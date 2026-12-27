> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNREVIEWED

# OpenTelemetry collectors

| Chart | Runs as | Collects |
| --- | --- | --- |
| `node/collector`, `otel-node` | DaemonSet | Container logs, host metrics, kubelet stats and cAdvisor on each node |
| `cluster/collector`, `otel-cluster` | StatefulSet | kube-state-metrics, the control plane, Kubernetes cluster metrics and events |
| `gateway/collector`, `otel-gateway` | StatefulSet | Receives from the node and cluster collectors, and exports to the targets |
| `forwarder/collector`, `otel-forwarder` | StatefulSet | Forwards from gateways and host collectors in `mode: forward` to New Relic and Splunk, and receives Loki and Prometheus format metrics on ports 4322 and 4323 before sending them to Loki, VictoriaMetrics and Mimir |
| `host/config`, `host-config` | Virtual machines | Host metrics and logs outside Kubernetes, sent to the forwarder (`mode: forward`), to the targets (`mode: direct`) or both. `host/collector` packages it as RPM and MSI config packages for the upstream otelcol-contrib packages, see [host/README.md](host/README.md) |

Each Kubernetes collector chart, in `collector`, deploys the collector and depends on a chart in `config`, e.g. `node/config` (`node-config`), which defines the collector's configuration, `collector.yaml`, as a named template. The helpers the configurations share are in [obs-lib](../lib/obs-lib/README.md). `bin/lib.sh` renders `host/config` into the virtual machine's `config.yaml`.

The rest of this README covers the node, cluster and gateway charts.

## Cluster type, role and platform

Set `clusterType` and `clusterRole` in each chart. Rendering fails if either value isn't in the tables below.

| `clusterType` | Platform | Use for |
| --- | --- | --- |
| `crc` | openshift | OpenShift Local on a MacBook |
| `osc` | openshift | OpenShift clusters (the default). Replaces `tks` |
| `eks` | kubernetes | AWS EKS |
| `k8s` | kubernetes | Any other Kubernetes cluster, e.g. Kind and Docker Desktop. pc-dae-gitops sets `k8s`. Replaces `kind` |

| `clusterRole` | Cluster |
| --- | --- |
| `hst` | Hosted cluster (the default) |
| `acm` | ACM hub |
| `mvm` | Management cluster for virtual machines |
| `mks` | Management cluster for hosted Kubernetes clusters |

The roles describe OpenShift clusters, but may be used for other cluster types in the future. The gateway adds the role to the data it sends to New Relic as the `cluster.role` resource attribute. Nothing else depends on it yet.

Settings that differ between OpenShift and Kubernetes are under `platforms.openshift` and `platforms.kubernetes` in each chart's `values.yaml`, rather than in the templates. The `otel.platform` helper selects the set to use. `crc`-only behaviour, such as the ClusterLogForwarder the gateway creates and unique host names on a MacBook, still checks `clusterType` directly. The gateway's ClusterLogForwarder receivers, on ports 4324 and 4328, are enabled on all OpenShift clusters, for a ClusterLogForwarder created by the cluster's own logging configuration. otel-node only excludes the system namespaces' container logs, `openshift*`, `kube*`, `default*`, `platform*` and `logging*`, on OpenShift.

| Setting | OpenShift | Kubernetes |
| --- | --- | --- |
| kube-state-metrics (otel-cluster) | `openshift-monitoring`, https, `https-main` port | `kube-system`, http, `http` port, as deployed by pc-dae-gitops |
| Controller manager and scheduler (otel-cluster) | `openshift-kube-*` services | kube-system pods, when `platforms.kubernetes.controlPlaneComponents` is true. Needs their metrics bound to all addresses, e.g. `resources/kind-extras/metrics.yaml` in pc-dae-gitops. Not available on EKS |
| Node CPU and memory requests (otel-cluster) | Federated from the OpenShift monitoring Prometheus | Not collected. Calculate them from `kube_pod_container_resource_requests` when querying |
| Service CA for scrapes (otel-cluster) | `service-ca.crt` | Service account `ca.crt` |
| Pod security context (otel-cluster, otel-gateway) | Assigned by the SCC | User and group 10001 |
| Filesystem mount point (otel-node hostmetrics) | `/sysroot` | `/` |
| node-exporter (otel-node, VictoriaMetrics only) | https:9100, behind kube-rbac-proxy | http:9100 |
| CoreDNS (otel-cluster, VictoriaMetrics only) | Disabled by default, not tested | kube-system pods with `k8s-app=kube-dns`, port 9153 |

## Node names

Node and host names are the node's name plus `hostSuffix`, e.g. `crc-otel` or `local-worker-otel`, for every cluster type and target.

`hostSuffix` is empty by default. Set it, to the same value in otel-node and otel-gateway, to tell the data sent by these collectors apart from that sent by other collectors on the cluster, e.g. the New Relic agent, so you can compare them. The names aren't made unique across clusters. OpenShift Local nodes are all called `crc`, and Kind clusters created with the same name have the same node names. So only one crc cluster, and one Kind or Docker Desktop cluster, can send to a New Relic account or Splunk index without their hosts being merged. The `k8s.cluster.name` attribute still tells clusters apart.

The suffix is added in both collectors. The gateway's `k8sattributes` processor resets `k8s.node.name` to the node's real name, and kube-state-metrics data from otel-cluster carries real node names in its labels. The suffix is only added if a name doesn't already end with it, so adding it more than once has no effect.

| Target | Attributes | Set by |
| --- | --- | --- |
| New Relic | Resource `host.name`, `host.id`, `k8s.node.name`, `nodeName`. Data point `k8s.node.name`, and `created_by_name` and `owner_name` of `kube_pod_info` and `kube_pod_owner` for pods owned by a node | otel-node `resource/set_unique_host` and `resource/force_node_name`. otel-gateway `transform/node_name_suffix`, `transform/kube_pod_info_node_name_suffix` and `transform/kube_pod_owner_node_name_suffix` |
| Splunk | Resource and log `k8s.node.name`, `host.name`, `kubernetes.host` | otel-node as for New Relic. otel-gateway `transform/log_node_name_suffix` and `transform/log_resource_node_name_suffix` |
| VictoriaMetrics | `node` and `nodename` labels, and the `kube_pod_info` and `kube_pod_owner` labels as for New Relic | otel-node and otel-gateway `transform/victoriametrics_node_name` |
| Loki | As for Splunk, plus resource `host.id`, and the log `node` and `event.source.host` attributes | otel-gateway `transform/loki_node_name` |

For New Relic, otel-cluster moves the kube-state-metrics `node` label to the `k8s.node.name` resource attribute, so the gateway adds the suffix to it with the other node names.

## Targets

Enable the targets in the `targets` values of each chart. The gateway exports to them, and the node and cluster collectors only send the data the enabled targets need.

| Target | Default | Receives |
| --- | --- | --- |
| `newrelic` | enabled | Metrics and Kubernetes events, after the New Relic specific processing. Set `endpoint` in otel-gateway. With `logs.enabled`, the logs too, see [New Relic logs](#new-relic-logs) |
| `splunk` | enabled | Container logs, when `logging.enabled` is also true (otel-gateway). Set `endpoint` and `index` in otel-gateway |
| `victoriametrics` | disabled | Prometheus format metrics: kube-state-metrics, cAdvisor, kubelet `/metrics`, node-exporter, API server, CoreDNS, VictoriaMetrics, Loki and the collectors' own metrics |
| `mimir` | disabled | otel-gateway only, the same Prometheus format metrics as `victoriametrics`, sent to Mimir by a separate pipeline using OTLP, see [Mimir](#mimir) |
| `loki` | disabled | Container logs and Kubernetes events |
| `tempo` | disabled | otel-gateway only, the traces applications send to the gateway, see [Traces](#traces) |

### New Relic low data mode

For a New Relic account with an ingest limit, e.g. the free tier's 100 GB a month, set otel-gateway's `targets.newrelic.lowDataMode.enabled` to true. The gateway then sends less to New Relic. VictoriaMetrics, Mimir, Loki and Splunk still get everything, and the node and cluster collectors don't change.

```yaml
targets:
  newrelic:
    lowDataMode:
      enabled: true
      metricsInterval: 5m
      dropMetrics: ['apiserver_.*', 'etcd_.*', 'workqueue_.*', 'rest_client_.*', 'authentication_.*', 'authorization_.*', 'scheduler_.*', 'go_.*', 'process_.*']
      logs:
        minSeverity: WARN
        keepUnknownSeverityMatching: '(?i)(\b(warn(ing)?|err(or)?|fatal|panic|crit(ical)?)\b|exception)'
```

| Setting | Default | Effect | Processor |
| --- | --- | --- | --- |
| `metricsInterval` | `5m` | Each series' latest value is sent once per interval, rather than every collection, 60 seconds by default, so about a fifth of the data points. Applies to gauges, summaries and cumulative sums and histograms. Delta sums, e.g. kube-state-metrics' counters and the disk and network I/O, and non-monotonic sums are sent as they arrive, so their totals stay right. `""` sends every collection | `interval/newrelic_low_data`, last but `batch/metrics` in `metrics/nr` |
| `dropMetrics` | The control plane's Prometheus metrics | Regular expressions, the metrics whose names they fully match aren't sent. New Relic's pages don't use the defaults: the API server's, etcd's, the scheduler's and the client libraries' metrics, and the Prometheus format `go_*` and `process_*` metrics, not the hostmetrics `process.*` ones. No backslashes or double quotes, use `[.]` for a dot. `[]` drops none | `filter/newrelic_low_data_metrics`, first in `metrics/nr` |
| `logs.minSeverity` | `WARN` | Logs and Kubernetes events with a lower severity aren't sent: `TRACE`, `DEBUG`, `INFO`, `WARN`, `ERROR` or `FATAL`. Kubernetes' Normal events are `INFO`, its Warning events `WARN`, so only warnings are sent | `filter/newrelic_low_data_logs`, in `logs/k8s_events_newrelic`, and in `logs/newrelic_logs` when [New Relic logs](#new-relic-logs) are on |
| `logs.keepUnknownSeverityMatching` | warn, error, fatal, panic, critical or exception | Logs without a severity, e.g. container logs the collectors don't parse, are only sent when their body matches this regular expression. `""` sends them all | `filter/newrelic_low_data_logs` |

Things to know:

- The metrics' charts in New Relic have a point every 5 minutes, so use a time window of at least 30 minutes. `metrics-tests/run-tests.py`'s default 10 minute window has only one or two points, so it compares New Relic and VictoriaMetrics less well, and its control plane tests have no New Relic data.
- The interval processor keeps each series' latest value in the gateway pod's memory until the interval ends, and a restart loses the interval's values. A gateway pod receives a node's metrics on one connection, so each series is normally aggregated by one pod. If a node collector reconnects to the other pod within an interval, that series can be sent twice in that interval.
- The logs filter is in the gateway's New Relic logs pipelines only: the Kubernetes events, and, with [New Relic logs](#new-relic-logs) on, the container, ClusterLogForwarder and control plane logs. host-config's journald and Windows Event Log logs don't go through the gateway, so low data mode doesn't filter them.
- To see what New Relic ingests, run `FROM NrConsumption SELECT sum(GigabytesIngested) WHERE productLine = 'DataPlatform' FACET usageMetric SINCE 1 day ago` in New Relic, before and after enabling it. `bin/ci-otel-collectors.sh` runs the filters on sample metrics and logs and checks what they send.

### New Relic logs

`targets.newrelic.logs.enabled` sends the logs to New Relic as well as the metrics and events. It is off by default, and the New Relic output doesn't change while it is off. New Relic takes the same logs as Splunk and Loki: the container logs, and on OpenShift the ClusterLogForwarder's application, infrastructure and, with `auditLogging`, audit and control plane logs. It needs `targets.newrelic.enabled` and the `newrelic-key` secret, the logs use the same licence key as the metrics.

| Chart | Set | Effect |
| --- | --- | --- |
| otel-node | `targets.newrelic.logs.enabled: true` | Sends the container logs to the gateway, also when Splunk and Loki are disabled |
| otel-gateway | `targets.newrelic.logs.enabled: true` | The `logs/newrelic_logs` pipeline gets the logs the Splunk and Loki pipelines get. In `mode: direct` its `otlp_http/newrelic_container_logs` exporter sends them to `targets.newrelic.endpoint`, port 4318, in `mode: forward` `otlp_http/forward_newrelic_container_logs` sends them to the forwarder's `newrelic-logs` endpoint |
| otel-forwarder | `targets.newrelic.logs.enabled: true` | Sends what the `newrelic-logs` endpoint receives, the logs and the Kubernetes events, with `otlp_http/newrelic_logs`, rather than the metrics' `otlp_http/newrelic` |
| host-config | `targets.newrelic.logs.enabled: true` | Sends the journald or Windows Event Log logs to New Relic, `otlp_http/newrelic_logs` in `mode: direct`, or to the forwarder's `newrelic-logs` endpoint in `mode: forward` |

The logs have a pipeline, exporter and persistent queue of their own, in the logs store, so New Relic being slow or down doesn't hold up Splunk, Loki or the New Relic metrics. The queue is sized from `logs.newrelic.MiBPerMinute`, and the gateway's and forwarder's logs PVC grows with it.

The gateway's `resource/newrelic_logs` processor removes the Splunk attributes otel-node adds when `targets.splunk` is enabled, `com.splunk.source` and `com.splunk.sourcetype`, and sets `k8s.cluster.name` and `cluster.role`. `resource/chart` adds the gateway's version, and with `hostSuffix` the node names have the suffix, as in Splunk. In New Relic, query them with NRQL, e.g.:

```sql
SELECT * FROM Log WHERE k8s.cluster.name = 'voters' AND k8s.namespace.name = 'voters' SINCE 30 minutes ago
```

`bin/ci-otel-collectors.sh`, run by CI, validates the configs with the logs on in each mode, checks the pipelines, and sends a sample container log through the rendered processor and exporter to a local server.

### Mimir

otel-gateway's `targets.mimir` sends the metrics the node and cluster collectors send for VictoriaMetrics to Mimir as well, so Grafana can query either. Its `metrics/mimir` pipeline is separate from `metrics/victoriametrics`, each gets its own copy of the metrics and has its own persistent sending queue, so one backend being slow or down doesn't hold up the other.

- Enable `targets.mimir` in otel-gateway. Keep `targets.victoriametrics` enabled in otel-node and otel-cluster, it makes them send the metrics to the gateway. In otel-gateway, `targets.victoriametrics` can be disabled to send them to Mimir only.
- The gateway sends OTLP, `otlp_http/mimir`, to `targets.mimir.endpoint`, by default the mimir chart's `http://mimir-gateway.mimir.svc/otlp`. Mimir converts the metrics to Prometheus format, so the gateway does less work than for VictoriaMetrics' `prometheus_remote_write` exporter. The mimir chart's `otel_metric_suffixes_enabled` names them as that exporter does, so the dashboards work with both. VictoriaMetrics' series also have `otel_scope_name` and `otel_scope_version` labels, Mimir's don't, no dashboard uses them.
- `targets.mimir` has the same `auth` and `tls` settings as the other remote targets, its default secret is `mimir-auth`. The queue is sized from `metrics.mimir.MiBPerMinute` and its PVC is `otel-mimir-storage`.
- In `mode: forward` the gateway sends the metrics to the forwarder's victoriametrics endpoint, and the forwarder's `targets.mimir` writes them to Mimir, as well as, or instead of, its `targets.victoriametrics`.

### Traces

otel-gateway receives applications' traces with OTLP when a traces target is enabled. `targets.tempo` sends them to Tempo, deployed by the [tempo](../tempo/README.md) chart, and `targets.newrelic.traces` sends them to New Relic. The node and cluster collectors don't handle traces, applications send them to the gateway directly:

- The gateway's `gateway-collector` Service gets ports 4317, OTLP/gRPC, and 4318, OTLP/HTTP, for the `otlp/traces` receiver. Set an application's `OTEL_EXPORTER_OTLP_ENDPOINT` to `http://gateway-collector.<otelNamespace>.svc:4318`.
- Each target has a pipeline of its own, `traces/tempo` and `traces/newrelic`, both fed by `otlp/traces`. Each gets its own copy of the spans and its own sending queue, so a slow or failing target doesn't hold up the other. Both add the pod's Kubernetes attributes, with `k8sattributes` matching the connection's IP address, and `k8s.cluster.name`.
- `targets.tempo.endpoint` defaults to the tempo chart's `http://tempo.tempo.svc:4318`, and the exporter adds `/v1/traces`. It has the same `auth` and `tls` settings as the other remote targets, and its default secret is `tempo-auth`.
- `targets.newrelic.traces.samplingPercentage`, 100 by default, sends that percentage of the traces to New Relic, e.g. for an account with an ingest limit. The `probabilistic_sampler` keeps or drops whole traces, using their trace ID. Tempo still gets every trace. New Relic shows the traces on its distributed tracing and APM pages, and NRQL can query them, `FROM Span`.
- The sending queues are in memory, sized by `traces.queueSize` batches, so spans still queued when the gateway restarts are lost. `traces.batch` sets the batch sizes.
- Traces are only supported in `mode: direct`, because the forwarder has no traces targets. Rendering fails otherwise.
- With traces on, the gateway's self metrics also keep the spans' receiver and exporter counters, `otelcol_receiver_accepted_spans`, `otelcol_receiver_refused_spans`, `otelcol_exporter_sent_spans` and `otelcol_exporter_send_failed_spans`.

`bin/ci-otel-collectors.sh`, which CI runs, does the following:

- validates the configs with each target on
- checks the pipelines, ports, auth, TLS and sampler
- checks that forward mode and invalid sampling percentages are refused
- sends a sample trace through the rendered receiver, processors and Tempo exporter to a local server

### VictoriaMetrics and Loki metrics

When `targets.victoriametrics` is enabled, otel-cluster also scrapes the VictoriaMetrics, VictoriaMetrics operator and Loki pods deployed by the charts in this repository, every 30 seconds (`backendScrapeInterval`). The Grafana VictoriaMetrics and Loki dashboards use these metrics. Each entry under `backends` in the otel-cluster values selects pods by namespace and label and scrapes one container port. The entry's key is the `job` label, and `target` names the target it belongs to:

| Job | Target | Namespace | Pod label | Port |
| --- | --- | --- | --- | --- |
| `victoria-metrics` | `victoriametrics` | `victoria-metrics` | `app.kubernetes.io/name=vmsingle` | 8428 |
| `victoria-metrics-operator` | `victoriametrics` | `victoria-metrics` | `app.kubernetes.io/name=victoria-metrics-operator` | 8080 |
| `loki` | `loki` | `loki` | `app.kubernetes.io/name=loki` | 3100 |

A backend is only scraped when its target is enabled and its `inCluster` setting in the otel-cluster values is true, the default. Change `namespace` if the charts are deployed elsewhere, or set `enabled: false` to stop a scrape.

The victoria-metrics chart's `mode: cluster` and the mimir chart need more entries. Loki's `mode: distributed` pods keep the `app.kubernetes.io/name=loki` label and port 3100, so the `loki` entry scrapes them all:

```yaml
backends:
  victoria-metrics:
    enabled: false # No vmsingle in cluster mode
  vmstorage: {enabled: true, target: victoriametrics, namespace: victoria-metrics, podLabel: app.kubernetes.io/name, podLabelValue: vmstorage, port: 8482}
  vminsert: {enabled: true, target: victoriametrics, namespace: victoria-metrics, podLabel: app.kubernetes.io/name, podLabelValue: vminsert, port: 8480}
  vmselect: {enabled: true, target: victoriametrics, namespace: victoria-metrics, podLabel: app.kubernetes.io/name, podLabelValue: vmselect, port: 8481}
  mimir: {enabled: true, target: victoriametrics, namespace: mimir, podLabel: app.kubernetes.io/name, podLabelValue: mimir, port: 8080}
```

The Mimir entry's target is `victoriametrics` because otel-cluster sends these metrics to the gateway with the others, which writes them to VictoriaMetrics, Mimir or both.

### Apps' metrics

otel-cluster can also scrape apps' pods that opt in with the usual annotations, for VictoriaMetrics and Mimir, when `targets.victoriametrics` is enabled. It is off by default. Turn it on for the namespaces the apps run in:

```yaml
podAnnotationScrape:
  enabled: true
  namespaces: [voters] # Required when enabled
  interval: 30s
```

The `kubernetes-pods` job scrapes the running pods in those namespaces annotated `prometheus.io/scrape: "true"`:

| Annotation | Default | Effect |
| --- | --- | --- |
| `prometheus.io/port` | each container port | The port scraped. Set it, otherwise each of the pod's container ports is scraped |
| `prometheus.io/path` | `/metrics` | The path scraped, e.g. `/actuator/prometheus` for Spring Boot |
| `prometheus.io/scheme` | `http` | `http` or `https` |

The series have `job="kubernetes-pods"` and `namespace`, `pod` and `app`, the pod's `app` label. The collector's ClusterRole already lists and watches pods in every namespace. `bin/ci-otel-collectors.sh` runs the job's relabelling on targets like the ones Kubernetes discovery gives annotated pods, and checks which are scraped, at which path, and with which labels.

### VictoriaMetrics and Loki on another cluster

VictoriaMetrics and Loki can run on a different cluster from the one being monitored. On the monitored cluster:

- In otel-gateway, set `targets.victoriametrics.endpoint` and `targets.loki.endpoint` to URLs that reach the services on the other cluster, e.g. through a route or ingress.
- In otel-cluster, set `inCluster: false` for the remote targets. Their pods aren't scraped, because they don't run on this cluster. The VictoriaMetrics and Loki metrics come from otel-cluster on the cluster where they're deployed, with `inCluster` left as true.

VictoriaMetrics and Loki can be on different clusters, so `inCluster` is set for each target separately. With VictoriaMetrics remote and Loki local, otel-cluster still scrapes Loki and sends its metrics to the remote VictoriaMetrics.

#### Authentication and TLS

Remote endpoints often need credentials and a private CA. Each of `targets.victoriametrics` and `targets.loki` in otel-gateway has optional `auth` and `tls` settings. The secrets and ConfigMaps they name must exist in `otelNamespace`.

| Setting | Default | Effect |
| --- | --- | --- |
| `auth.type` | `none` | `basic` reads keys `username` and `password` from `auth.secretName`. `bearer` reads key `token` and sends it as a bearer token |
| `auth.secretName` | `victoriametrics-auth`, `loki-auth` | Secret holding the credentials, required when `auth.type` isn't `none` |
| `tls.caConfigMap` | empty | ConfigMap with key `ca.crt` holding the endpoint's CA. When it's empty and the endpoint uses https, the `custom-ca` ConfigMap is used if `customCA.enabled` is true, otherwise the image's public roots |
| `tls.caKey` | empty | The `caConfigMap` key holding the CA, if it isn't `ca.crt`, e.g. `CA.cer` in the mac-k8s `local-ca` ConfigMap |
| `tls.clientCertSecret` | empty | `kubernetes.io/tls` secret (keys `tls.crt` and `tls.key`) for mutual TLS |
| `tls.serverName` | empty | Overrides the server name used to verify the endpoint's certificate |
| `tls.insecureSkipVerify` | `false` | Skips verifying the endpoint's certificate, for testing only |

For example, with basic authentication to VictoriaMetrics and a bearer token for Loki, both behind a private CA:

```yaml
targets:
  victoriametrics:
    enabled: true
    endpoint: https://vminsert.hub.example.com/api/v1/write
    auth:
      type: basic                  # secret victoriametrics-auth, keys username and password
    tls:
      caConfigMap: hub-ca          # key ca.crt
  loki:
    enabled: true
    endpoint: https://loki.hub.example.com/otlp
    auth:
      type: bearer                 # secret loki-auth, key token
    tls:
      caConfigMap: hub-ca
```

With the defaults, the VictoriaMetrics and Loki exporter settings are the same as before these settings were added.

Use the same `targets` settings in all three charts. The gateway also takes the endpoints, and otel-cluster takes `inCluster`:

```yaml
targets:
  newrelic:
    endpoint: https://otlp.eu01.nr-data.net
  splunk:
    endpoint: https://splunk-hec.kuberenetes.local.internal
    index: main
  victoriametrics:
    enabled: true
    endpoint: http://vmsingle-vm.victoria-metrics.svc:8428/api/v1/write   # Prometheus remote write
  loki:
    enabled: true
    endpoint: http://loki.loki.svc:3100/otlp                               # OTLP, the exporter adds /v1/logs
```

If `targets.newrelic` is disabled, the gateway doesn't need the `newrelic-key` secret; if `targets.splunk` is disabled, it doesn't need the `splunk-hec-token` secret. Rendering fails if no target is enabled.

### How the VictoriaMetrics pipelines work

The New Relic pipelines change the data, e.g. by converting counters to deltas, filtering low data mode metrics and renaming. So the VictoriaMetrics copy branches off at the receivers, before any of that processing.

The node and cluster collectors send the Prometheus format metrics to the gateway on port 4329. The gateway adds a `cluster` label set from `clusterName` and writes them to VictoriaMetrics using Prometheus remote write. The OpenTelemetry receivers (hostmetrics, kubeletstats, k8s_cluster) only feed New Relic, because their Kubernetes attributes are resource attributes, which Prometheus remote write drops.

The kube-state-metrics, cAdvisor and control plane scrapes are shared between the targets. When `targets.victoriametrics` is enabled, their `drop_metrics` lists move from `metric_relabel_configs` to filter processors in the New Relic pipelines. That way New Relic gets the same metrics and VictoriaMetrics gets the full set. Use `drop_metrics.victoriametrics` in otel-node and otel-cluster to drop metrics from the VictoriaMetrics pipelines.

Every collector scrapes its own metrics at `127.0.0.1:8888`, so a `pod` label keeps each collector's series separate in VictoriaMetrics.

The VictoriaMetrics pipelines label the control plane and kubelet series as the [kubernetes-mixin](https://github.com/kubernetes-monitoring/kubernetes-mixin) alert rules and dashboards select them. These labels reach VictoriaMetrics and Mimir, not New Relic:

| Scrape | `job` and `metrics_path` labels in VictoriaMetrics and Mimir | Processor |
| --- | --- | --- |
| otel-cluster's `kubernetes-apiserver` | `job="apiserver"` | `transform/prometheus_job_names` |
| otel-cluster's `controller-manager` | `job="kube-controller-manager"` | `transform/prometheus_job_names` |
| otel-cluster's `scheduler` | `job="kube-scheduler"` | `transform/prometheus_job_names` |
| otel-node's kubelet `/metrics` | `job="kubelet", metrics_path="/metrics"` | a static label on the scrape |
| otel-node's cAdvisor | `job="kubelet", metrics_path="/metrics/cadvisor"` | `transform/prometheus_metrics_path` |

The scrapes' `job_name`s are unchanged, so New Relic's `job_label` attribute and the `drop_metrics` lists still use `kubernetes-apiserver`, `controller-manager` and `scheduler`. `bin/ci-otel-collectors.sh`, run by CI, checks the processors are only in the VictoriaMetrics pipelines and runs them on sample metrics.

## Corporate environments

Set `global.corp` to use a mirror registry, an image pull secret, a proxy and additional root CAs, see [obs-lib](../lib/obs-lib/README.md). All the charts pull their images from the mirror with the image pull secret. The gateway and forwarder collectors also use the proxy and trust the root CAs when they send to the targets, instead of the OpenShift (`osc`) proxy settings. `customCA` is unchanged. pc-dae-gitops sets them from the `cluster-config` ConfigMap.

The charts depend on the `obs-lib` library chart, so run `helm dependency build` before rendering them locally, e.g. `helm dependency build otel/gateway/config` then `helm dependency build otel/gateway/collector`.

## Changing the gateway's storage

The gateway is a StatefulSet with a volume claim template for each persistent queue: `otel-logs-storage` and `otel-metrics-storage` always, `otel-victoriametrics-storage`, `otel-mimir-storage` and `otel-loki-storage` when those targets are on. Kubernetes doesn't let a StatefulSet's `volumeClaimTemplates` change, so without help an upgrade that switches a metrics target, e.g. VictoriaMetrics to Mimir, turns one on or off, or changes a queue's size or `storage.storageClassName`, fails with `spec.volumeClaimTemplates: ... field is immutable`, and Flux rolls it back.

The chart's `gateway-recreate-statefulset` hook, a Job that runs before each upgrade and rollback, handles this. It compares the live `gateway-collector` StatefulSet's volume claim templates, their names, sizes and storage class, with the ones the release renders. When they differ it runs `kubectl delete statefulset gateway-collector --cascade=foreground`, which deletes the StatefulSet and its pods, and the upgrade then creates them again, with the new volumes' PersistentVolumeClaims. The gateway receives nothing while its pods drain and restart, the node and cluster collectors queue the data and send it when it is back.

It doesn't leave the pods running, `--cascade=orphan`, as #50 first did. The new StatefulSet adopted them, they restarted on the new config without the new volumes, e.g. `mkdir /var/lib/otelcol/mimir: permission denied`, and a StatefulSet doesn't replace a pod that isn't Ready, so the upgrade stalled until someone deleted the pod (#49). When nothing changed, or there is no StatefulSet yet, it does nothing. Its ServiceAccount's Role can only get, watch and delete `statefulsets/gateway-collector` in `otelNamespace`.

- The PersistentVolumeClaims of a target that was turned off, e.g. `otel-victoriametrics-storage-gateway-collector-0`, are left, as a StatefulSet never deletes them. Delete them when their queue is no longer needed.
- A larger queue size changes the template, but not the existing claims, which keep their size. Resize those by hand, where the storage class allows expansion.
- The Job uses `recreateStatefulSet.kubectlImage`, `registry.k8s.io/kubectl`, pulled from the mirror when one is set, with busybox's shell, as the kubectl image has none. Set `recreateStatefulSet.enabled` to false to turn it off, an upgrade that changes the templates then needs the StatefulSet deleted by hand, as above.

`bin/ci-otel-collectors.sh`, run by CI, checks the hook expects the volume claim templates the StatefulSet renders, with VictoriaMetrics, with Mimir and with both, and runs its script, as rendered, with a stub kubectl.

## Changing the forwarder's storage

The forwarder, `otel/forwarder/collector`, is a StatefulSet too, `forwarder-collector`, with a volume claim template for each persistent queue: `otel-logs-storage` and `otel-metrics-storage` always, `otel-victoriametrics-storage` when the VictoriaMetrics target is on with OTLP or its WAL, and `otel-loki-storage` when the Loki target is on. So turning either target on or off, or changing a queue's size or `storage.storageClassName`, would fail the upgrade in the same way.

Its `forwarder-recreate-statefulset` hook works like the gateway's, see [Changing the gateway's storage](#changing-the-gateways-storage): before each upgrade and rollback it compares the live `forwarder-collector` StatefulSet's volume claim templates with the ones the release renders, and when they differ deletes the StatefulSet and its pods with `--cascade=foreground`, so the upgrade creates them again on the new templates. The forwarder receives nothing while its pods drain and restart, the gateways queue the data in their persistent queues. Its Role can only get, watch and delete `statefulsets/forwarder-collector` in `otelNamespace`. The same caveats apply: delete the PersistentVolumeClaims of a target you turned off, e.g. `otel-loki-storage-forwarder-collector-0`, when its queue is no longer needed, and resize existing claims by hand. `recreateStatefulSet.enabled` and `recreateStatefulSet.kubectlImage` in the forwarder's values work as the gateway's do.

`bin/ci-otel-collectors.sh` checks the forwarder's hook in the same way, with no targets, with VictoriaMetrics, with Loki, and with both and a storage class.

## A gateway that refuses all data

The gateway, and the node and cluster collectors, start each pipeline with a `memory_limiter` processor. Above its soft limit it refuses what the receivers get, and the senders keep it in their persistent queues and retry. When upstream collectors replay a backlog, e.g. after the cluster slept or the gateway restarted, the gateway's live heap can stay above the soft limit even after a forced GC, without reaching the container's memory limit. It then refuses everything, nothing restarts it, and no metrics or logs reach the backends: Grafana's `KubernetesMetricsMissing` or `KubernetesMetricsAbsent` alert fires, see [Alert rules](../grafana/README.md#alert-rules).

**Symptoms.** The gateway's log repeats `Memory usage is above soft limit. Refusing data.`, or `Forcing a GC.` and `Forced GC did not reclaim enough memory`, with `cur_mem_mib` about the same each time, and the upstream collectors' logs have `Unavailable` export failures, or `HTTP 503 data refused due to high memory usage`. The gateway's `otelcol_receiver_refused_metric_points` and `otelcol_receiver_refused_log_records` rise faster than `otelcol_receiver_accepted_*`, or while they don't rise at all, and the upstream collectors' `otelcol_exporter_queue_size` grows. The gateway can refuse most data while accepting some, so the backends get part of the metrics and alerts fire on partial data. Its own `otelcol_exporter_queue_size` and `otelcol_exporter_in_flight_requests` can be 0 while its heap, `otelcol_process_runtime_heap_alloc_bytes`, stays above the soft limit, so the memory isn't in its sending queues, see [Profiling the gateway](#profiling-the-gateway).

**Automatic recovery.** The otel-gateway chart's liveness probe restarts the gateway when its receivers have refused more than `refusalRestart.maxRefusedPercent`, 50 by default, of the items they received, accepted and refused, over the last `refusalRestart.minutes`, 10 by default. Receiving nothing doesn't restart it. Set `maxRefusedPercent` lower to restart it sooner on partial refusal, 0 restarts it on any refusal. The probe adds the receivers' counters to `/utils/refusal-window`, in an emptyDir, each time it runs, and logs, in the pod's events, how much was refused when it fails. A restart frees the heap. The upstream collectors keep what was refused in their persistent queues and send it again, so nothing is lost unless it is older than `maxElapsedMinutes`. Set `refusalRestart.enabled` to false for the plain health check probe.

**Tuning.** When the gateway keeps getting stuck while upstream queues drain:

| Value | Chart | Default | Effect |
|---|---|---|---|
| `memoryLimiter.limitPercentage` | otel-gateway, otel-cluster, otel-node | 75 | The limiter's hard limit, as a percentage of the container's memory limit |
| `memoryLimiter.spikeLimitPercentage` | otel-gateway, otel-cluster, otel-node | 15 | The soft limit is this far below the hard limit. Data is refused above the soft limit |
| `memoryLimiter.checkInterval` | otel-gateway, otel-cluster, otel-node | 1s | How often the limiter checks the heap |
| `goMemLimitPercentage` | otel-gateway, otel-cluster, otel-node | 80 | `GOMEMLIMIT`, the Go GC's soft limit, as a percentage of the memory limit, 0 to not set it. Set it at or below the soft limit, `limitPercentage - spikeLimitPercentage`, for the GC to work harder before data is refused |
| `metrics.consumers`, `logs.consumers` | otel-cluster, otel-node | 8 | Requests each exporter sends to the gateway at once. Fewer limit what a replay has in flight in the gateway |
| `metrics.initialInterval`, `metrics.maxInterval`, and the same under `logs` | otel-cluster, otel-node | 5s, 30s | The exporters' retry back off. Longer gives a refusing gateway more time between retries |
| `refusalRestart.minutes`, `refusalRestart.maxRefusedPercent` | otel-gateway | 10, 50 | The liveness probe restarts the gateway when it refused more than this percentage of what it received over these minutes |
| `targets.victoriametrics.wal.enabled` | otel-gateway | true | The `prometheus_remote_write` exporter's write ahead log. Off, the exporter's queue is in memory only, so what it hasn't sent when the gateway restarts is lost. Compare the heap with it on and off, see [Profiling the gateway](#profiling-the-gateway) |

Raising the gateway's memory, `resources.limits.memory`, raises both limits.

**Manual recovery.** When `refusalRestart` is off, restart the gateway, which drains its own queues first, see `draining`:

```sh
kubectl -n otel delete pod gateway-collector-0
```

Then check that the gateway's log no longer repeats the soft limit messages, and that the upstream collectors' `otelcol_exporter_queue_size` falls.

### Profiling the gateway

To find what holds the gateway's heap, take a heap profile with the collector's [pprof extension](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/extension/pprofextension). It is off by default. Turn it on in the otel-gateway chart's values, which restarts the gateway:

```yaml
pprof:
  enabled: true
  endpoint: localhost:1777 # keep it on localhost, the profiles aren't authenticated
```

When the gateway's heap stays high again, port forward to it and take a heap profile, with Go's `pprof`. This needs `pods/portforward` in the `otel` namespace:

```sh
kubectl -n otel port-forward pod/gateway-collector-0 1777:1777 &
curl -s -o gateway-heap.pb.gz http://localhost:1777/debug/pprof/heap
go tool pprof -top -inuse_space gateway-heap.pb.gz | head -30   # what holds the live heap, by function
go tool pprof -http=:8080 gateway-heap.pb.gz                    # the same in a browser, with a flame graph
kill %1
```

Take one profile while the gateway refuses data and one after a restart, when it doesn't, and compare them with `go tool pprof -top -diff_base=<after>.pb.gz <during>.pb.gz`. Functions from `prometheusremotewriteexporter` and its `wal` point at the remote write exporter's write ahead log, `exporterhelper` and `persistentqueue` at the sending queues, `memorylimiter` and the receivers at data held while it is refused. Also note `otelcol_process_runtime_heap_alloc_bytes`, `otelcol_exporter_queue_size` and `otelcol_exporter_in_flight_requests` from the gateway's metrics, on port 8888, at the same time. Turn `pprof` off again afterwards.

## Kind example

On a pc-dae-gitops Kind cluster, deploy the [victoria-metrics](../victoria-metrics/README.md), [loki](../loki/README.md) and [grafana](../grafana/README.md) charts. For the node dashboards, also deploy node-exporter, e.g. the `prometheus-node-exporter` chart, which uses host networking. Then use these values for otel-node, otel-cluster and otel-gateway:

```yaml
clusterType: k8s
clusterName: <cluster name>
targets:
  newrelic:
    enabled: false
  splunk:
    enabled: false
  victoriametrics:
    enabled: true
  loki:
    enabled: true
```

To send to New Relic as well, leave `targets.newrelic` enabled and provide the `newrelic-key` secret.

In `mode: forward`, the gateway sends Loki and VictoriaMetrics data to the forwarder over OTLP/HTTP at `<otelNamespace>-forwarder-loki.<mceDnsSuffix>` and `<otelNamespace>-forwarder-victoriametrics.<mceDnsSuffix>`. The forwarder sends it on to the Loki, VictoriaMetrics and Mimir endpoints in its own `targets`, with the same `auth` and `tls` settings as the gateway's. Set `mceDnsSuffix` in forward mode, the gateway and forwarder charts fail to render without it.

On OpenShift the forwarder's endpoints are Routes. On other clusters, e.g. EKS, they are Ingresses, `ingress.className`, `ingress.annotations`, e.g. a cert-manager issuer, and `ingress.tls`. The forwarder's own metrics go to the gateway unless `selfMetrics.toGateway` is false, for a forwarder without a gateway, then it scrapes them into its VictoriaMetrics and Mimir pipelines, labelled with `clusterName`.

## Checking changes

The New Relic and Splunk output must not change for OpenShift clusters unless intended. Before and after changing a chart, render it with `helm template` for `clusterType` `crc`, `osc` and `k8s`, with and without `hostSuffix`, and compare the output. The branch that added the targets and platforms rendered identically for `crc` and `tks` (now `osc`) with the default values.

`otelcol-contrib validate --config=<file>` checks a rendered `collector.yaml`. It needs `/var/run/secrets/kubernetes.io/serviceaccount` and, for otel-node, `/hostfs` and `/var/lib/otelcol/node-allocatable/processor-config.yaml` to exist.

## Testing

The charts were tested on a two-node Kind v0.33.0 cluster (Kubernetes v1.37.0, arm64) with collector 0.153.0, kube-state-metrics 8.6.0, prometheus-node-exporter, and the victoria-metrics, loki and grafana charts:

- **Targets only:** with the VictoriaMetrics and Loki targets only, all collectors started without errors, and every scrape job was up with a `cluster` label.
- **Logs and events:** container logs and Kubernetes events reached Loki.
- **Dashboards:** the dashboards had data; see the [grafana README](../grafana/README.md#verification).
- **New Relic output:** the gateway's New Relic pipeline output was captured with the debug file exporter, with VictoriaMetrics disabled and then enabled. The same metrics were sent. The only difference was `kube_pod_container_status_waiting_reason`, which kube-state-metrics only reports while a container is waiting, so it depends on pod state during the capture.
- **Validation:** rendered configurations pass `otelcol-contrib validate` for `crc`, `tks` and `k8s`, with the default targets and with all four targets enabled, and for a range of other target, debug and `mode: forward` combinations.
- **Node names:** after the change to node name plus `hostSuffix` only, rendered otel-gateway configurations for `crc`, `osc` and `k8s`, with and without `hostSuffix` and with all four targets, pass `otelcol-contrib validate` 0.153.0. The otel-node configurations reference only defined processors, but `validate` can't complete them on macOS, because the hostmetrics `root_path` is Linux only and there is no service account token. The `osc` and `eks` output is unchanged. The earlier node name processors were run on sample metrics and logs, twice in a row, and set each name once. The suffix statements are the same as before.

- **Collector and config charts:** after splitting each chart into `collector` and `config` and adding the forwarder's Loki and VictoriaMetrics targets, rendered configurations for `crc`, `osc`, `k8s` and `eks`, with the default targets, with all four targets and, for the gateway, `mode: forward`, pass `otelcol-contrib validate` 0.153.0, the otel-node and host configurations in the Linux `otel/opentelemetry-collector-contrib` image. So do the forwarder configurations with the default and all targets, and the host configurations in each `mode`. The host configuration in `mode: forward` is unchanged.

Not tested: OpenShift clusters (crc, osc), EKS, `mode: forward` with the VictoriaMetrics or Loki targets on a cluster, VictoriaMetrics and Loki on another cluster, and the OpenShift node-exporter and CoreDNS scrapes. On `osc`, the gateway's `NO_PROXY` must include the VictoriaMetrics and Loki services when they're on the same cluster. When they're on another cluster, the proxy must allow access to their endpoints.
