> **Confidentiality:** Internal
> **Document Status:** Draft v0.1
> **Review Status:** Unreviewed AI output

# Tempo

The `tempo` Helm chart deploys Grafana Tempo, a traces store. The otel gateway sends it the traces applications send to the gateway, and Grafana queries it. It runs Tempo as a single binary with its blocks on a persistent volume, sized for a Kind cluster.

The chart wraps the upstream [tempo](https://github.com/grafana-community/helm-charts/tree/main/charts/tempo) chart 3.2.2 (Tempo 3.1.2), configured under the `tempo:` key in `values.yaml`.

## How traces flow

```text
application ── OTLP ──▶ gateway-collector.otel.svc:4317 (gRPC) / :4318 (HTTP)
                          │  k8sattributes, resource/cluster, batch/traces
                          ├─ traces/tempo ────▶ tempo.tempo.svc:4318 ──▶ Grafana, Tempo data source
                          └─ traces/newrelic ─▶ New Relic's OTLP endpoint (optional, sampled)
```

The collectors don't create traces, applications do. Instrument an application with an OpenTelemetry SDK or agent, e.g. the [OpenTelemetry Java agent](https://opentelemetry.io/docs/zero-code/java/agent/), and point it at the gateway:

```yaml
env:
  - name: OTEL_EXPORTER_OTLP_ENDPOINT
    value: http://gateway-collector.otel.svc:4318
  - name: OTEL_EXPORTER_OTLP_PROTOCOL
    value: http/protobuf
  - name: OTEL_SERVICE_NAME
    value: voters-api
```

The gateway adds the pod's Kubernetes attributes, from the connection's IP address, and `k8s.cluster.name`. Grafana uses them to go from a span to its pod's logs in Loki. See [Traces](../otel/README.md#traces) for the gateway's settings.

## Enabling tracing

1. Deploy this chart in the `tempo` namespace. The defaults suit a Kind cluster.
2. In otel-gateway, set `targets.tempo.enabled: true`. To send the traces to New Relic too, set `targets.newrelic.traces.enabled: true`.
3. In the grafana chart, set `datasources.tempo.enabled: true`.
4. Point the applications at the gateway, see above.

## Resources

| Setting | Default | Maps to |
| --- | --- | --- |
| `resources` | requests `50m` CPU and `256Mi`, limit `1Gi` | `tempo.tempo.resources` |
| `goMemLimitPercentage` | `85`, GOMEMLIMIT `870MiB` | `tempo.tempo.extraEnv` |
| `retention.period` | `72h` | `tempo.tempo.retention` |
| `storage.size`, `storage.storageClass` | `10Gi`, the default class | `tempo.persistence` |
| `metricsGenerator.enabled` | `false` | `tempo.tempo.metricsGenerator` and `tempo.tempo.overrides` |

At a Kind cluster's span rate, a few spans a second, Tempo uses about 100 to 300 MiB. It holds recent traces in memory before writing blocks, so raise the memory limit with the span rate. If a value is also set at the upstream path under `tempo:`, the upstream value wins.

## Service map

With `metricsGenerator.enabled: true`, Tempo works out the service graph and span rate, error and duration metrics from the spans. It writes them to `metricsGenerator.remoteWriteUrl`, which defaults to VictoriaMetrics' `http://vmsingle-vm.victoria-metrics.svc:8428/api/v1/write`. For the mimir chart's Mimir, e.g. on a Kind cluster without VictoriaMetrics, set it to `http://mimir-gateway.mimir.svc/api/v1/push`. Grafana's Tempo data source then shows the service map from the grafana chart's default data source, or `datasources.tempo.serviceMapDatasource`. This is off by default, because it uses more memory and adds series to VictoriaMetrics.

## Chart dependencies

The chart doesn't list the upstream chart as a dependency. Its `templates/release.yaml` renders a Flux HelmRepository and HelmRelease called `<release>-upstream`, with the values under `tempo:` and the corporate environment settings, see [obs-lib](../lib/obs-lib/README.md). Installing the chart therefore needs Flux.

The chart depends on the `obs-lib` library chart. `charts/` and `Chart.lock` are excluded by `.gitignore`. To render the chart locally, run `helm dependency build tempo/tempo` first.

## Corporate environments and OpenShift

Set `global.corp.mirrorRegistry` and `global.corp.imagePullSecretName` to use a mirror registry and an image pull secret, see [obs-lib](../lib/obs-lib/README.md). Tempo doesn't connect outside the cluster, so it doesn't need the proxy or additional root CAs. On OpenShift, `clusterType` `crc` or `osc`, the upstream chart's fixed user and group are removed, so the restricted-v2 SCC assigns them.

## Testing

`bin/ci-tempo.sh`, which CI runs when the chart changes, does the following:

- renders the chart and checks the local settings are mapped onto the upstream values
- renders the upstream chart with the HelmRelease's values and runs kubeconform on the result
- runs Tempo, downloaded from its release, with the rendered config, with the metrics generator off and on
- pushes a trace with OTLP/HTTP, as the gateway does, and reads it back by its trace ID, as Grafana does

## Known limitations

- Tempo runs as one replica with local storage, which suits Kind. For EKS or OpenShift at scale, use the upstream tempo-distributed chart with object storage. This chart doesn't do that yet.
- The gateway's traces sending queues are in memory, so spans still queued when the gateway restarts are lost.
- The chart hasn't been deployed to a cluster yet. CI runs Tempo with the rendered config, but not in Kubernetes.

## AI Generation Disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Drafted |
| AI Model | Claude Opus 5.5 (`claude-opus-5-5`) |
| AI Platform | Claude Code, in the repository's Claude agent GitHub Actions workflow |
| Human Accountable | Paul Carlton, the issue's author, to confirm on review |
| Date of Generation | 27 December 2026 |
| Document Status | Draft v0.1 |
| Review Status | Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | The observability platform's maintainers, internal only |
| Personal Data | No |
| Known Limitations | See [Known limitations](#known-limitations). Not yet deployed to a cluster; checked by CI with Tempo run locally from the rendered config. |

## Input Document Register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | pc-dae/observability issue #57, I want to deploy tempo for tracing | Conversation | Paul Carlton | 27 December 2026 | Internal | The requirements |
| IDR-002 | `mimir/mimir` and `loki/loki` charts, and `bin/ci-mimir.sh` | Source code | pc-dae/observability | 27 December 2026 | Internal | The pattern this chart and its CI follow |
| IDR-003 | grafana-community/helm-charts `tempo` chart 3.2.2 | Source code | Grafana community, https://github.com/grafana-community/helm-charts/tree/main/charts/tempo | 27 December 2026 | Public | The upstream chart's values, templates and Tempo config |
| IDR-004 | Grafana Tempo 3.1.2 release | Software | Grafana Labs, https://github.com/grafana/tempo/releases/tag/v3.1.2 | 27 December 2026 | Public | The Tempo run by CI, and its configuration defaults |
| IDR-005 | Kind cluster `k8s-paul-carlton-pauls-macbook-air` node resources | Cluster state | `kubectl describe node`, `kubectl top` | 27 December 2026 | Internal | The resource sizing |
| IDR-006 | OpenTelemetry and Grafana documentation | AI Training Data / General Knowledge | Claude Opus 5.5 | 27 December 2026 | Public | OTLP, the Tempo data source and the OpenTelemetry SDK settings |
