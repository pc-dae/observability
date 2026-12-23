# Two dashboards, in the New Relic account the otel gateways send to:
# - OpenTelemetry collectors: the collectors' own metrics, which each collector scrapes from itself, prometheus/self,
#   and sends to New Relic labelled with otelcol_component, gateway, node, cluster, forwarder or vm_collector, and its
#   k8s.pod.name: memory and CPU, the bytes, metric points and log records each exporter sends a minute, its queue,
#   and the metric points each receiver accepts and refuses. The New Relic version of Grafana's OpenTelemetry
#   Collector Health dashboard
# - Synthetic probes: the synthetic prober's probes of each cluster's gateway, synthetic.cluster.probe.duration, and
#   the gateways' canary metric, the New Relic version of Grafana's Synthetic Probes dashboard
# Both have a cluster variable, the k8s.cluster.name values to show, all of them by default.
# The collectors' counters arrive as cumulative sums, which New Relic turns into deltas, so rate(sum(x), 1 minute) is
# the count a minute.
locals {
  cluster_filter = "k8s.cluster.name IN ({{cluster}})"

  dashboards = var.dashboards_enabled ? {
    otel-collectors = {
      name        = "${var.name_prefix}OpenTelemetry collectors"
      description = "The otel collectors' memory and CPU, exporters' bytes, metric points and log records sent a minute and queues, and receivers' metric points"
      variable    = "FROM Metric SELECT uniques(k8s.cluster.name, 1000) WHERE otelcol_component IS NOT NULL SINCE 1 day ago"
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
      name        = "${var.name_prefix}Synthetic probes"
      description = "The synthetic prober's probes of each cluster's otel gateway: outcomes, durations and failures"
      variable    = "FROM Metric SELECT uniques(k8s.cluster.name, 1000) WHERE metricName = 'synthetic.cluster.probe.duration' SINCE 1 day ago"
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
  } : {}
}

resource "newrelic_one_dashboard" "this" {
  for_each = local.dashboards

  name        = each.value.name
  description = each.value.description
  permissions = "public_read_only"

  variable {
    name                 = "cluster"
    title                = "Cluster"
    type                 = "nrql"
    replacement_strategy = "string"
    is_multi_selection   = true
    default_values       = ["*"]
    nrql_query {
      account_ids = [var.account_id]
      query       = each.value.variable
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
