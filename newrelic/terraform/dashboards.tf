# The dashboards, in the New Relic account nr-agent, the voters apps' Java agent and the otel gateways send to:
# - Kubernetes, for the nr-agent source: the clusters' nodes, pods, containers' restarts and usage, volumes, Flux and
#   External Secrets objects that aren't Ready, and the containers' log errors, from the New Relic Kubernetes agent's
#   events, K8sNodeSample, K8sPodSample, K8sContainerSample and K8sVolumeSample, its nri-prometheus' Flux and External
#   Secrets status metrics and its logs. It replaces Grafana's Kubernetes views
# - Voters APM, for apm: the apps' throughput, error rate and response time, slowest transactions and errors, from the
#   Java agent's Transaction and TransactionError events
# - OpenTelemetry collectors, for the otel source: the collectors' own metrics, which each collector scrapes from
#   itself, prometheus/self, and sends to New Relic labelled with otelcol_component, gateway, node, cluster, forwarder
#   or vm_collector, and its k8s.pod.name: memory and CPU, the bytes, metric points and log records each exporter
#   sends a minute, its queue, and the metric points each receiver accepts and refuses. The New Relic version of
#   Grafana's OpenTelemetry Collector Health dashboard
# - Synthetic probes, for synthetic: the synthetic prober's probes of each cluster's gateway,
#   synthetic.cluster.probe.duration, and the gateways' canary metric, the New Relic version of Grafana's Synthetic
#   Probes dashboard
# Each has a variable, the clusters, or for Voters APM the apps, to show, all of them by default.
# The collectors' counters arrive as cumulative sums, which New Relic turns into deltas, so rate(sum(x), 1 minute) is
# the count a minute.
locals {
  cluster_filter = "k8s.cluster.name IN ({{cluster}})"
  nr_filter      = "clusterName IN ({{cluster}})"
  log_filter     = "cluster_name IN ({{cluster}})"
  app_filter     = "appName IN ({{app}})"

  cluster_variable = { name = "cluster", title = "Cluster" }

  all_dashboards = {
    kubernetes = {
      enabled     = contains(local.sources, "nr-agent")
      name        = "${var.name_prefix}Kubernetes"
      description = "The clusters' nodes, pods, restarts, volumes, Flux and External Secrets objects and log errors, from the New Relic Kubernetes agent"
      variable    = merge(local.cluster_variable, { query = "FROM K8sNodeSample SELECT uniques(clusterName, 1000) SINCE 1 day ago" })
      pages = [
        { name = "Overview", widgets = [
          { type = "billboard", title = "Nodes", row = 1, column = 1, width = 2, height = 3,
          query = "FROM K8sNodeSample SELECT uniqueCount(nodeName) AS 'Nodes', filter(uniqueCount(nodeName), WHERE `condition.Ready` < 1) AS 'Not ready' WHERE ${local.nr_filter} SINCE 5 minutes ago" },
          { type = "billboard", title = "Pods", row = 1, column = 3, width = 4, height = 3,
          query = "FROM K8sPodSample SELECT uniqueCount(podName) AS 'Pods', filter(uniqueCount(podName), WHERE status = 'Running') AS 'Running', filter(uniqueCount(podName), WHERE status IN ('Pending', 'Unknown', 'Failed')) AS 'Pending, Unknown or Failed' WHERE ${local.nr_filter} SINCE 5 minutes ago" },
          { type = "billboard", title = "Containers waiting", row = 1, column = 7, width = 3, height = 3,
          query = "FROM K8sContainerSample SELECT uniqueCount(podName, containerName) AS 'Waiting' WHERE status = 'Waiting' AND ${local.nr_filter} SINCE 5 minutes ago" },
          { type = "billboard", title = "Container restarts, last hour", row = 1, column = 10, width = 3, height = 3,
          query = "FROM K8sContainerSample SELECT sum(restartCountDelta) AS 'Restarts' WHERE ${local.nr_filter} SINCE 1 hour ago" },
          { type = "table", title = "Pods not running", row = 4, column = 1, width = 12, height = 3,
          query = "FROM K8sPodSample SELECT latest(status) AS 'Status', latest(createdKind) AS 'Created by kind', latest(createdBy) AS 'Created by' WHERE status NOT IN ('Running', 'Succeeded') AND ${local.nr_filter} FACET clusterName, namespaceName, podName LIMIT 100 SINCE 10 minutes ago" },
          { type = "table", title = "Containers waiting, with their reason", row = 7, column = 1, width = 12, height = 3,
          query = "FROM K8sContainerSample SELECT latest(reason) AS 'Reason', latest(restartCount) AS 'Restarts', latest(lastTerminatedExitReason) AS 'Last terminated' WHERE status = 'Waiting' AND ${local.nr_filter} FACET clusterName, namespaceName, podName, containerName LIMIT 100 SINCE 10 minutes ago" },
        ] },
        { name = "Nodes", widgets = [
          { type = "line", title = "CPU used (% of allocatable)", row = 1, column = 1, width = 6, height = 3,
          query = "FROM K8sNodeSample SELECT average(allocatableCpuCoresUtilization) AS '%' WHERE ${local.nr_filter} FACET clusterName, nodeName TIMESERIES" },
          { type = "line", title = "Memory working set (% of allocatable)", row = 1, column = 7, width = 6, height = 3,
          query = "FROM K8sNodeSample SELECT average(allocatableMemoryUtilization) AS '%' WHERE ${local.nr_filter} FACET clusterName, nodeName TIMESERIES" },
          { type = "line", title = "Root file system used (%)", row = 4, column = 1, width = 6, height = 3,
          query = "FROM K8sNodeSample SELECT average(fsCapacityUtilization) AS '%' WHERE ${local.nr_filter} FACET clusterName, nodeName TIMESERIES" },
          { type = "line", title = "Running pods", row = 4, column = 7, width = 6, height = 3,
          query = "FROM K8sNodeSample SELECT max(runningPods) AS 'Pods' WHERE ${local.nr_filter} FACET clusterName, nodeName TIMESERIES" },
          { type = "table", title = "Nodes now", row = 7, column = 1, width = 12, height = 3,
          query = "FROM K8sNodeSample SELECT latest(`condition.Ready`) AS 'Ready', latest(allocatableCpuCoresUtilization) AS 'CPU %', latest(allocatableMemoryUtilization) AS 'Memory %', latest(fsCapacityUtilization) AS 'Disk %', latest(runningPods) AS 'Pods', latest(kubeletVersion) AS 'Kubelet' WHERE ${local.nr_filter} FACET clusterName, nodeName LIMIT 100 SINCE 5 minutes ago" },
        ] },
        { name = "Pods", widgets = [
          { type = "line", title = "Pods by status", row = 1, column = 1, width = 6, height = 3,
          query = "FROM K8sPodSample SELECT uniqueCount(podName) AS 'Pods' WHERE ${local.nr_filter} FACET status TIMESERIES" },
          { type = "line", title = "Container restarts", row = 1, column = 7, width = 6, height = 3,
          query = "FROM K8sContainerSample SELECT sum(restartCountDelta) AS 'Restarts' WHERE ${local.nr_filter} FACET namespaceName, podName, containerName TIMESERIES" },
          { type = "table", title = "Containers by CPU (% of limit)", row = 4, column = 1, width = 6, height = 3,
          query = "FROM K8sContainerSample SELECT max(cpuCoresUtilization) AS 'CPU % of limit', average(cpuUsedCores) AS 'Cores' WHERE ${local.nr_filter} FACET clusterName, namespaceName, podName, containerName LIMIT 20" },
          { type = "table", title = "Containers by memory working set (% of limit)", row = 4, column = 7, width = 6, height = 3,
          query = "FROM K8sContainerSample SELECT max(memoryWorkingSetBytes) * 100 / max(memoryLimitBytes) AS 'Memory % of limit', max(memoryWorkingSetBytes) / 1048576 AS 'MiB' WHERE ${local.nr_filter} FACET clusterName, namespaceName, podName, containerName LIMIT 20" },
          { type = "table", title = "Deployments, StatefulSets and DaemonSets missing pods", row = 7, column = 1, width = 12, height = 3,
          query = "FROM K8sDeploymentSample, K8sStatefulsetSample, K8sDaemonsetSample SELECT latest(podsDesired) AS 'Desired', latest(podsReady) AS 'Ready', latest(podsMissing) AS 'Missing' WHERE podsMissing > 0 AND ${local.nr_filter} FACET clusterName, namespaceName, eventType(), deploymentName, statefulsetName, daemonsetName LIMIT 100 SINCE 10 minutes ago" },
        ] },
        { name = "Volumes", widgets = [
          { type = "table", title = "PersistentVolumeClaims' volumes now", row = 1, column = 1, width = 12, height = 3,
          query = "FROM K8sVolumeSample SELECT latest(fsUsedPercent) AS 'Used %', latest(fsUsedBytes) / 1073741824 AS 'Used GiB', latest(fsCapacityBytes) / 1073741824 AS 'Capacity GiB' WHERE persistent = 'true' AND ${local.nr_filter} FACET clusterName, namespaceName, pvcName LIMIT 100 SINCE 10 minutes ago" },
          { type = "line", title = "PersistentVolumeClaims' volumes used (%)", row = 4, column = 1, width = 12, height = 3,
          query = "FROM K8sVolumeSample SELECT max(fsUsedPercent) AS '%' WHERE persistent = 'true' AND ${local.nr_filter} FACET namespaceName, pvcName TIMESERIES" },
          { type = "table", title = "PersistentVolumes and claims not Bound", row = 7, column = 1, width = 12, height = 3,
          query = "FROM K8sPersistentVolumeSample, K8sPersistentVolumeClaimSample SELECT latest(statusPhase) AS 'Phase' WHERE statusPhase != 'Bound' AND ${local.nr_filter} FACET clusterName, eventType(), namespaceName, pvcName, volumeName LIMIT 100 SINCE 10 minutes ago" },
        ] },
        { name = "Flux and secrets", widgets = [
          { type = "table", title = "Flux objects not Ready", row = 1, column = 1, width = 12, height = 4,
          query = "FROM Metric SELECT latest(ready) AS 'Ready', latest(suspended) AS 'Suspended' WHERE metricName = 'gotk_resource_info' AND ready != 'True' AND ${local.nr_filter} FACET clusterName, customresource_kind, exported_namespace, name LIMIT 100 SINCE 5 minutes ago" },
          { type = "table", title = "ExternalSecrets and PushSecrets not Ready", row = 5, column = 1, width = 12, height = 3,
          query = "FROM Metric SELECT latest(ready) AS 'Ready', latest(reason) AS 'Reason' WHERE metricName = 'externalsecrets_resource_info' AND ready != 'True' AND ${local.nr_filter} FACET clusterName, customresource_kind, exported_namespace, name LIMIT 100 SINCE 5 minutes ago" },
          { type = "line", title = "Flux objects by Ready status", row = 8, column = 1, width = 12, height = 3,
          query = "FROM Metric SELECT uniqueCount(customresource_kind, exported_namespace, name) AS 'Objects' WHERE metricName = 'gotk_resource_info' AND ${local.nr_filter} FACET ready TIMESERIES" },
        ] },
        { name = "Logs", widgets = [
          { type = "line", title = "Error lines a minute, by namespace", row = 1, column = 1, width = 12, height = 3,
          query = "FROM Log SELECT rate(count(*), 1 minute) AS 'Lines' WHERE (lower(level) IN ('error', 'critical', 'fatal') OR ${local.log_match.errors}) AND ${local.log_filter} FACET namespace_name TIMESERIES" },
          { type = "table", title = "Containers logging errors", row = 4, column = 1, width = 12, height = 3,
          query = "FROM Log SELECT count(*) AS 'Error lines', latest(message) AS 'Last' WHERE (lower(level) IN ('error', 'critical', 'fatal') OR ${local.log_match.errors}) AND ${local.log_filter} FACET cluster_name, namespace_name, pod_name, container_name LIMIT 50" },
          { type = "line", title = "Lines a minute, by namespace", row = 7, column = 1, width = 12, height = 3,
          query = "FROM Log SELECT rate(count(*), 1 minute) AS 'Lines' WHERE ${local.log_filter} FACET namespace_name TIMESERIES" },
        ] },
      ]
    }
    voters-apm = {
      enabled     = local.apm_enabled
      name        = "${var.name_prefix}Voters APM"
      description = "The voters apps' throughput, error rate, response time, slowest transactions and errors, from the New Relic Java agent"
      variable    = { name = "app", title = "App", query = "FROM Transaction SELECT uniques(appName, 1000) WHERE appName IN (${local.apm_apps}) SINCE 1 day ago" }
      pages = [
        { name = "Apps", widgets = [
          { type = "line", title = "Throughput (transactions a minute)", row = 1, column = 1, width = 4, height = 3,
          query = "FROM Transaction SELECT rate(count(*), 1 minute) AS 'Transactions' WHERE ${local.app_filter} FACET appName, tags.namespace TIMESERIES" },
          { type = "line", title = "Error rate (%)", row = 1, column = 5, width = 4, height = 3,
          query = "FROM Transaction SELECT percentage(count(*), WHERE error IS true) AS 'Errors %' WHERE ${local.app_filter} FACET appName, tags.namespace TIMESERIES" },
          { type = "line", title = "Web response time, 95th percentile and average (s)", row = 1, column = 9, width = 4, height = 3,
          query = "FROM Transaction SELECT percentile(duration, 95) AS 'p95', average(duration) AS 'Average' WHERE transactionType = 'Web' AND ${local.app_filter} FACET appName TIMESERIES" },
          { type = "table", title = "Slowest transactions", row = 4, column = 1, width = 12, height = 3,
          query = "FROM Transaction SELECT count(*) AS 'Count', average(duration) AS 'Average (s)', percentile(duration, 95) AS 'p95 (s)', percentage(count(*), WHERE error IS true) AS 'Errors %' WHERE ${local.app_filter} FACET appName, name LIMIT 20" },
          { type = "table", title = "Errors", row = 7, column = 1, width = 12, height = 3,
          query = "FROM TransactionError SELECT count(*) AS 'Count', latest(error.message) AS 'Last message' WHERE ${local.app_filter} FACET appName, error.class, transactionName LIMIT 50" },
          { type = "line", title = "Datastore and external call time (s)", row = 10, column = 1, width = 12, height = 3,
          query = "FROM Transaction SELECT average(databaseDuration) AS 'Database', average(externalDuration) AS 'External' WHERE ${local.app_filter} FACET appName TIMESERIES" },
        ] },
      ]
    }
    otel-collectors = {
      enabled     = contains(local.sources, "otel")
      name        = "${var.name_prefix}OpenTelemetry collectors"
      description = "The otel collectors' memory and CPU, exporters' bytes, metric points and log records sent a minute and queues, and receivers' metric points"
      variable    = merge(local.cluster_variable, { query = "FROM Metric SELECT uniques(k8s.cluster.name, 1000) WHERE otelcol_component IS NOT NULL SINCE 1 day ago" })
      pages = [
        { name = "Overview", widgets = [
          { type = "billboard", title = "Collectors reporting", row = 1, column = 1, width = 3, height = 3,
          query = "FROM Metric SELECT uniqueCount(k8s.pod.name) AS 'Collectors' WHERE metricName = 'otelcol_process_uptime' AND ${local.cluster_filter} FACET otelcol_component" },
          { type = "billboard", title = "Metric points sent a minute", row = 1, column = 4, width = 3, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_exporter_sent_metric_points), 1 minute) AS 'Metric points' WHERE ${local.cluster_filter}" },
          { type = "billboard", title = "Log records sent a minute", row = 1, column = 7, width = 3, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_exporter_sent_log_records), 1 minute) AS 'Log records' WHERE ${local.cluster_filter}" },
          { type = "billboard", title = "Send failures a minute", row = 1, column = 10, width = 3, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_exporter_send_failed_metric_points), 1 minute) AS 'Metric points', rate(sum(otelcol_exporter_send_failed_log_records), 1 minute) AS 'Log records' WHERE ${local.cluster_filter}" },
          { type = "line", title = "Memory, RSS (MiB)", row = 4, column = 1, width = 6, height = 3,
          query = "FROM Metric SELECT max(otelcol_process_memory_rss) / 1048576 AS 'MiB' WHERE ${local.cluster_filter} FACET otelcol_component, k8s.pod.name TIMESERIES" },
          { type = "line", title = "CPU (cores)", row = 4, column = 7, width = 6, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_process_cpu_seconds), 1 second) AS 'Cores' WHERE ${local.cluster_filter} FACET otelcol_component, k8s.pod.name TIMESERIES" },
          { type = "line", title = "Go heap allocated (MiB)", row = 7, column = 1, width = 6, height = 3,
          query = "FROM Metric SELECT max(otelcol_process_runtime_heap_alloc_bytes) / 1048576 AS 'MiB' WHERE ${local.cluster_filter} FACET otelcol_component, k8s.pod.name TIMESERIES" },
          { type = "line", title = "Uptime (hours)", row = 7, column = 7, width = 6, height = 3,
          query = "FROM Metric SELECT max(otelcol_process_uptime) / 3600 AS 'Hours' WHERE ${local.cluster_filter} FACET otelcol_component, k8s.pod.name TIMESERIES" },
        ] },
        { name = "Exporters", widgets = [
          { type = "line", title = "Bytes enqueued a minute, by exporter", row = 1, column = 1, width = 6, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_exporter_enqueue_size_bytes), 1 minute) AS 'Bytes' WHERE ${local.cluster_filter} FACET otelcol_component, exporter TIMESERIES" },
          { type = "line", title = "Metric points sent a minute, by exporter", row = 1, column = 7, width = 6, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_exporter_sent_metric_points), 1 minute) AS 'Metric points' WHERE ${local.cluster_filter} FACET otelcol_component, exporter TIMESERIES" },
          { type = "line", title = "Log records sent a minute, by exporter", row = 4, column = 1, width = 6, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_exporter_sent_log_records), 1 minute) AS 'Log records' WHERE ${local.cluster_filter} FACET otelcol_component, exporter TIMESERIES" },
          { type = "line", title = "Send failures a minute, by exporter", row = 4, column = 7, width = 6, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_exporter_send_failed_metric_points), 1 minute) AS 'Metric points', rate(sum(otelcol_exporter_send_failed_log_records), 1 minute) AS 'Log records' WHERE ${local.cluster_filter} FACET otelcol_component, exporter TIMESERIES" },
          { type = "line", title = "Queue size, by exporter", row = 7, column = 1, width = 6, height = 3,
          query = "FROM Metric SELECT max(otelcol_exporter_queue_size) AS 'Size' WHERE ${local.cluster_filter} FACET otelcol_component, k8s.pod.name, exporter TIMESERIES" },
          { type = "line", title = "Queue used (%), by exporter", row = 7, column = 7, width = 6, height = 3,
          query = "FROM Metric SELECT max(otelcol_exporter_queue_size) * 100 / max(otelcol_exporter_queue_capacity) AS 'Used %' WHERE ${local.cluster_filter} FACET otelcol_component, k8s.pod.name, exporter TIMESERIES" },
          { type = "table", title = "Queues now", row = 10, column = 1, width = 12, height = 3,
          query = "FROM Metric SELECT latest(otelcol_exporter_queue_size) AS 'Size', latest(otelcol_exporter_queue_capacity) AS 'Capacity', latest(otel_queue_configured_mib_per_min) AS 'Configured MiB a minute' WHERE ${local.cluster_filter} FACET k8s.cluster.name, otelcol_component, k8s.pod.name, exporter LIMIT 100 SINCE 10 minutes ago" },
        ] },
        { name = "Receivers", widgets = [
          { type = "line", title = "Metric points accepted a minute, by receiver", row = 1, column = 1, width = 6, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_receiver_accepted_metric_points), 1 minute) AS 'Accepted' WHERE ${local.cluster_filter} FACET otelcol_component, receiver TIMESERIES" },
          { type = "line", title = "Metric points refused a minute, by receiver", row = 1, column = 7, width = 6, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_receiver_refused_metric_points), 1 minute) AS 'Refused' WHERE ${local.cluster_filter} FACET otelcol_component, receiver TIMESERIES" },
          { type = "line", title = "Items into processors a minute", row = 4, column = 1, width = 12, height = 3,
          query = "FROM Metric SELECT rate(sum(otelcol_processor_incoming_items), 1 minute) AS 'Items' WHERE ${local.cluster_filter} FACET otelcol_component, processor TIMESERIES" },
        ] },
      ]
    }
    synthetic-probes = {
      enabled     = var.synthetic
      name        = "${var.name_prefix}Synthetic probes"
      description = "The synthetic prober's probes of each cluster's otel gateway: outcomes, durations and failures"
      variable    = merge(local.cluster_variable, { query = "FROM Metric SELECT uniques(k8s.cluster.name, 1000) WHERE metricName = 'synthetic.cluster.probe.duration' SINCE 1 day ago" })
      pages = [
        { name = "Probes", widgets = [
          { type = "table", title = "Clusters now", row = 1, column = 1, width = 12, height = 3,
          query = "FROM Metric SELECT latest(synthetic.probe.outcome) AS 'Last outcome', latest(synthetic.cluster.probe.duration) AS 'Last duration (ms)', (aggregationendtime() - latest(timestamp)) / 1000 AS 'Seconds since the last probe' WHERE metricName = 'synthetic.cluster.probe.duration' AND ${local.cluster_filter} FACET k8s.cluster.name LIMIT 100 SINCE 30 minutes ago" },
          { type = "billboard", title = "Probes that succeeded (%)", row = 4, column = 1, width = 4, height = 3,
          query = "FROM Metric SELECT percentage(count(synthetic.cluster.probe.duration), WHERE synthetic.probe.outcome = 'ok') AS 'Succeeded' WHERE ${local.cluster_filter} FACET k8s.cluster.name" },
          { type = "line", title = "Probe duration (ms)", row = 4, column = 5, width = 8, height = 3,
          query = "FROM Metric SELECT max(synthetic.cluster.probe.duration) AS 'ms' WHERE synthetic.probe.outcome = 'ok' AND ${local.cluster_filter} FACET k8s.cluster.name TIMESERIES" },
          { type = "bar", title = "Failed probes, by outcome", row = 7, column = 1, width = 6, height = 3,
          query = "FROM Metric SELECT count(synthetic.cluster.probe.duration) AS 'Probes' WHERE synthetic.probe.outcome IN ('error', 'timeout') AND ${local.cluster_filter} FACET k8s.cluster.name, synthetic.probe.outcome" },
          { type = "line", title = "Failed probes", row = 7, column = 7, width = 6, height = 3,
          query = "FROM Metric SELECT count(synthetic.cluster.probe.duration) AS 'Probes' WHERE synthetic.probe.outcome IN ('error', 'timeout') AND ${local.cluster_filter} FACET k8s.cluster.name, synthetic.probe.outcome TIMESERIES" },
          { type = "table", title = "Canary gateways, the clusters the prober discovers", row = 10, column = 1, width = 12, height = 3,
          query = "FROM Metric SELECT latest(otelcol_process_uptime) / 3600 AS 'Gateway uptime (hours)' WHERE synthetic.canary = 'true' AND ${local.cluster_filter} FACET k8s.cluster.name, k8s.pod.name LIMIT 100 SINCE 10 minutes ago" },
        ] },
      ]
    }
  }

  dashboards = var.dashboards_enabled ? { for k, d in local.all_dashboards : k => d if d.enabled } : {}
}

