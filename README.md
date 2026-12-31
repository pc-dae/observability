> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNREVIEWED

# Daemon OTEL Observability

This repository contains the configuration files for Observability Solution.

The charts support corporate environments, with a mirror registry, an image pull secret, a proxy and additional root CAs, see [obs-lib](./lib/obs-lib/README.md).


For initial setup and usage instructions see [User Guide](./docs/user-guide.md)

## CI

The [CI workflow](.github/workflows/ci.yaml) runs on pull requests and pushes. [`bin/ci-changes.sh`](bin/ci-changes.sh) works out what a change touches, and CI runs the checks for it:

| Check | Script | Runs when these change |
| --- | --- | --- |
| Renders the otel-cluster, otel-node, otel-gateway, otel-forwarder and host-config charts, validates their configs with `otelcol-contrib validate`, tests the VictoriaMetrics pipelines' label processors, runs the otel-cluster `kubernetes-pods` job's relabelling on sample annotated pods' targets, checks the otel-gateway, otel-cluster and otel-node `memoryLimiter` and `goMemLimitPercentage` values, runs the otel-gateway's refusal restart liveness probe on sample collector metrics, validates the gateway's config with its `pprof` extension on, checks otel-gateway's [New Relic low data mode](otel/README.md#new-relic-low-data-mode), running its filters on sample metrics and logs, checks the New Relic logs pipelines, sending a sample log through them to a local server, see [New Relic logs](otel/README.md#new-relic-logs), and checks the gateway's traces pipelines, sending a sample trace through them to a local server, see [Traces](otel/README.md#traces) | [`bin/ci-otel-collectors.sh`](bin/ci-otel-collectors.sh) | `otel/cluster`, `otel/node`, `otel/gateway`, `otel/forwarder`, `otel/host/config`, `lib/obs-lib` |
| Checks the dashboards' JSON, lints and renders the grafana chart, checks its `alerting.github` values, validates the GitHub App's External Secrets Operator resources with kubeconform, and renders the alert payload with Grafana's alerting library, with a static token and with the App, see [Alerts to GitHub](grafana/README.md#alerts-to-github). Checks the `alerting.rules` alert rules and that no data source has data-source-managed rules, parses their PromQL with `promtool`, expands their annotations as Grafana does, with and without values, with [grafana/rules-template-test](grafana/rules-template-test/template_test.go), and runs Grafana, VictoriaMetrics and Loki with sample series and logs to check each rule fires for what it should, see [Alert rules](grafana/README.md#alert-rules). Checks the Tempo data source, only provisioned when enabled, its service map data source, and that its span to logs query reaches the upstream chart unexpanded. Renders `serviceAccountTokens`, validates its objects with kubeconform, and runs its script against Grafana and a stub Kubernetes API, see [Service account tokens](grafana/README.md#service-account-tokens) | [`bin/ci-grafana.sh`](bin/ci-grafana.sh), [`bin/ci-grafana-alerting.sh`](bin/ci-grafana-alerting.sh), [`bin/ci-grafana-rules.sh`](bin/ci-grafana-rules.sh), [`bin/ci-grafana-tokens.sh`](bin/ci-grafana-tokens.sh) | `grafana/grafana`, `grafana/payload-test`, `grafana/rules-template-test`, `lib/obs-lib`, `loki/loki/Chart.yaml` |
| Lints and renders the mimir chart in its distributed and monolithic modes, checks the monolithic StatefulSet, Service, Ingress, Route, corporate mirror and OpenShift settings, validates them with kubeconform, and runs Mimir, from its release, with the rendered monolithic config, pushing a metric with OTLP and querying it with PromQL | [`bin/ci-mimir.sh`](bin/ci-mimir.sh) | `mimir/mimir`, `lib/obs-lib` |
| Lints and renders the tempo chart, renders the upstream tempo chart with the HelmRelease's values and validates it with kubeconform, and runs Tempo, from its release, with the rendered config, pushing a trace with OTLP and reading it back by its ID, see [tempo](tempo/README.md#testing) | [`bin/ci-tempo.sh`](bin/ci-tempo.sh) | `tempo/tempo`, `lib/obs-lib` |
| Lints and renders the victoria-metrics chart in single and cluster mode, renders the upstream victoria-metrics-k8s-stack chart with the HelmRelease's values and release name, hooks included, and checks every label value and Job name is at most 63 characters, so the operator's pre-delete cleanup hook can run and the release can be uninstalled | [`bin/ci-victoria-metrics.sh`](bin/ci-victoria-metrics.sh) | `victoria-metrics/victoria-metrics`, `lib/obs-lib` |
| `tofu fmt`, `validate` and `tofu test`, with a mocked provider, of the New Relic dashboards and alerts' Terraform, for the nr-agent and otel sources, both, APM and synthetic, renders its GitHub webhook payload as New Relic does, and validates its tofu-controller manifests with kubeconform, see [newrelic/terraform](newrelic/terraform/README.md#testing) | [`bin/ci-newrelic.sh`](bin/ci-newrelic.sh) | `newrelic/terraform`, `newrelic/flux` |
| Renders the nr-agent chart and nri-bundle with its values, checks the settings that keep the data sent to New Relic small, checks nri-prometheus scrapes only kube-state-metrics' Flux and External Secrets status metrics, validates newrelic-logging's Fluent Bit config with `fluent-bit --dry-run` and runs its logs filters on sample container logs, see [New Relic agents](newrelic/README.md#logs) | [`bin/ci-nr-agent.sh`](bin/ci-nr-agent.sh) | `newrelic/nr-agent`, `lib/obs-lib` |
| Checks a changed chart's version is raised by one patch, minor or major step, and its `file://` dependencies' versions match | [`bin/ci-chart-versions.sh`](bin/ci-chart-versions.sh) | any chart |
| `shellcheck` and `actionlint`, checks the Claude agent's merge job is off and the Claude reviewer, [claude-review.yaml](.github/workflows/claude-review.yaml), triggers on pull requests, approvals and `/claude-review` comments | | `bin/ci-*.sh`, `.github/workflows` |

Run a check locally the same way, e.g. `bin/ci-otel-collectors.sh` or `bin/ci-chart-versions.sh origin/main HEAD`. They need `helm`, `yq`, `jq` and `curl`, and Go and Python 3 for `bin/ci-grafana.sh`. `bin/ci-newrelic.sh` needs `kubectl`, Node.js and Python 3, and downloads OpenTofu and kubeconform. `bin/ci-grafana-rules.sh` downloads `promtool`, Grafana, VictoriaMetrics and Loki from their releases, `bin/ci-mimir.sh` downloads kubeconform and Mimir, and `bin/ci-tempo.sh` downloads kubeconform and Tempo.

## Comparing New Relic and VictoriaMetrics

The otel collectors send the same metrics to New Relic and VictoriaMetrics. There are three ways to compare them:

| Tool | What it does | Details |
| --- | --- | --- |
| Grafana dashboards | The New Relic Comparison folder has a dashboard for each New Relic UI page, the Kubernetes cluster explorer's cluster, pod and container pages and the infrastructure host's summary, metrics, network, processes, storage, system, Kubernetes node and root cause pages, with the same panels. Each panel's description has its NRQL, to run in New Relic for the same chart | [grafana/newrelic-comparison](grafana/newrelic-comparison/README.md) |
| `metrics-tests/run-tests.py` | Runs each New Relic page panel's NRQL and its MetricsQL for the same host, pod and container, checks each result and compares them | [metrics-tests](metrics-tests/README.md) |
| `metrics-tests/host/` | A privileged debug pod on the host measures the host, its processes, the pod and the container, to check both against | [metrics-tests/host](metrics-tests/host/README.md) |

### Set up

The tests need:

- A New Relic User API key, `NRAK-...`, read only access is enough. Put it in `data/.newrelic/credentials.json`, the newrelic CLI's credentials file, which isn't in git:

  ```json
  {"default": {"apiKey": "NRAK-...", "region": "eu", "accountID": "<account ID>"}}
  ```

  or set `NEW_RELIC_API_KEY`, `NEW_RELIC_ACCOUNT_ID` and `NEW_RELIC_REGION`, `eu` or `us`.
- VictoriaMetrics' URL and the CA of its ingress certificate, and `kubectl` pointing at the cluster the tests are about:

  ```bash
  export KUBECONFIG=~/.kube/eks-voters.yaml
  export VM_URL=https://victoria-metrics.<ingress domain>
  export VM_CA=<cluster repository>/resources/CA.cer
  ```

- Python 3, no other packages.

### Run the comparison tests

```bash
python3 metrics-tests/run-tests.py                                   # New Relic and VictoriaMetrics, comparing their values
python3 metrics-tests/run-tests.py --backend newrelic                # New Relic only
python3 metrics-tests/run-tests.py --backend victoria-metrics        # VictoriaMetrics only
python3 metrics-tests/run-tests.py --page host_system --verbose      # One page, printing every test
python3 metrics-tests/run-tests.py --test cpu_user                   # One test
```

The default entities are the voters cluster, its host `ip-10-0-5-11.eu-west-1.compute.internal`, the node-collector pod on it and its `otc-container` container. Use `--cluster`, `--host`, `--namespace`, `--pod` and `--container` for others, see [metrics-tests](metrics-tests/README.md#files) for every option. The tests use the 10 minutes ending 3 minutes ago, `--window` and `--lag`, as New Relic's newest data arrives late.

It prints the failures, the tests whose result fails its check or whose New Relic and VictoriaMetrics values differ by more than the test's tolerance, then the number that passed. Each test's `note` in `metrics-tests/victoria-metrics/<page>.json` explains any expected difference.

### Check against the host

```bash
metrics-tests/host/debug-pod.sh ip-10-0-5-11.eu-west-1.compute.internal   # Deploy the privileged debug pod on the host
python3 metrics-tests/run-tests.py --validate-host --verbose
metrics-tests/host/debug-pod.sh --delete                                  # Delete it afterwards
```

The debug pod runs as root with the host's processes, network and root filesystem, so only deploy it while testing, see [metrics-tests/host](metrics-tests/host/README.md).

### Check the dashboards

```bash
python3 grafana/newrelic-comparison/compare.py --cluster voters --host ip-10-0-5-11.eu-west-1.compute.internal \
  --vm-url $VM_URL --ca $VM_CA
```

compares the cluster overview, host summary and workloads dashboards' panels with New Relic. The page dashboards are generated from the metrics tests, so `run-tests.py` tests them. After changing `metrics-tests/victoria-metrics/*.json` or `grafana/newrelic-comparison/panels.py`, regenerate the dashboards with `python3 grafana/newrelic-comparison/build.py` and bump the grafana chart's version.

## AI assistant access (MCP)

[`.mcp.json`](./.mcp.json) gives Claude Code, and other MCP clients, access to Grafana, Loki, VictoriaMetrics and New Relic:

| Server | Gives access to | Authentication |
| --- | --- | --- |
| `grafana`, [mcp-grafana](https://github.com/grafana/mcp-grafana) | Dashboards, data sources, alerting and annotations, read and write. PromQL against the VictoriaMetrics data source and LogQL against the Loki data source, so Loki is queried through Grafana | A Grafana service account token |
| `victoriametrics`, [mcp-victoriametrics](https://github.com/VictoriaMetrics/mcp-victoriametrics) | MetricsQL queries, metric and label discovery, cardinality and query explanations, directly against vmsingle | None |
| `newrelic`, [New Relic MCP](https://docs.newrelic.com/docs/agentic-ai/mcp/setup/) | NRQL queries, entities, alerts and dashboards in New Relic's EU region | OAuth, in the browser |

### Set up

1. Install the two local servers. They need Go, and `~/go/bin` must be on your `PATH`:

   ```bash
   go install github.com/grafana/mcp-grafana/cmd/mcp-grafana@latest
   go install github.com/VictoriaMetrics/mcp-victoriametrics/cmd/mcp-victoriametrics@latest
   ```

2. Port forward to Grafana and vmsingle. The servers use `http://localhost:3000` and `http://localhost:8428` unless `GRAFANA_URL` and `VM_URL` are set, e.g. to the ingress URLs:

   ```bash
   kubectl -n grafana port-forward svc/grafana 3000:80
   kubectl -n victoria-metrics port-forward svc/vmsingle-vm 8428
   ```

3. In Grafana, create a service account with the Editor role under Administration, Users and access, Service accounts, and add a token to it. Use the Viewer role for read only access. Set the token in your bash profile, not in a file in git:

   ```bash
   export GRAFANA_SERVICE_ACCOUNT_TOKEN=glsa_...
   ```

4. Start Claude Code in this repository and approve the project's MCP servers when asked. Run `/mcp`, select `newrelic` and authenticate in the browser. New Relic's MCP server only supports OAuth for Claude Code. For a US region account, change its URL to `https://mcp.newrelic.com/mcp/`.

`/mcp` shows each server's status. A server shows as failed if its binary isn't on the `PATH` or the port forward isn't running; start it and reconnect from `/mcp`.

## Mimir, and scaling VictoriaMetrics and Loki

The otel gateway can send the Prometheus format metrics to [Mimir](./mimir/README.md) as well as VictoriaMetrics, using OTLP and a pipeline of its own, see [otel](./otel/README.md#mimir). Grafana then has a Mimir data source beside the VictoriaMetrics one, set the grafana chart's `datasources.mimir.enabled` to true.

The same dashboards work with both. Every Prometheus dashboard has a data source variable at the top, choose VictoriaMetrics or Mimir there. Mimir names the metrics and labels as the gateway's remote write exporter does for VictoriaMetrics, and the Kubernetes, OpenTelemetry, VictoriaMetrics and Loki dashboards' queries are all PromQL. The exceptions are the New Relic Comparison dashboards and `metrics-tests`, which use MetricsQL functions such as `topk_avg`, `rollup_increase` and `scrape_interval`, and ranges over expressions, which Mimir rejects, so they only work with VictoriaMetrics. Rates can differ slightly, as VictoriaMetrics' `rate` and `increase` don't extrapolate to the ends of the range as Prometheus and Mimir do.

On OpenShift and EKS clusters the backends can run scaled out:

| Chart | Setting | Deploys | In-cluster write and query URLs |
| --- | --- | --- | --- |
| [victoria-metrics](./victoria-metrics/README.md) | `mode: cluster` | VMCluster: vmstorage, vminsert and vmselect | `http://vminsert-vm.victoria-metrics.svc:8480/insert/0/prometheus/api/v1/write`, `http://vmselect-vm.victoria-metrics.svc:8481/select/0/prometheus` |
| [loki](./loki/README.md) | `mode: distributed` | Loki microservices behind the loki-gateway, with bundled MinIO | `http://loki-gateway.loki.svc/otlp`, `http://loki-gateway.loki.svc` |
| [mimir](./mimir/README.md) | `mode: distributed`, the default | Mimir microservices behind the mimir-gateway, with bundled MinIO and Kafka | `http://mimir-gateway.mimir.svc/otlp`, `http://mimir-gateway.mimir.svc/prometheus` |

Kind clusters keep the VictoriaMetrics and Loki defaults, `mode: single` and `mode: monolithic`. For Mimir on a Kind cluster set the mimir chart's `mode: monolithic`, one Mimir process with its blocks on its own volume, no MinIO or Kafka. It serves the same URLs on the same `mimir-gateway` Service, so the otel gateway's and Grafana's Mimir defaults work in both modes, see [Monolithic mode](./mimir/README.md#monolithic-mode). Switching mode doesn't move the existing data. When the mode changes, change the otel gateway's endpoints, the grafana chart's `datasources` URLs and otel-cluster's `backends`, see [otel](./otel/README.md#victoriametrics-and-loki-metrics). The bundled MinIO and Kafka are single pods, the charts' READMEs describe using S3 instead.

## Tracing with Tempo

Applications send OTLP traces to the otel gateway, which sends them to [Tempo](./tempo/README.md) and, optionally, to New Relic, see [Traces](./otel/README.md#traces). Grafana's Tempo data source queries Tempo, and links each span to its pod's logs in Loki. To turn it on, deploy the tempo chart, set otel-gateway's `targets.tempo.enabled` and the grafana chart's `datasources.tempo.enabled`.

## Querying VictoriaMetrics, the NRQL equivalent

The otel collectors send the same metrics to New Relic and, when `targets.victoriametrics` is enabled, to VictoriaMetrics. New Relic is queried with NRQL; VictoriaMetrics is queried with [MetricsQL](https://docs.victoriametrics.com/victoriametrics/metricsql/), a superset of Prometheus' PromQL. This section shows how to run MetricsQL queries and how to translate NRQL into MetricsQL.

The [New Relic comparison dashboards](./grafana/newrelic-comparison/README.md) in Grafana have the NRQL and the MetricsQL of every panel side by side, so they're a good set of worked examples.

### Where to run queries

| Tool | How to open it | Use it for |
| --- | --- | --- |
| Grafana Explore | `https://grafana.<ingress domain>/explore`, select the VictoriaMetrics data source, then Code | The equivalent of New Relic's query builder: autocomplete for metric and label names, charts and tables. Add the query to a dashboard from there |
| vmui | `https://victoria-metrics.<ingress domain>/vmui` | VictoriaMetrics' own query UI. Its Explore Prometheus metrics, Cardinality explorer and Query analyzer tabs help find metrics and expensive series |
| HTTP API | `curl https://victoria-metrics.<ingress domain>/api/v1/query --data-urlencode 'query=...'` | Scripts, e.g. `grafana/newrelic-comparison/compare.py` |

The ingress uses the cluster's local CA, so add `--cacert <cluster repository>/resources/CA.cer` to `curl`. Without an ingress, port forward to vmsingle with `kubectl -n victoria-metrics port-forward svc/vmsingle-vm 8428` and use `http://localhost:8428`.

The HTTP API has two query endpoints:

```bash
vm=https://victoria-metrics.<ingress domain>
ca=<cluster repository>/resources/CA.cer

# One value per series at a time, the default time is now. Like an NRQL query without TIMESERIES
curl -s --cacert $ca $vm/api/v1/query --data-urlencode 'query=avg(avg_over_time(node_cpu_usage_percentage{cluster="voters"}[30m])) * 100' | jq .

# A series of values between start and end, one every step. Like an NRQL query with TIMESERIES 1 minute
curl -s --cacert $ca $vm/api/v1/query_range --data-urlencode 'query=avg(avg_over_time(node_cpu_usage_percentage{cluster="voters"}[1m])) * 100' \
  --data-urlencode "start=$(date -v-1H +%s)" --data-urlencode "end=$(date +%s)" --data-urlencode 'step=1m' | jq .
```

`date -v-1H` is the macOS form, use `date -d '1 hour ago' +%s` on Linux.

### Finding metrics and attributes

| NRQL | VictoriaMetrics |
| --- | --- |
| `SELECT uniques(metricName) FROM Metric WHERE k8s.cluster.name = 'voters'` | `curl -s --cacert $ca $vm/api/v1/label/__name__/values --data-urlencode 'match[]={cluster="voters"}' \| jq -r '.data[]'`, or type the start of a name in Grafana Explore |
| `SELECT keyset() FROM Metric WHERE metricName = 'k8s.pod.cpu.usage'` | `curl -s --cacert $ca $vm/api/v1/labels --data-urlencode 'match[]=k8s_pod_cpu_usage' \| jq -r '.data[]'` |
| `SELECT uniques(k8s.namespace.name) FROM Metric WHERE metricName = 'k8s.pod.cpu.usage'` | `curl -s --cacert $ca $vm/api/v1/label/k8s_namespace_name/values --data-urlencode 'match[]=k8s_pod_cpu_usage' \| jq -r '.data[]'`, or `label_values(k8s_pod_cpu_usage, k8s_namespace_name)` in a Grafana variable |
| The raw datapoints, `SELECT * FROM Metric WHERE metricName = 'k8s.pod.cpu.usage' LIMIT 10` | `curl -s --cacert $ca $vm/api/v1/export --data-urlencode 'match[]=k8s_pod_cpu_usage{k8s_pod_name="<pod>"}'`, every sample with its timestamp |

These look at the last day by default, add `start` and `end`, Unix times, to change it.

### Metric and attribute names

The collectors send OpenTelemetry metrics, and VictoriaMetrics stores them with Prometheus names. New Relic keeps the OpenTelemetry names:

| Rule | New Relic | VictoriaMetrics |
| --- | --- | --- |
| Dots become underscores | `k8s.pod.cpu.usage` | `k8s_pod_cpu_usage` |
| The unit is added to the name | `k8s.pod.memory.working_set`, unit `By` | `k8s_pod_memory_working_set_bytes` |
| Ratios, unit `1`, get `_ratio` | `system.cpu.utilization` | `system_cpu_utilization_ratio` |
| Counters get `_total` | `system.network.io` | `system_network_io_bytes_total` |
| Attributes become labels, dots become underscores | `k8s.namespace.name`, `host.name` | `k8s_namespace_name`; a node's hostmetrics have `k8s_node_name` rather than `host_name` |
| The cluster | `k8s.cluster.name` | `cluster`, set by the gateway from `clusterName`, every series has it |
| Prometheus metrics, e.g. kube-state-metrics and node-exporter | `kube_pod_status_phase` | the same name |

Only some resource attributes become labels in VictoriaMetrics, the Kubernetes names and IDs and `k8s_node_name`, see `transform/victoriametrics_resource` in the otel-node and otel-cluster charts. New Relic keeps them all, e.g. `container.image.name`.

### Translating NRQL to MetricsQL

NRQL aggregates the datapoints in a time window. In MetricsQL, a `<function>_over_time(metric[window])` aggregates each series' datapoints in the window, then an aggregation such as `avg`, `sum` or `count`, with `by (labels)`, combines the series. The window is the query's time range for a single value, `$__range` in a Grafana stat or table panel, or the step for a chart, `$__interval` in a Grafana time series panel.

| NRQL | MetricsQL | Notes |
| --- | --- | --- |
| `FROM Metric WHERE metricName = 'k8s.pod.cpu.usage'` | `k8s_pod_cpu_usage` | |
| `WHERE k8s.namespace.name = 'otel'` | `{k8s_namespace_name="otel"}` | |
| `WHERE k8s.namespace.name != 'otel'` | `{k8s_namespace_name!="otel"}` | |
| `WHERE k8s.namespace.name IN ('otel', 'loki')` | `{k8s_namespace_name=~"otel\|loki"}` | `=~` and `!~` are regular expressions matching the whole value |
| `WHERE k8s.pod.name LIKE 'gateway%'` | `{k8s_pod_name=~"gateway.*"}` | |
| `WHERE k8s.deployment.name IS NULL` | `{k8s_deployment_name=""}` | |
| `WHERE k8s.pod.phase = 2`, a condition on the value | `k8s_pod_phase == 2` | Comparisons filter series, add `bool` to return 0 or 1 instead |
| `SELECT average(x)` | `avg(avg_over_time(x[w]))` | The average of each series' average, the same as NRQL's when the series have the same number of datapoints |
| `SELECT max(x)`, `min(x)` | `max(max_over_time(x[w]))`, `min(min_over_time(x[w]))` | |
| `SELECT latest(x)` | `last_over_time(x[w])` | |
| `SELECT sum(x)` of a gauge | `sum(sum_over_time(x[w]))` | NRQL sums every datapoint. Usually what's wanted is the total of the series' values, `sum(avg_over_time(x[w]))`, which is NRQL's `average(x) * uniqueCount(<series attribute>)` |
| `SELECT count(x)` | `sum(count_over_time(x[w]))` | The number of datapoints |
| `SELECT rate(sum(x), 1 second)` of a counter | `sum(rate(x[w]))` | Per second. `increase(x[w])` is the total increase, NRQL's `sum(x)` of a counter |
| `SELECT uniqueCount(k8s.pod.name)` | `count(count by (k8s_pod_name) (last_over_time(x[w])))` | |
| `SELECT uniqueCount(a, b)` | `count(count by (a, b) (last_over_time(x[w])))` | |
| `SELECT percentile(x, 95)` of a gauge | `quantile_over_time(0.95, x[w])` | Per series, use `quantile(0.95, ...)` across series |
| `SELECT percentile(duration, 95)` of a histogram | `histogram_quantile(0.95, sum by (le) (rate(x_bucket[w])))` | |
| `FACET k8s.namespace.name` | `avg by (k8s_namespace_name) (...)` | Use the same aggregation as the SELECT |
| `FACET ... LIMIT 10` | `topk_avg(10, ...)` | The 10 series with the highest average over the time range, as NRQL's LIMIT. `topk(10, ...)` picks the top 10 at each point, so a chart can show more than 10 series |
| `filter(average(x), WHERE a = 'b') AS 'B', filter(average(x), WHERE a = 'c') AS 'C'` | Two queries, `avg(avg_over_time(x{a="b"}[w]))` and `avg(avg_over_time(x{a="c"}[w]))` | One Grafana query per alias, its legend set to the alias |
| `SELECT average(x) / average(y)` | `avg(avg_over_time(x[w])) / avg(avg_over_time(y[w]))` | Series are matched by their labels; aggregate both sides by the same labels, or use `on (labels)` |
| `TIMESERIES 1 minute` | A range query with `step=1m`, or a Grafana time series panel with `$__interval` as the window | |
| `SINCE 1 hour ago UNTIL 10 minutes ago` | The query time range, the `start` and `end` of `/api/v1/query_range` or Grafana's time picker | |
| `COMPARE WITH 1 week ago` | A second query with `offset 1w`, e.g. `avg(avg_over_time(x[w] offset 1w))` | |

For example, the CPU usage of the voters cluster's nodes, the New Relic Kubernetes cluster entity's golden metric:

```
SELECT average(node.cpu.usage.percentage) * 100 FROM Metric WHERE k8s.cluster.name = 'voters' FACET k8s.node.name TIMESERIES
```

```
avg by (k8s_node_name) (avg_over_time(node_cpu_usage_percentage{cluster="voters"}[$__interval])) * 100
```

And the network traffic of a node, in bytes per second:

```
SELECT rate(sum(system.network.io), 1 second) FROM Metric WHERE host.name = 'ip-10-0-5-11.eu-west-1.compute.internal' AND device != 'lo' FACET direction TIMESERIES
```

```
sum by (direction) (rate(system_network_io_bytes_total{k8s_node_name="ip-10-0-5-11.eu-west-1.compute.internal",device!="lo"}[$__rate_interval]))
```

### Why the numbers can differ

The [New Relic comparison README](./grafana/newrelic-comparison/README.md#known-differences) lists the differences found comparing the dashboards with New Relic, in short:

- **The window's edges.** NRQL's window includes its start and excludes its end, MetricsQL's excludes its start and includes its end, so a datapoint on the edge can be in one and not the other. With a datapoint a minute, that changes a 10 minute average of a changing gauge by up to 10%.
- **Rates of counters.** New Relic converts cumulative counters to deltas and its `rate()` sums them; MetricsQL's `rate()` uses the samples either side of the window. New counters, e.g. a new pod's network interface, count from their first sample in VictoriaMetrics, but New Relic counts their increase from when they started. Rates of busy or new counters can differ by 10% or more.
- **NRQL returns 10 facets** unless the query has a `LIMIT`; MetricsQL returns every series.
- **The collectors change some metrics for New Relic,** for its infrastructure UI. otel-node sums the memory states other than used as free, drops the softirq CPU state and sends `k8s.pod.filesystem.usage` as capacity minus available, and otel-cluster only sends the `kube_node_status_condition` series with the value 1. VictoriaMetrics gets the metrics as the receivers produce them.
