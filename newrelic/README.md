> **Classification:** Internal
> **Document Status:** Draft v0.3
> **Review Status:** Unreviewed AI output

# New Relic agents

The New Relic dashboards and alert conditions, and the alerts' notifications to GitHub, are Terraform, see [terraform](terraform/README.md).

Two charts deploy New Relic's own Kubernetes collectors, so their data can be compared with the data sent by the otel collectors in this repository:

| Chart | Wraps | Upstream settings key |
| --- | --- | --- |
| `nr-agent` | [nri-bundle](https://github.com/newrelic/helm-charts/tree/master/charts/nri-bundle) 8.0.30, the New Relic Kubernetes agent | `nri-bundle:` |
| `nr-otel` | [nr-k8s-otel-collector](https://github.com/newrelic/helm-charts/tree/master/charts/nr-k8s-otel-collector) 0.14.3, New Relic's Kubernetes OpenTelemetry collectors | `nr-k8s-otel-collector:` |

Both send to the same New Relic account as the otel gateway: they read the license key from the `licenseKey` key of the `newrelic-key` secret in their namespace. To tell their data apart from the otel collectors', set `hostSuffix` for the otel charts, and use the cluster name without the suffix for these charts; see [Node names](../otel/README.md#node-names).

## nr-agent

### What nr-agent deploys

| Component | Enabled | Purpose |
| --- | --- | --- |
| `newrelic-infrastructure` | Yes | Node, pod and container metrics, kube-state-metrics and the control plane |
| `nri-kube-events` | Yes | Kubernetes events |
| `newrelic-logging` | Yes | Containers' logs, sent by Fluent Bit, filtered to keep them small, see [Logs](#logs) |
| `kube-state-metrics` | OpenShift only | On Kind, the agent discovers the kube-state-metrics in `kube-system`, which the otel collectors also use |
| Control plane scraping | No | The API server, scheduler, controller manager and etcd metrics, see [Sending less data](#sending-less-data) |
| `nri-prometheus` | Yes, not on OpenShift | Scrapes only Flux's and External Secrets' status metrics, `gotk_resource_info` and `externalsecrets_resource_info`, from the kube-state-metrics in `kube-system`, for the New Relic `FluxReconciliationFailure`, `FluxReconciliationStuck` and `ExternalSecretNotReady` conditions, see [Flux and External Secrets](terraform/README.md#flux-and-external-secrets) |
| Metadata injection, Prometheus agent, metrics adapter | No | |

### nr-agent settings

Set `nri-bundle.global.cluster` to the cluster name. The agents work out the region from the license key, so an `eu01` key sends to the EU endpoints, like the otel gateway. Deploy the release in the `newrelic` namespace.

On Kind, kube-state-metrics discovery is restricted to `kube-system`, so the agent doesn't also find nr-otel's bundled one.

### Sending less data

The defaults keep the data sent to New Relic small, for a free account's monthly data limit:

| Setting | Default | Effect |
| --- | --- | --- |
| `nri-bundle.global.lowDataMode` | `true` | newrelic-logging only sends the cluster, namespace, pod and container names, the stream and the line, not the pods' labels and annotations. It would also raise the infrastructure agent's interval from 15s to 30s, but `interval` overrides that |
| `nri-bundle.newrelic-infrastructure.common.config.interval` | `40s` | How often the kubelet and kube-state-metrics are scraped. 40s is the longest New Relic supports, longer intervals break its UI. A third of the metrics of the 15s default |
| `nri-bundle.newrelic-infrastructure.controlPlane.enabled` | `false` | No API server, scheduler, controller manager and etcd metrics. Set it to `true` for New Relic's control plane pages |
| `nri-bundle.newrelic-logging.fluentBit.fluentBitMetrics` | `none` | Fluent Bit doesn't send its own metrics, the upstream default, `basic`, sends its build info |
| `logs.*` | see below | Only the applications' logs, without debug and trace lines, probes and metrics scrapes |

nri-prometheus has autodiscovery off, `config.disable_autodiscovery`, scrapes only `kube-state-metrics.kube-system.svc:8080`, `config.targets`, and drops every metric but the two status metrics, with an `except` rule. That's a few metrics a Flux object and ExternalSecret every 30 seconds. Set `nri-bundle.nri-prometheus.enabled` to `false` to stop them, which leaves those conditions without data. `values-crc.yaml` and `values-osc.yaml` turn it off, as OpenShift's kube-state-metrics doesn't export them.

Kubernetes events are still sent by `nri-kube-events`, set `nri-bundle.nri-kube-events.enabled` to `false` to stop them. The otel collectors send to the same account, set the otel charts' `targets.newrelic.enabled` to `false`, `otelNewRelic` in pc-dae-gitops, to send nothing from them; they send far more than nr-agent does.

Check what each source sends in New Relic with NRQL, e.g. `SELECT sum(GigabytesIngested) FROM NrConsumption WHERE productLine = 'DataPlatform' FACET usageMetric SINCE 1 day ago`, or Administration, Data management, Data ingestion.

### Logs

`newrelic-logging` runs Fluent Bit on each node, reading the containers' log files, `/var/log/containers/<pod>_<namespace>_<container>-<id>.log`, and sends them to the account's EU log endpoint, `log-api.eu.newrelic.com`. With the license key in a custom secret the chart can't work out the region from it, so `nri-bundle.newrelic-logging.region` is set to `EU`. Change it if your license key isn't an EU one.

The release template turns these settings into the Fluent Bit config, so New Relic only gets the logs you need:

| Setting | Default | Fluent Bit config |
| --- | --- | --- |
| `logs.namespaces` | `[]`, all | The tail input's `Path`, one `/var/log/containers/*_<namespace>_*.log` pattern each. Set e.g. `[voters]` to send only the voters app's logs |
| `logs.excludeNamespaces` | The cluster's own components, Flux, cert-manager, External Secrets, Kyverno, Reloader, Traefik, Vault, Consul, the observability stack, `otel`, `grafana`, `loki`, `mimir`, `victoria-metrics`, `newrelic`, `nr-otel`, and the runners, `arc-*`, `cd-*` and `claude-*` | The tail input's `Exclude_Path`, so their files aren't read at all |
| `logs.excludeLines` | Debug and trace level lines, `level=debug`, `"level":"debug"`, `[DEBUG]` or ` DEBUG `, in any case, and access log lines for `GET` or `HEAD` requests to `/healthz`, `/readyz`, `/livez`, `/health`, `/ready` and `/metrics` | A `grep` filter, `nr-agent-exclude-lines`, with an `Exclude log <regex>` rule each, after the Kubernetes filters. A line matching any of them is dropped |

Namespaces are matched against the file names, so `*` wildcards work. Set a list to `null` to remove its filter. Fluent Bit's other upstream settings are under `nri-bundle.newrelic-logging`, e.g. `fluentBit.config.extraFilters`. The chart's `fluentBit.config.inputs` is the upstream input, which the release template adds `Exclude_Path` to, change it there if you need to change the input.

With `global.corp`, the Fluent Bit pods get the proxy environment variables and the custom-ca mount, like nr-otel's collectors.

### nr-agent on OpenShift

`values-crc.yaml` and `values-osc.yaml` hold the OpenShift settings. Add the one for the cluster type to `values.yaml`, e.g. `helm install -f values.yaml -f values-osc.yaml`, or in a Flux HelmRelease:

```yaml
  chart:
    spec:
      chart: ./newrelic/nr-agent
      valuesFiles:
        - ./newrelic/nr-agent/values.yaml
        - ./newrelic/nr-agent/values-${clusterType}.yaml
      ignoreMissingValuesFiles: true
```

They set `global.provider` to `OPEN_SHIFT` and deploy the bundled kube-state-metrics. They also set `openshift: true`, which binds the release namespace's service accounts to the privileged SCC. The kubelet DaemonSet runs privileged as root with host networking, the other components use fixed user IDs, and nri-bundle doesn't create SCC bindings. The release template points the agent at the bundled kube-state-metrics with `staticUrl`, worked out from the upstream release name and namespace, because OpenShift monitoring's kube-state-metrics is behind kube-rbac-proxy.

The provider is set under `global`. The original Argo CD ApplicationSet set `provider` at the top level of the nri-bundle values, which the subcharts don't read.

## nr-otel

### What nr-otel deploys

A DaemonSet collector on each node, a Deployment collector for cluster metrics and events, and the bundled kube-state-metrics.

### nr-otel settings

Set `nr-k8s-otel-collector.cluster` to the cluster name:

- **Region:** `region: EU` is set because, with a custom secret, the chart can't see the license key and defaults to the US endpoint. It then uses `otlp.eu01.nr-data.net`, like the otel gateway. Change it if your license key isn't an EU one.
- **kube-state-metrics:** only the bundled kube-state-metrics is scraped, selected by `app.kubernetes.io/instance=<upstream release name>`, which the release template sets. The chart's default selector would also match the one in `kube-system` on Kind, including its telemetry port, and OpenShift monitoring's.
- **seccomp:** the pods use the `RuntimeDefault` seccomp profile, as in the original Argo CD ApplicationSet.

### nr-otel on OpenShift

`values-crc.yaml` and `values-osc.yaml` set `provider` to `OPEN_SHIFT`, which makes the chart bind its service accounts to the privileged SCC. They also run the DaemonSet collector privileged, and set `KUBE_NODE_NAME` to the host IP so the kubelet at `${KUBE_NODE_NAME}:10250` is reachable. On Kind, node names resolve in pods, so the node name is used.

The original ApplicationSet also used a chart that bound the service accounts to the privileged SCC and added a kubelet reader ClusterRole. These aren't needed, because the upstream chart now creates both.

## Upstream charts and corporate environments

Neither chart lists its upstream chart as a dependency. Each one's `templates/release.yaml` renders a Flux HelmRepository and HelmRelease for it, called `<release>-upstream`, with the values under `nri-bundle:` or `nr-k8s-otel-collector:`. Installing the charts therefore needs Flux, and the names of the resources the upstream charts create start with `<release>-upstream`. The upstream chart versions are set under `upstream`. Both depend on the `obs-lib` library chart, so run `helm dependency build` before rendering them locally.

Set `global.corp` to use a mirror registry, an image pull secret, a proxy and additional root CAs, see [obs-lib](../lib/obs-lib/README.md). nr-agent sends to New Relic through the proxy in the `proxy-config` ConfigMap's `HTTPS_PROXY`, which is read when the chart is installed. nr-otel's collectors get the proxy environment variables. pc-dae-gitops sets them from the `cluster-config` ConfigMap.

## Testing

Both charts were rendered with `helm template` for Kind and crc. nr-agent is deployed by pc-dae-gitops; nr-otel hasn't been deployed yet.

[`bin/ci-nr-agent.sh`](../bin/ci-nr-agent.sh) checks nr-agent in CI: it renders the chart, and nri-bundle with its HelmRelease's values, for Kind, crc, `logs.namespaces`, no logs filters and the corporate settings, checks the settings in [Sending less data](#sending-less-data), checks nri-prometheus scrapes only kube-state-metrics' two status metrics, validates the Fluent Bit config with `fluent-bit --dry-run`, and runs the rendered input and filter in Fluent Bit, the version the newrelic-logging image is built on, on sample container log files, checking which lines it keeps. It downloads Fluent Bit and the libraries it needs from the apt repositories, without root, as the CI runners can't use `sudo`, set `FLUENT_BIT` to use your own. Run it with `bin/ci-nr-agent.sh`.

## AI generation disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Co-authored. The Sending less data, Logs and Testing sections were drafted by AI, for [issue #29](https://github.com/pc-dae/observability/issues/29), and the nri-prometheus settings for [issue #69](https://github.com/pc-dae/observability/issues/69) |
| AI Model | Claude Opus 5.5, `claude-opus-5-5` |
| AI Platform | Claude Code, the Claude agent GitHub workflow |
| Human Accountable | Paul Carlton |
| Date of Generation | 23 December 2026, revised 30 December 2026 |
| Document Status | Draft v0.3 |
| Review Status | Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | The repository's maintainers and users, internal |
| Personal Data | No |
| Known Limitations | nri-prometheus' scrape of the Flux and External Secrets metrics was checked by rendering the chart, not on a cluster. The data reduction was checked by rendering the charts and running the Fluent Bit filters on sample logs, not by measuring New Relic's ingest on a cluster. The debug line filter can drop a line that has the word debug or trace on its own, e.g. ` debug ` in a message |

## Input document register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | Configure New Relic Agent to send Logs too and minimise data, issue #29 | Conversation | Paul Carlton | 23 December 2026 | Internal | The request |
| IDR-002 | nri-bundle 8.0.30 chart and its newrelic-logging and newrelic-infrastructure subcharts' values and templates | Helm chart | New Relic, https://helm-charts.newrelic.com | 2026 | Public | Settings for logs, low data mode, interval, control plane and region |
| IDR-003 | newrelic-fluent-bit-output v3.9.0 Dockerfile | Source code | New Relic, https://github.com/newrelic/newrelic-fluent-bit-output/blob/v3.9.0/Dockerfile | 2026 | Public | The Fluent Bit version the CI check runs |
| IDR-004 | This repository's nr-agent chart, obs-lib and README; pc-dae-gitops/mac-k8s README | Source code | pc-dae | December 2026 | Internal | Existing conventions and deployment |
| IDR-005 | New Relic alert conditions and dashboards on nr-agent's data, issue #69 | Conversation | Claude agent, for pc-dae-gitops/aws-eks-voters#405 | 30 December 2026 | Internal | The request for the Flux and External Secrets metrics |
| IDR-006 | nri-prometheus v2.21.4 source, https://github.com/newrelic/nri-prometheus | Source code | New Relic | 30 December 2026 | Public | Its static targets, autodiscovery and `except` rules |
| IDR-007 | AI Training Data / General Knowledge | AI Training Data / General Knowledge | Anthropic | June 2026 | Public | Fluent Bit config syntax, New Relic NRQL |