resource "newrelic_one_dashboard" "this" {
  for_each = local.dashboards

  name        = each.value.name
  description = each.value.description
  permissions = "public_read_only"

  variable {
    name                 = each.value.variable.name
    title                = each.value.variable.title
    type                 = "nrql"
    replacement_strategy = "string"
    is_multi_selection   = true
    default_values       = ["*"]
    nrql_query {
      account_ids = [var.account_id]
      query       = each.value.variable.query
    }
  }

  dynamic "page" {
    for_each = each.value.pages
    content {
      name = page.value.name

      dynamic "widget_billboard" {
        for_each = [for w in page.value.widgets : w if w.type == "billboard"]
        content {
          title  = widget_billboard.value.title
          row    = widget_billboard.value.row
          column = widget_billboard.value.column
          width  = widget_billboard.value.width
          height = widget_billboard.value.height
          nrql_query {
            account_id = var.account_id
            query      = widget_billboard.value.query
          }
        }
      }

      dynamic "widget_line" {
        for_each = [for w in page.value.widgets : w if w.type == "line"]
        content {
          title  = widget_line.value.title
          row    = widget_line.value.row
          column = widget_line.value.column
          width  = widget_line.value.width
          height = widget_line.value.height
          nrql_query {
            account_id = var.account_id
            query      = widget_line.value.query
          }
        }
      }

      dynamic "widget_table" {
        for_each = [for w in page.value.widgets : w if w.type == "table"]
        content {
          title  = widget_table.value.title
          row    = widget_table.value.row
          column = widget_table.value.column
          width  = widget_table.value.width
          height = widget_table.value.height
          nrql_query {
            account_id = var.account_id
            query      = widget_table.value.query
          }
        }
      }

      dynamic "widget_bar" {
        for_each = [for w in page.value.widgets : w if w.type == "bar"]
        content {
          title  = widget_bar.value.title
          row    = widget_bar.value.row
          column = widget_bar.value.column
          width  = widget_bar.value.width
          height = widget_bar.value.height
          nrql_query {
            account_id = var.account_id
            query      = widget_bar.value.query
          }
        }
      }
    }
  }
}
