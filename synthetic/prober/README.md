# synthetic-prober

`synthetic-prober` discovers opted-in clusters through Mimir, or another Prometheus compatible API, or New Relic, then posts OTLP metrics to each cluster's gateway route. A supervisor refreshes discovery every five minutes and runs one probe goroutine per cluster at the probe interval. Workers stop when a cluster leaves discovery and restart immediately after an unexpected error or panic. Each worker owns its previous result, so a cluster that leaves and returns starts again with a bootstrap probe.

| Environment variable | Default | Notes |
| --- | --- | --- |
| `DISCOVERY_TYPE` | `newrelic` | `prometheus` or `newrelic`, the chart's default is `prometheus`. |
| `PROMETHEUS_URL` | required for `prometheus` | Base URL of the Prometheus API, e.g. `http://mimir-gateway.mimir.svc/prometheus`, `/api/v1/query` is appended. |
| `PROMETHEUS_QUERY` | see below | PromQL instant query returning one series per opted-in cluster. |
| `PROMETHEUS_CLUSTER_LABEL` | `cluster` | The query result's label holding the cluster name. |
| `PROMETHEUS_ENDPOINT_LABEL` | `synthetic_endpoint` | The query result's label holding the URL to probe a target at. A series with an `http://` or `https://` value is discovered as that URL rather than its cluster name, so each host collector is probed, see `otel/host/README.md`. Set it empty to ignore the label. |
| `NR_API_KEY` | required for `newrelic` | New Relic User API key, sent only as the NerdGraph `API-Key` header. |
| `NR_ACCOUNT_ID` | required for `newrelic` | New Relic account ID. |
| `NR_NERDGRAPH_URL` | `https://api.newrelic.com/graphql` | NerdGraph endpoint. |
| `DISCOVERY_WINDOW` | `10 minutes ago` | NRQL `SINCE` value (inserted verbatim, must include `ago`). |
| `DISCOVERY_INTERVAL` | `5m` | Delay between discovery cycles. |
| `PROBE_INTERVAL` | `5s` | Delay between probes in each cluster worker. |
| `PROBE_TIMEOUT` | `10s` | Per-target request deadline. |
| `PROBE_URL_TEMPLATE` | `https://otel-gateway-metrics.apps.%s/v1/metrics` | Exactly one `%s`, replaced with the cluster name, the gateway's OpenShift Route. |
| `PROBE_URL_OVERRIDE_FILE` | `/etc/synthetic-prober/urls.txt` | Lines of `<cluster> <url>`, probe URLs for clusters not at the template's, e.g. the gateway Ingress on kind and EKS clusters, the chart's `worker.urlOverrides`. Read when the worker starts. |
| `EXCLUDE_FILE` | `/etc/synthetic-prober/exclude.txt` | One excluded cluster per line; an empty or missing file means no exclusions. Management and hub clusters are not listed by default because `synthetic-canary` is never true for them. |
| `LISTEN_ADDR` | `:8080` | Serves `GET /healthz`; unavailable until the first discovery completes, then reports the last discovery time and active worker count. |

Prometheus discovery uses:

```promql
group by (cluster, synthetic_endpoint) (last_over_time({__name__=~"otelcol_process_uptime.*", synthetic_canary="true"}[10m]))
```

Host collectors, whose `cluster` label is their host group and is shared by every host in it, also label the metric `synthetic_endpoint` with the URL to probe them at, `http://<host's address>:4330/v1/metrics`, and the metric and the probes `synthetic_target` with the host's name. The prober discovers each host as its URL and posts the probes there, and the Synthetic Probes dashboard shows one indicator per cluster and host.

The gateway, when its `canary` value is true, labels its `otelcol_process_uptime` self-metric `synthetic_canary="true"` in its VictoriaMetrics and Mimir pipelines, and labels every metric it writes there with its `cluster` name. The name is matched as a prefix as Mimir may add a unit or `_total` suffix.

New Relic discovery uses:

```sql
SELECT uniques(k8s.cluster.name, 1000) FROM Metric WHERE synthetic.canary = 'true' SINCE 10 minutes ago
```

The gateway stamps `synthetic.canary = 'true'` on its `otelcol_process_uptime` metric when its canary value is enabled. Discovery reads that attribute to identify opted-in clusters.

The OTLP/HTTP JSON payload is an `ExportMetricsServiceRequest` containing a gauge named `synthetic.cluster.probe.duration`, in `ms`, with a `synthetic.probe.outcome` data-point attribute and no resource attributes. The metric carries the previous result owned by that cluster's worker; a first request reports `bootstrap` with duration `0`.

In Mimir the gauge is `synthetic_cluster_probe_duration_milliseconds`, with `cluster` and `synthetic_probe_outcome` labels, shown by the Grafana chart's Synthetic Probes dashboard. A cluster is green there when its probes succeeded throughout the status window, and amber when one failed or none arrived.

With New Relic, create an NRQL alert condition for `synthetic.cluster.probe.duration` faceted by `k8s.cluster.name` with loss of signal enabled. This is required because an unreachable cluster cannot report its own failure.

## Building

The image is multi-platform, for kind clusters on Apple silicon Macs and EKS nodes:

```bash
docker buildx build --platform linux/amd64,linux/arm64 --push \
  -t docker.io/paulcarltondae/synthetic-prober:<version> synthetic/prober
```

Set the chart's `image.tag` to the version.
