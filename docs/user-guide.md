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

We support the deployment of the OTEL Collectors (and in future Grafana, Loki, Victoria Metrics) on Local Docker, Kind or OpenShift CRC Cluster running on your mac book.

Recommended deployment mechanism is to use [GitOps tooling](https://github.com/pc-dae-gitops/mac-k8s-template)

The OTEL collectors on Kubernetes and VMs send logs to Splunk and Metrics to New Relic.

> ToDo: Not yet implemented

- Splunk output is disabled by default, need to get an Splunk enterprise deployment implemented.
- The plan is to update the OTEL collectors to send logs and metrics to Loki and Victoria Metrics for used by Grafana too.
- Support for AWS EKS deployment of OTEL and other observability tools.
- A local test VM on your MacBook with OTEL collector.

## Release Helm Charts

> ToDo: Not yet implemented

To create a new version of the OTEL helm charts edit the source under openshift folder then commit to a pull request branch. The workflow can be run manually but if you want it to be run on commit to PR branch label to PR with `helm-push`.

You will need to edit the `Chart.yaml` file to increment the version otherwise the workflow will detect that the chart version is already present and skip the push.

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
