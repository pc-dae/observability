# NRQL alert conditions, the New Relic equivalents of the grafana chart's Kubernetes alert rules,
# grafana/grafana/files/kubernetes-alert-rules.yaml, for the metrics the otel gateway sends to New Relic. Each is
# faceted by k8s.cluster.name and the attributes that say what is wrong, so each facet is an incident, as each series
# is an alert in Grafana. The grafana rules' PromQL labels are New Relic attributes here: cluster is k8s.cluster.name,
# namespace k8s.namespace.name, pod k8s.pod.name, container k8s.container.name, node k8s.node.name, and so on, as
# otel-cluster's transform/ksm sets them.
#
# New Relic doesn't get the containers' logs, they go to Splunk and Loki, so the KubePodLogErrors and
# KubePodLogWarnings rules have no equivalent. Each condition's name, severity and for match the Grafana rule's.
#
#   policy:      kubernetes, the conditions on one cluster's state, or platform, those on all clusters' metrics
#   severity:    critical or warning, the term the threshold is in. A warning term's incidents have priority HIGH
#   nrql:        the query, without SINCE or TIMESERIES. A condition evaluates it every aggregation window, 60s
#   operator:    above, above_or_equals, below, ... compared with threshold
#   for:         seconds the threshold must be breached for, every window, before the incident opens. 0 is one window
#   window:      the aggregation window in seconds, default 60
#   lossOfSignal: seconds without data before a loss of signal incident opens, for the conditions on metrics stopping
locals {
  pct  = { for k, r in var.alerts.resources : k => r.percent }
  rfor = { for k, r in var.alerts.resources : k => r.duration }

  all_conditions = {
    KubePodCrashLooping = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_pod_container_status_waiting_reason) WHERE reason = 'CrashLoopBackOff' FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name, k8s.container.name"
      operator    = "above_or_equals"
      threshold   = 1
      summary     = "Pod is crash looping."
      description = "A container has been in CrashLoopBackOff for 15 minutes."
    }
    # Pods owned by a Job are left out, as in the Grafana rule, otel-cluster sets k8s.job.name on their metrics
    KubePodNotReady = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_pod_status_phase) WHERE phase IN ('Pending', 'Unknown', 'Failed') AND k8s.job.name IS NULL FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name"
      operator    = "above"
      threshold   = 0
      summary     = "Pod has been in a non-ready state for more than 15 minutes."
      description = "A pod has been Pending, Unknown or Failed for 15 minutes."
    }
    KubeContainerImagePullFailing = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 600
      nrql        = "FROM Metric SELECT max(kube_pod_container_status_waiting_reason) WHERE reason IN ('ErrImagePull', 'ImagePullBackOff') FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name, k8s.container.name, reason"
      operator    = "above_or_equals"
      threshold   = 1
      summary     = "Container image can't be pulled."
      description = "A container has been waiting in ErrImagePull or ImagePullBackOff for 10 minutes."
      runbook     = "https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubecontainerwaiting"
    }
    # A container that restarted in a 10 minute window and whose last termination was OOMKilled. otel-cluster's
    # cumulativetodelta makes the restarts counter a delta, so its sum is the window's restarts
    KubeContainerOOMKilled = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 600
      window      = 600
      occurrences = "at_least_once"
      nrql        = "FROM Metric SELECT filter(max(kube_pod_container_status_last_terminated_reason), WHERE reason = 'OOMKilled') * filter(sum(kube_pod_container_status_restarts_total), WHERE metricName = 'kube_pod_container_status_restarts_total') FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name, k8s.container.name"
      operator    = "above"
      threshold   = 0
      summary     = "Container was OOM killed."
      description = "A container restarted in the last 10 minutes after it ran out of memory, OOMKilled."
      runbook     = "https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubepodcrashlooping"
    }
    KubeDeploymentReplicasMismatch = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_deployment_spec_replicas) - max(kube_deployment_status_replicas_available) FACET k8s.cluster.name, k8s.namespace.name, k8s.deployment.name"
      operator    = "above"
      threshold   = 0
      summary     = "Deployment has not matched the expected number of replicas."
      description = "A deployment has had fewer available replicas than it wants for 15 minutes."
    }
    KubeStatefulSetReplicasMismatch = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT abs(max(kube_statefulset_replicas) - max(kube_statefulset_status_replicas_ready)) FACET k8s.cluster.name, k8s.namespace.name, k8s.statefulset.name"
      operator    = "above"
      threshold   = 0
      summary     = "StatefulSet has not matched the expected number of replicas."
      description = "A StatefulSet has not had the replicas it wants ready for 15 minutes."
    }
    KubeDaemonSetRolloutStuck = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_daemonset_status_desired_number_scheduled) - max(kube_daemonset_status_number_ready) FACET k8s.cluster.name, k8s.namespace.name, k8s.daemonset.name"
      operator    = "above"
      threshold   = 0
      summary     = "DaemonSet rollout is stuck."
      description = "A DaemonSet has had fewer ready pods than it should have scheduled for 15 minutes."
    }
    KubeJobFailed = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_job_failed) FACET k8s.cluster.name, k8s.namespace.name, k8s.job.name"
      operator    = "above"
      threshold   = 0
      summary     = "Job failed to complete."
      description = "A job failed. Removing the failed job clears this alert."
    }
    # otel-cluster drops kube_node_status_condition's zero values for New Relic, so this looks for a Ready condition
    # whose status is false or unknown, rather than one whose true status is 0, as the Grafana rule does
    KubeNodeNotReady = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_node_status_condition) WHERE condition = 'Ready' AND status IN ('false', 'unknown') FACET k8s.cluster.name, k8s.node.name"
      operator    = "above"
      threshold   = 0
      summary     = "Node is not ready."
      description = "A node has been unready for 15 minutes."
    }
    # From otel-node's kubeletstats volume metrics, which New Relic gets, rather than the kubelet's
    # kubelet_volume_stats_*, which only VictoriaMetrics and Mimir get. ReadOnlyMany volumes aren't left out
    KubePersistentVolumeFillingUp = {
      policy      = "kubernetes"
      severity    = "critical"
      for         = 60
      nrql        = "FROM Metric SELECT min(k8s.volume.available) / max(k8s.volume.capacity) WHERE k8s.persistentvolumeclaim.name IS NOT NULL FACET k8s.cluster.name, k8s.namespace.name, k8s.persistentvolumeclaim.name"
      operator    = "below"
      threshold   = 0.03
      summary     = "Persistent volume is filling up."
      description = "A persistent volume claim's volume has less than 3% free space."
    }
    KubePersistentVolumeClaimPending = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_persistentvolumeclaim_status_phase) WHERE phase = 'Pending' FACET k8s.cluster.name, k8s.namespace.name, k8s.pvc.name"
      operator    = "above_or_equals"
      threshold   = 1
      summary     = "PersistentVolumeClaim is pending."
      description = "A PersistentVolumeClaim has been Pending, with no volume bound, for 15 minutes."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    KubePersistentVolumeErrors = {
      policy      = "kubernetes"
      severity    = "critical"
      for         = 300
      nrql        = "FROM Metric SELECT max(kube_persistentvolume_status_phase) WHERE phase IN ('Failed', 'Pending') FACET k8s.cluster.name, k8s.volume.name, phase"
      operator    = "above"
      threshold   = 0
      summary     = "Persistent volume has issues with provisioning."
      description = "A persistent volume has been Failed or Pending for 5 minutes."
    }
    # otel-node's kubeletstats k8s.container.cpu_limit_utilization, the container's CPU usage over its limit.
    # Containers without a limit have none
    KubeContainerCPUHigh = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = local.rfor.containerCPU
      nrql        = "FROM Metric SELECT max(k8s.container.cpu_limit_utilization) FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name, k8s.container.name"
      operator    = "above"
      threshold   = local.pct.containerCPU / 100
      summary     = "Container is using more than ${local.pct.containerCPU}% of its CPU limit."
      description = "A container has used more than ${local.pct.containerCPU}% of its CPU limit for ${local.rfor.containerCPU} seconds, and may be throttled."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # cAdvisor's working set, from otel-node, over kube-state-metrics' memory limit, from otel-cluster, both with the
    # k8s.* attributes. Containers without a limit have none
    KubeContainerMemoryHigh = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = local.rfor.containerMemory
      nrql        = "FROM Metric SELECT max(container_memory_working_set_bytes) / filter(max(kube_pod_container_resource_limits), WHERE resource = 'memory') WHERE k8s.container.name IS NOT NULL AND k8s.container.name NOT IN ('', 'POD') FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name, k8s.container.name"
      operator    = "above"
      threshold   = local.pct.containerMemory / 100
      summary     = "Container is using more than ${local.pct.containerMemory}% of its memory limit."
      description = "A container has used more than ${local.pct.containerMemory}% of its memory limit for ${local.rfor.containerMemory} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # otel-node's hostmetrics: the share of CPU time not idle, averaged over the node's CPUs
    KubeNodeCPUHigh = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = local.rfor.nodeCPU
      nrql        = "FROM Metric SELECT 1 - filter(average(system.cpu.utilization), WHERE state = 'idle') WHERE k8s.node.name IS NOT NULL FACET k8s.cluster.name, k8s.node.name"
      operator    = "above"
      threshold   = local.pct.nodeCPU / 100
      summary     = "Node CPU usage is above ${local.pct.nodeCPU}%."
      description = "A node has used more than ${local.pct.nodeCPU}% of its CPU for ${local.rfor.nodeCPU} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # otel-node's hostmetrics: the used share of the node's memory, which leaves out the page cache and buffers, as the
    # Grafana rule's share of memory that isn't available does
    KubeNodeMemoryHigh = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = local.rfor.nodeMemory
      nrql        = "FROM Metric SELECT filter(average(system.memory.utilization), WHERE state = 'used') WHERE k8s.node.name IS NOT NULL FACET k8s.cluster.name, k8s.node.name"
      operator    = "above"
      threshold   = local.pct.nodeMemory / 100
      summary     = "Node memory usage is above ${local.pct.nodeMemory}%."
      description = "A node has used more than ${local.pct.nodeMemory}% of its memory for ${local.rfor.nodeMemory} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # A cluster whose kube-state-metrics stop arriving: a loss of signal incident for its facet. New Relic keeps the
    # incident open until the metrics return or, like the Grafana rule's 3 hour lookback, for 3 hours
    KubernetesMetricsMissing = {
      policy       = "kubernetes"
      severity     = "critical"
      for          = 300
      nrql         = "FROM Metric SELECT count(kube_pod_status_phase) FACET k8s.cluster.name"
      operator     = "below"
      threshold    = 1
      lossOfSignal = 300
      timeLimit    = 10800
      summary      = "A cluster's Kubernetes metrics have stopped arriving."
      description  = "A cluster sent kube-state-metrics' metrics, but none for at least 5 minutes. Check its otel collectors, its kube-state-metrics and the otel gateway's exporter to New Relic."
      runbook      = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # No cluster's metrics at all, e.g. the gateways' New Relic target is off or its license key is wrong. It has no
    # cluster, so it is in the platform policy, whose alerts go to github.default's repository
    KubernetesMetricsAbsent = {
      policy       = "platform"
      severity     = "critical"
      for          = 600
      nrql         = "FROM Metric SELECT count(kube_pod_status_phase)"
      operator     = "below"
      threshold    = 1
      lossOfSignal = 600
      summary      = "No Kubernetes metrics in New Relic."
      description  = "New Relic has had no kube-state-metrics metrics from any cluster for 10 minutes, so the other conditions can't fire. Check that the otel gateways' newrelic target is enabled and exporting."
      runbook      = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
  }

  # The prober's synthetic probes, which have no Grafana rule: the prober's README asks for a loss of signal condition,
  # as an unreachable cluster can't report its own failure, and one for the probes it reports as failed
  synthetic_conditions = {
    SyntheticProbeMissing = {
      policy       = "synthetic"
      severity     = "critical"
      for          = 600
      nrql         = "FROM Metric SELECT count(synthetic.cluster.probe.duration) FACET k8s.cluster.name"
      operator     = "below"
      threshold    = 1
      lossOfSignal = 600
      timeLimit    = 10800
      summary      = "A cluster's synthetic probes have stopped arriving."
      description  = "The synthetic prober's probes of a cluster haven't reached New Relic for 10 minutes. Check the cluster's otel gateway and its ingress, and the prober."
      runbook      = "https://github.com/pc-dae/observability/blob/main/synthetic/prober/README.md"
    }
    SyntheticProbeFailing = {
      policy      = "synthetic"
      severity    = "warning"
      for         = 300
      window      = 300
      occurrences = "at_least_once"
      nrql        = "FROM Metric SELECT filter(count(synthetic.cluster.probe.duration), WHERE synthetic.probe.outcome IN ('error', 'timeout')) FACET k8s.cluster.name"
      operator    = "above"
      threshold   = 0
      summary     = "A cluster's synthetic probes are failing."
      description = "The synthetic prober reported failed or timed out probes of a cluster's otel gateway in the last 5 minutes."
      runbook     = "https://github.com/pc-dae/observability/blob/main/synthetic/prober/README.md"
    }
  }

  conditions = var.alerts.enabled ? {
    for name, c in merge(local.all_conditions, var.alerts.synthetic ? local.synthetic_conditions : {}) :
    name => c if !contains(var.alerts.disabled, name)
  } : {}

  policies = var.alerts.enabled ? {
    kubernetes = "Kubernetes"
    platform   = "Kubernetes platform"
    synthetic  = "Synthetic probes"
  } : {}
}

