> **Confidentiality:** Internal
> **Document Status:** DRAFT - REVIEWED BY AI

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
| `kube-state-metrics` | OpenShift only | On Kind, the agent discovers the kube-state-metrics in `kube-system`, which the otel collectors also use |
| Metadata injection, logging, Prometheus, metrics adapter | No | |

### nr-agent settings

Set `nri-bundle.global.cluster` to the cluster name. The agents work out the region from the license key, so an `eu01` key sends to the EU endpoints, like the otel gateway. Deploy the release in the `newrelic` namespace.

On Kind, kube-state-metrics discovery is restricted to `kube-system`, so the agent doesn't also find nr-otel's bundled one.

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
