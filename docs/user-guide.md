# User Guide

## Table of Contents

- [MacBook Setup](#macbook-setup)
- [Development Environment](#development-environment)
- [Release Helm Charts](#release-helm-charts)
- [Testing a Pull Request](#testing-a-pull-request)
- [OTEL Debugging](#otel-debugging)
  - [OTEL Metrics Utility](#otel-metrics-utility)
- [Test VM](#test-vms)
  - [Create a Test VM](#create-a-test-vm)
  - [Connect to the Test VM](#connect-to-the-test-vm)
- [Splunk Log Queries](#splunk-log-queries)
- [Add New Relic Dashboard and Alert](#add-new-relic-dashboard-and-alert)

## MacBook Setup

- [Kubectl](https://kubernetes.io/docs/tasks/tools/install-kubectl/) (required for running a VM on MacBook)
- [jq](https://stedolan.github.io/jq/download/) (required for running a VM on MacBook)
- [direnv](https://direnv.net/docs/installation.html) (required for running a VM on MacBook)
- qmeu - brew install qemu (required for running a VM on MacBook)
- envsubst-a8m - See below (required for running a VM on MacBook)

```bash
curl -L https://github.com/a8m/envsubst/releases/download/v1.4.3/envsubst-`uname -s`-`uname -m` -o envsubst
chmod +x envsubst
sudo mv envsubst /usr/local/bin
```

## Development Environment

This repository contains scripts and configuration files to support a number of different development environments.

We support the deployment of the OTEL Collectors, Splunk, Grafana, Loki and Victoria Metrics on Local Docker, Kind or OpenShift CRC Cluster running on your MacBook as well as hosted OpenShift Clusters.

Recommended deployment mechanism is to use [GitOps tooling](https://github.com/pc-dae-gitops/mac-k8s-template)

The OTEL collectors on Kubernetes and VMs send logs to Splunk and Metrics to New Relic by default. You can enable Victoria Metrics and Loki output instead or as well.

## Release Helm Charts

To create a new version of the OTEL helm charts edit the source under otel folder then commit to a pull request branch. The workflow can be run manually but if you want it to be run on commit to PR branch label to PR with `helm-push`.

You will need to edit the `Chart.yaml` file to increment the version otherwise the workflow will detect that the chart version is already present and skip the push.

> Note: GitHub workflow not yet implemented due to no support for actions in personal organisations, will be implemented when we move this to a shared organisation.

There is a bash script to push new chart versions, see script help message for details

```bash
push-chart.sh --help
```

## OTEL Debugging

The collector daemonset and gateway stateful can be configured in debug mode. Each cluster has a `gateway.yaml` and `collector.yaml` file in their `config` folder. This file allows any helm values to be set to different values for that cluster. The default file generated on cluster creation sets the debugging to off but this file can be edited to turn on debugging for specific pipelines.

The example `gateway.yaml` file shown below turns on debugging for the `openshift_metrics` pipeline. If you want debug on for any pipeline you need to set the `debug.enabled` setting to `true` too.

```yaml
pipelines:
  collectors:
    debug: false
  self:
    debug: false
  otlp:
    debug: false
  kubernetes_controllers:
    debug: false
  ksm:
    debug: false
  prometheus_kubernetes:
    debug: false
  openshift_metrics:
    debug: true
  k8s_cluster:
    debug: false
  nr_all:
    debug: false
  nr:
    debug: false
  logs:
    debug: false
  k8s_events_newrelic:
    debug: false

debug:
  enabled: true
  storage:
    size: 5Gi
  fileExporter:
    path: /var/lib/otelcol/debug
    rotation:
      maxMegabytes: 100
      maxDays: 1
      maxBackups: 2
```

Setting `debug.enabled` to `true` also creates a debug container in the pod. This container is called `debug-pod`, you can use kubectl exec to access this and use it to verify connectivity using curl and other debugging activities.

### OTEL Metrics Utility

There is a utility called `otel-metrics.sh` the can be used to extract metrics from the files that the debug exporters write to, use the `--help` option for usage details.

## Test VM

### Create a Test VM

Create a folder in the `config` folder whose name ends with a digit (e.g. `vm1`), `cd` into it, then:

```bash
source ../../bin/add-path.sh
vm-setup.sh
```

This starts a local QEMU VM (`bin/local-vm.sh`, `bin/vm-setup.sh`) and deploys the OTEL collector config to it (`setup_vm_otel` in `bin/lib.sh`).

To stop the VM, or stop it and delete its overlay disk:

```bash
vm-setup.sh --stop
vm-setup.sh --delete
```

### Connect to the Test VM

```bash
local-vm.sh
```

You can look at the collector logs using:

```bash
sudo journalctl -u otelcol-contrib --no-pager -l -f
```

## Splunk Log Queries

To query Splunk logs for a cluster, host, namespace, pod or container use...

```text
k8s.cluster.name::<regex>
k8s.namespace.name::<regex>
k8s.pod.name::<regex>
k8s.container.name::<regex>
```

## Add New Relic Dashboard and Alert

> ToDo: Not yet implemented

Dashboards and  Alerts can be deployed using a workflow. To add a new dashboard, place the dashboard json in `resources/dashboards` and `resources/alerts`. Then commit to a pull request branch. The workflow can be run manually but if you want it to be run on commit to PR branch label to PR with `dashboard-apply` and/or `alert-apply`.

## Application Deployment

Apps are described in `local-cluster/apps/inputs/apps.yaml` in the cluster configuration repository, the ResourceSet in `local-cluster/resourcesets/apps.yaml` deploys them, see the comments in both. An app's `releases` deploy charts from its `source` repository, a `sourcePath` deploys manifests. `mac-k8s-template/local-cluster/apps/inputs/apps.yaml` has examples for the charts in this repository:

| App | Namespace | Chart |
| --- | --- | --- |
| `otel` | `otel` | `otel/node/collector`, `otel/cluster/collector` and `otel/gateway/collector` |
| `victoria-metrics` | `victoria-metrics` | `victoria-metrics/victoria-metrics`, with an ingress at `victoria-metrics.<dnsSuffix>` |
| `loki` | `loki` | `loki/loki`, with an ingress at `loki.<dnsSuffix>`, Loki has no UI so `/` redirects to `/services` |
| `mimir` | `mimir` | `mimir/mimir`, OpenShift and EKS only, with an ingress or route at `mimir.<dnsSuffix>` |
| `tempo` | `tempo` | `tempo/tempo`, Tempo for traces, no ingress, Grafana queries it in the cluster |
| `grafana` | `grafana` | `grafana/grafana`, with an ingress at `grafana.<dnsSuffix>` |
| `splunk` | `splunk` | `splunk/splunk-enterprise`, with ingresses at `splunk.<dnsSuffix>` and `splunk-hec.<dnsSuffix>` |
| `nr-agent` | `newrelic` | `newrelic/nr-agent`, the New Relic Kubernetes agent |
| `nr-otel` | `nr-otel` | `newrelic/nr-otel`, New Relic's Kubernetes OpenTelemetry collectors |

Add them to `local-cluster/apps/inputs/apps.yaml` in the cluster configuration repository, then run `deploy-apps.sh`, which writes each app's `secrets` to Vault. The examples' `sourceSecret` is `observability-git-token`, so each app needs its own copy of the observability repository token template at `resources/secrets/apps/<app>/observability-git-token.json`; `secrets.sh` loads it into Vault.

### corp environment

The app releases get the same corp environment settings as the core addons, see `local-cluster/core/charts/lib/addon-lib`. The `local-cluster/templates/helm-release` HelmRelease passes `cluster-config`'s `mirrorRegistry`, `imagePullSecretName`, `proxy` and `certs` to every release as `global.corp` values. `deploy-apps.sh` creates the image pull secret and the `proxy-config` and `custom-ca` ConfigMaps in each app namespace, as `setup.sh` does for the core addons namespaces. The observability charts use the settings as described in the [obs-lib](../lib/obs-lib/README.md).

Release values can use the cluster-config settings, e.g. `${dnsSuffix}`, `${clusterName}`, `${clusterType}` and `${ingressClassName}`, `nginx`, or `openshift-default` on OpenShift hosted or crc clusters, and the app's `config` settings. The otel app's `config` takes:

| Setting | Default | Purpose |
| --- | --- | --- |
| `otelNewRelic` | `"true"` | Send metrics and Kubernetes events to New Relic |
| `otelSplunk` | `"true"` | Configure the Splunk exporter; logs are only sent when the gateway's `logging.enabled` is true |
| `otelVictoriaMetrics` | `"false"` | Send Prometheus format metrics to the victoria-metrics app |
| `otelLoki` | `"false"` | Send container logs and Kubernetes events to the loki app |
| `otelControlPlaneComponents` | `"false"` | Scrape kube-controller-manager and kube-scheduler. Needs a Kind cluster created with the `metrics` extra, which `kind-cluster.sh` includes by default |

The otel app's ExternalSecrets still reads the New Relic and Splunk secrets from Vault deployed on the target cluster when those targets are disabled, so keep them in `apps.yaml`; any value will do.

Grafana's admin user and password are read from Vault at `apps/grafana/grafana-admin` by the `grafana-admin` ExternalSecret. Add them to the grafana app in `apps.yaml` and set `GRAFANA_ADMIN_PASSWORD` in your bash profile, then run `deploy-apps.sh`:

```yaml
    secrets:
      grafana-admin:
        admin-user: admin
        admin-password: ${GRAFANA_ADMIN_PASSWORD}
```

Grafana doesn't keep its database, so it picks up a changed password when it restarts, e.g. `kubectl -n grafana rollout restart deployment grafana`. To see the current password:

```bash
kubectl -n grafana get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

Grafana has VictoriaMetrics and Loki datasources. The otel app's otel-cluster collector scrapes the VictoriaMetrics and Loki metrics when `otelVictoriaMetrics` is `"true"`, for the dashboards in Grafana's VictoriaMetrics and Loki folders.

The victoria-metrics, loki and grafana apps haven't been tested on crc, and may need SCC changes for their fixed user IDs.

The splunk app needs `SPLUNK_ADMIN_PASSWORD` (8 characters or more) and `SPLUNK_HEC_TOKEN` (a GUID, e.g. from `uuidgen`) set in your bash profile. Use the same `SPLUNK_HEC_TOKEN` for the otel app's `splunk-hec-token`, so the otel gateway can send to it. To send logs to it, set `logging.enabled: true` and `targets.splunk.endpoint: http://splunk.splunk.svc:8088` in the otel gateway's values, e.g. `local-cluster/apps/config/otel/gateway-values.yaml` in the cluster repository. The `splunk/splunk` image is amd64 only. On Apple Silicon, add `splunk` to `KIND_EXTRAS`, after `registry`, and set `splunkImageRepository: localhost:5001/splunk` in the app config. The extra relabels the image as arm64 and pushes it to the local registry, which is kept when clusters are deleted. It runs when `kind-cluster.sh` creates the cluster, and again when the cluster already exists, but only pushes the image if the registry doesn't have it. Set `KIND_SPLUNK_TAG` if you change the chart's `image.tag`.

The nr-agent and nr-otel apps send to the same New Relic account as the otel app, set their `newrelic-key` secret from the same `NEWRELIC_LICENSE_KEY`. They use the cluster name without the otel `suffix`, so their data can be compared with the otel collectors'. Deploy nr-agent in the `newrelic` namespace. On crc, their `valuesFiles` add the chart's `values-crc.yaml` with the OpenShift settings.