resource "newrelic_alert_policy" "this" {
  for_each = local.policies

  name = "${var.name_prefix}${each.value}"
  # One issue per incident, i.e. per condition and facet, as Grafana has one alert per series, so each becomes a
  # GitHub issue of its own
  incident_preference = "PER_CONDITION_AND_TARGET"
}

resource "newrelic_nrql_alert_condition" "this" {
  for_each = local.conditions

  policy_id   = newrelic_alert_policy.this[each.value.policy].id
  name        = each.key
  type        = "static"
  enabled     = true
  description = "${each.value.summary} ${each.value.description}"
  # The issue's title, the GitHub issue's summary. Its facets, e.g. the cluster and pod, are its tags
  title_template = each.value.summary
  runbook_url    = lookup(each.value, "runbook", "${var.alerts.runbookBaseUrl}/${lower(each.key)}")

  violation_time_limit_seconds = lookup(each.value, "timeLimit", 86400)

  nrql {
    query = each.value.nrql
  }

  aggregation_window = lookup(each.value, "window", 60)
  aggregation_method = "event_flow"
  aggregation_delay  = 120

  # A facet that stops reporting, e.g. a pod that was deleted, closes its incident, as a Grafana alert resolves when
  # its series goes. The loss of signal conditions open an incident instead
  expiration_duration            = lookup(each.value, "lossOfSignal", max(lookup(each.value, "window", 60) * 2, 600))
  open_violation_on_expiration   = lookup(each.value, "lossOfSignal", null) != null
  close_violations_on_expiration = lookup(each.value, "lossOfSignal", null) == null

  dynamic "critical" {
    for_each = each.value.severity == "critical" ? [1] : []
    content {
      operator              = each.value.operator
      threshold             = each.value.threshold
      threshold_duration    = max(each.value.for, lookup(each.value, "window", 60))
      threshold_occurrences = lookup(each.value, "occurrences", "all")
    }
  }

  dynamic "warning" {
    for_each = each.value.severity == "warning" ? [1] : []
    content {
      operator              = each.value.operator
      threshold             = each.value.threshold
      threshold_duration    = max(each.value.for, lookup(each.value, "window", 60))
      threshold_occurrences = lookup(each.value, "occurrences", "all")
    }
  }
}
