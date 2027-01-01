# NRQL alert conditions, the New Relic equivalents of the grafana chart's Kubernetes alert rules,
# grafana/grafana/files/kubernetes-alert-rules.yaml, for each data source var.sources names:
# - nr-agent: the New Relic Kubernetes agent's events, the newrelic/nr-agent chart's nri-bundle, K8sContainerSample,
#   K8sPodSample, K8sNodeSample and so on, with the clusterName, namespaceName, podName, containerName and nodeName
#   attributes, its containers' logs, Log with cluster_name, namespace_name, pod_name and container_name, and Flux's and
#   External Secrets' status metrics, which its nri-prometheus scrapes from kube-state-metrics
# - otel: the metrics the otel gateway sends to New Relic, with the k8s.* attributes otel-cluster's transform/ksm sets:
#   cluster is k8s.cluster.name, namespace k8s.namespace.name, pod k8s.pod.name, and so on
# Each source's conditions have the Grafana rules' names, severities and for, so alert_issues.py and the runbooks
# match them, in policies of their own, so each source's issues are routed by its cluster attribute, see
# notifications.tf. With both sources, each problem opens two issues, one from each. Each is faceted by the cluster
# and the attributes that say what is wrong, so each facet is an incident, as each series is an alert in Grafana.
#
# The apm conditions are on the voters apps' APM data, from the New Relic Java agent, and synthetic those on the
# synthetic prober's probes, which the otel gateways send.
#
#   policy:      the alert policy, see local.policies
#   severity:    critical or warning, the term the threshold is in. A warning term's incidents have priority HIGH
#   nrql:        the query, without SINCE or TIMESERIES. A condition evaluates it every aggregation window, 60s
#   operator:    above, above_or_equals, below, ... compared with threshold
#   for:         seconds the threshold must be breached for, every window, before the incident opens. 0 is one window
#   window:      the aggregation window in seconds, default 60
#   lossOfSignal: seconds without data before a loss of signal incident opens, for the conditions on metrics stopping
locals {
  pct  = { for k, r in var.alerts.resources : k => r.percent }
  rfor = { for k, r in var.alerts.resources : k => r.duration }
  logs = var.alerts.logs

  # A level in a log line without one of its own, level=error, "level":"error", [ERROR] or ERROR between spaces, in any
  # case, as Loki's detected_level and nr-agent's logs.excludeLines find them. RLIKE matches the whole line
  log_match = {
    errors   = "message RLIKE r'(?is).*(level=|\"level\":\\s*\"|\\[|\\s|^)(error|critical|fatal)(\\]|\"|\\s|$).*'"
    warnings = "message RLIKE r'(?is).*(level=|\"level\":\\s*\"|\\[|\\s|^)(warn|warning)(\\]|\"|\\s|$).*'"
  }

  # The apps' log conditions, var.alerts.appLogs: an Errors and a Tracebacks condition for each app, on its namespace's
  # lines, which fire on a single line, where KubePodLogErrors needs more than alerts.logs.errors.count. They match
  # Python's logging, a JSON line's level, ERROR or CRITICAL, or its exception, which New Relic parses into attributes,
  # or the text format of logging's default asctime, <date> <time>,<ms> <LEVEL> <logger>: <message>, e.g.
  # 2026-12-31 17:35:45,971 ERROR claude_orchestrator: poll failed, whose traceback is a line of its own. The JSON
  # patterns on message are for a source that doesn't parse the line, e.g. otel's OTLP logs. RLIKE matches the whole
  # line, so each pattern must match all of it. tests/main.tftest.hcl checks them against sample lines with regex(),
  # which is RE2, as RLIKE is
  app_log_patterns = {
    text_error     = "\\S+ \\S+ (ERROR|CRITICAL) .*"
    json_error     = "(?s)\\{.*\"level\":\\s*\"(ERROR|CRITICAL)\".*"
    json_exception = "(?s)\\{.*\"exception\":\\s*\".*"
  }
  app_log_match = {
    errors     = "message RLIKE r'${local.app_log_patterns.text_error}' OR message RLIKE r'${local.app_log_patterns.json_error}'"
    tracebacks = "message LIKE 'Traceback (most recent call last)%' OR message RLIKE r'${local.app_log_patterns.json_exception}'"
  }
  # Each source's log attributes and the policy its log conditions are in
  app_log_sources = {
    nr-agent = {
      policy    = "logs"
      namespace = "namespace_name"
      level     = "level"
      facet     = "cluster_name, namespace_name, pod_name, container_name"
    }
    otel = {
      policy    = "otel-kubernetes"
      namespace = "k8s.namespace.name"
      level     = "severity.text"
      facet     = "k8s.cluster.name, k8s.namespace.name, k8s.pod.name, k8s.container.name"
    }
  }
  app_log_conditions = {
    for src, a in local.app_log_sources : src => merge({}, [for app in var.alerts.appLogs : {
      "${app.name}Errors" = {
        policy      = a.policy
        severity    = "warning"
        for         = 300
        window      = 300
        occurrences = "at_least_once"
        nrql        = "FROM Log SELECT count(*) WHERE ${a.namespace} = '${app.namespace}' AND (upper(${a.level}) IN ('ERROR', 'CRITICAL') OR ${local.app_log_match.errors}) FACET ${a.facet}"
        operator    = "above"
        threshold   = 0
        summary     = "${app.name} logged an error."
        description = "A container in the ${app.namespace} namespace logged an ERROR or CRITICAL line in the last 5 minutes. Read its log around the time it fired, and find the cause in the app's source."
        runbook     = app.runbook
      }
      "${app.name}Tracebacks" = {
        policy      = a.policy
        severity    = "warning"
        for         = 300
        window      = 300
        occurrences = "at_least_once"
        nrql        = "FROM Log SELECT count(*) WHERE ${a.namespace} = '${app.namespace}' AND (exception IS NOT NULL OR ${local.app_log_match.tracebacks}) FACET ${a.facet}"
        operator    = "above"
        threshold   = 0
        summary     = "${app.name} logged a traceback."
        description = "A container in the ${app.namespace} namespace logged an exception's traceback in the last 5 minutes, an error it didn't expect. Read its log around the time it fired, and find the cause in the app's source."
        runbook     = app.runbook
      }
    }]...)
  }

  # The nr-agent conditions. nri-kubernetes scrapes the kubelet and kube-state-metrics every 40s, nr-agent's interval,
  # so each 60s window has a sample of each object
  nr_agent_conditions = {
    KubePodCrashLooping = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM K8sContainerSample SELECT count(*) WHERE status = 'Waiting' AND reason = 'CrashLoopBackOff' FACET clusterName, namespaceName, podName, containerName"
      operator    = "above_or_equals"
      threshold   = 1
      summary     = "Pod is crash looping."
      description = "A container has been in CrashLoopBackOff for 15 minutes."
    }
    # Pods a Job created are left out, as in the Grafana rule
    KubePodNotReady = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM K8sPodSample SELECT count(*) WHERE status IN ('Pending', 'Unknown', 'Failed') AND (createdKind IS NULL OR createdKind != 'Job') FACET clusterName, namespaceName, podName"
      operator    = "above"
      threshold   = 0
      summary     = "Pod has been in a non-ready state for more than 15 minutes."
      description = "A pod has been Pending, Unknown or Failed for 15 minutes."
    }
    KubeContainerImagePullFailing = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 600
      nrql        = "FROM K8sContainerSample SELECT count(*) WHERE status = 'Waiting' AND reason IN ('ErrImagePull', 'ImagePullBackOff') FACET clusterName, namespaceName, podName, containerName, reason"
      operator    = "above_or_equals"
      threshold   = 1
      summary     = "Container image can't be pulled."
      description = "A container has been waiting in ErrImagePull or ImagePullBackOff for 10 minutes."
      runbook     = "https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubecontainerwaiting"
    }
    # A container that restarted in a 10 minute window and whose last termination was OOMKilled. restartCountDelta is
    # the restarts since the last sample
    KubeContainerOOMKilled = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 600
      window      = 600
      occurrences = "at_least_once"
      nrql        = "FROM K8sContainerSample SELECT sum(restartCountDelta) WHERE lastTerminatedExitReason = 'OOMKilled' FACET clusterName, namespaceName, podName, containerName"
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
      nrql        = "FROM K8sDeploymentSample SELECT max(podsDesired) - max(podsAvailable) FACET clusterName, namespaceName, deploymentName"
      operator    = "above"
      threshold   = 0
      summary     = "Deployment has not matched the expected number of replicas."
      description = "A deployment has had fewer available replicas than it wants for 15 minutes."
    }
    KubeStatefulSetReplicasMismatch = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM K8sStatefulsetSample SELECT abs(max(podsDesired) - max(podsReady)) FACET clusterName, namespaceName, statefulsetName"
      operator    = "above"
      threshold   = 0
      summary     = "StatefulSet has not matched the expected number of replicas."
      description = "A StatefulSet has not had the replicas it wants ready for 15 minutes."
    }
    KubeDaemonSetRolloutStuck = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM K8sDaemonsetSample SELECT max(podsDesired) - max(podsReady) FACET clusterName, namespaceName, daemonsetName"
      operator    = "above"
      threshold   = 0
      summary     = "DaemonSet rollout is stuck."
      description = "A DaemonSet has had fewer ready pods than it should have scheduled for 15 minutes."
    }
    # failed is kube_job_failed's condition, true when the Job has failed
    KubeJobFailed = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM K8sJobSample SELECT count(*) WHERE failed = 'true' FACET clusterName, namespaceName, jobName"
      operator    = "above"
      threshold   = 0
      summary     = "Job failed to complete."
      description = "A job failed. Removing the failed job clears this alert."
    }
    # condition.Ready is 1 when the node's Ready condition is True
    KubeNodeNotReady = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM K8sNodeSample SELECT min(`condition.Ready`) FACET clusterName, nodeName"
      operator    = "below"
      threshold   = 1
      summary     = "Node is not ready."
      description = "A node has been unready for 15 minutes."
    }
    # The kubelet's volume stats, for the volumes of PersistentVolumeClaims. ReadOnlyMany volumes aren't left out. The
    # kubelet reports none for local-path or hostPath volumes, so on kind it has no data: KubeNodeDiskFillingUp covers
    # them, as they are on the node's disk
    KubePersistentVolumeFillingUp = {
      policy      = "kubernetes"
      severity    = "critical"
      for         = 60
      nrql        = "FROM K8sVolumeSample SELECT min(fsAvailableBytes) / max(fsCapacityBytes) WHERE persistent = 'true' AND pvcName IS NOT NULL FACET clusterName, namespaceName, pvcName"
      operator    = "below"
      threshold   = 0.03
      summary     = "Persistent volume is filling up."
      description = "A persistent volume claim's volume has less than 3% free space. The kubelet reports no volume stats for local-path or hostPath volumes, e.g. on kind, so KubeNodeDiskFillingUp covers those."
    }
    KubePersistentVolumeClaimPending = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM K8sPersistentVolumeClaimSample SELECT count(*) WHERE statusPhase = 'Pending' FACET clusterName, namespaceName, pvcName"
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
      nrql        = "FROM K8sPersistentVolumeSample SELECT count(*) WHERE statusPhase IN ('Failed', 'Pending') FACET clusterName, volumeName, statusPhase"
      operator    = "above"
      threshold   = 0
      summary     = "Persistent volume has issues with provisioning."
      description = "A persistent volume has been Failed or Pending for 5 minutes."
    }
    # cpuCoresUtilization is the container's CPU usage as a percentage of its limit. Containers without a limit have none
    KubeContainerCPUHigh = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = local.rfor.containerCPU
      nrql        = "FROM K8sContainerSample SELECT max(cpuCoresUtilization) FACET clusterName, namespaceName, podName, containerName"
      operator    = "above"
      threshold   = local.pct.containerCPU
      summary     = "Container is using more than ${local.pct.containerCPU}% of its CPU limit."
      description = "A container has used more than ${local.pct.containerCPU}% of its CPU limit for ${local.rfor.containerCPU} seconds, and may be throttled."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # The working set as a percentage of the memory limit, as the Grafana rule. nri-kubernetes' memoryUtilization is
    # the usage, which has the page cache, so it isn't used. Containers without a limit have none
    KubeContainerMemoryHigh = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = local.rfor.containerMemory
      nrql        = "FROM K8sContainerSample SELECT max(memoryWorkingSetBytes) * 100 / max(memoryLimitBytes) WHERE memoryLimitBytes > 0 FACET clusterName, namespaceName, podName, containerName"
      operator    = "above"
      threshold   = local.pct.containerMemory
      summary     = "Container is using more than ${local.pct.containerMemory}% of its memory limit."
      description = "A container has used more than ${local.pct.containerMemory}% of its memory limit for ${local.rfor.containerMemory} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # The node's CPU usage as a percentage of its allocatable CPU
    KubeNodeCPUHigh = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = local.rfor.nodeCPU
      nrql        = "FROM K8sNodeSample SELECT average(allocatableCpuCoresUtilization) FACET clusterName, nodeName"
      operator    = "above"
      threshold   = local.pct.nodeCPU
      summary     = "Node CPU usage is above ${local.pct.nodeCPU}%."
      description = "A node has used more than ${local.pct.nodeCPU}% of its CPU for ${local.rfor.nodeCPU} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # The node's working set as a percentage of its allocatable memory, which leaves out the page cache, as the Grafana
    # rule's share of memory that isn't available does
    KubeNodeMemoryHigh = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = local.rfor.nodeMemory
      nrql        = "FROM K8sNodeSample SELECT average(allocatableMemoryUtilization) FACET clusterName, nodeName"
      operator    = "above"
      threshold   = local.pct.nodeMemory
      summary     = "Node memory usage is above ${local.pct.nodeMemory}%."
      description = "A node has used more than ${local.pct.nodeMemory}% of its memory for ${local.rfor.nodeMemory} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # The node's root filesystem, fsCapacityUtilization, a percentage. It has no Grafana rule. On kind the
    # PersistentVolumeClaims' local-path and hostPath volumes are on the node's disk, and the kubelet reports no volume
    # stats for them, so KubePersistentVolumeFillingUp has no data, and this covers them too
    KubeNodeDiskFillingUp = {
      policy      = "kubernetes"
      severity    = "critical"
      for         = local.rfor.nodeDisk
      nrql        = "FROM K8sNodeSample SELECT max(fsCapacityUtilization) FACET clusterName, nodeName"
      operator    = "above"
      threshold   = local.pct.nodeDisk
      summary     = "Node disk usage is above ${local.pct.nodeDisk}%."
      description = "A node's filesystem has been more than ${local.pct.nodeDisk}% full for ${local.rfor.nodeDisk} seconds. On kind this is also the disk the PersistentVolumeClaims' local-path and hostPath volumes use, which KubePersistentVolumeFillingUp can't see. Find what is using it, e.g. images, container logs or volumes, and free space or grow the disk."
      runbook     = "https://github.com/pc-dae/observability/blob/main/newrelic/terraform/README.md#conditions-without-a-grafana-rule"
    }
    # The containers' logs, which nr-agent's newrelic-logging sends, but not those of the namespaces its
    # logs.excludeNamespaces leaves out, see README.md. In low data mode a line has only message, so its level is
    # matched in it, or in level, when New Relic parses one out of a JSON line
    KubePodLogErrors = {
      policy      = "logs"
      severity    = "warning"
      for         = local.logs.errors.duration
      window      = local.logs.errors.window
      nrql        = "FROM Log SELECT count(*) WHERE namespace_name IS NOT NULL AND (lower(level) IN ('error', 'critical', 'fatal') OR ${local.log_match.errors}) FACET cluster_name, namespace_name, pod_name, container_name"
      operator    = "above"
      threshold   = local.logs.errors.count
      summary     = "Container is logging errors."
      description = "A container logged more than ${local.logs.errors.count} error lines in ${local.logs.errors.window} seconds, for ${local.logs.errors.duration} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    KubePodLogWarnings = {
      policy      = "logs"
      severity    = "warning"
      for         = local.logs.warnings.duration
      window      = local.logs.warnings.window
      nrql        = "FROM Log SELECT count(*) WHERE namespace_name IS NOT NULL AND (lower(level) IN ('warn', 'warning') OR ${local.log_match.warnings}) FACET cluster_name, namespace_name, pod_name, container_name"
      operator    = "above"
      threshold   = local.logs.warnings.count
      summary     = "Container is logging many warnings."
      description = "A container logged more than ${local.logs.warnings.count} warning lines in ${local.logs.warnings.window} seconds, for ${local.logs.warnings.duration} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # Flux objects that aren't Ready, from kube-state-metrics' gotk_resource_info, which nr-agent's nri-prometheus
    # scrapes, one series per object, with its Ready condition's status in ready. Suspended objects aren't checked. A
    # HelmRelease that keeps failing switches between False and Unknown while helm-controller retries, so a 10 minute
    # window counts an object as failing if its Ready was False at any time in it: the incident stays open through the
    # retries, and closes after a window without False, 10 to 20 minutes after the object is Ready
    FluxReconciliationFailure = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 600
      window      = 600
      nrql        = "FROM Metric SELECT max(gotk_resource_info) WHERE ready = 'False' AND (suspended IS NULL OR suspended != 'true') FACET clusterName, customresource_kind, exported_namespace, name"
      operator    = "above_or_equals"
      threshold   = 1
      summary     = "Flux object is not Ready."
      description = "A Flux object has had its Ready condition False, or Unknown while it retries after being False, for 10 minutes. Run flux get all -A, or kubectl describe the object, for its reason and message, e.g. DependencyNotReady, BuildFailed, a failed health check or a failed Helm upgrade."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    FluxReconciliationStuck = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 1800
      nrql        = "FROM Metric SELECT max(gotk_resource_info) WHERE ready = 'Unknown' AND (suspended IS NULL OR suspended != 'true') FACET clusterName, customresource_kind, exported_namespace, name"
      operator    = "above_or_equals"
      threshold   = 1
      summary     = "Flux object has been reconciling for 30 minutes."
      description = "A Flux object has had its Ready condition Unknown, reconciliation in progress, for 30 minutes, so its reconciliation is stuck. Run flux get all -A, or kubectl describe the object, and check its controller's logs."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # ExternalSecrets and PushSecrets that aren't Ready, from kube-state-metrics' externalsecrets_resource_info, with
    # the Ready condition's reason
    ExternalSecretNotReady = {
      policy      = "kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(externalsecrets_resource_info) WHERE ready = 'False' FACET clusterName, customresource_kind, exported_namespace, name, reason"
      operator    = "above_or_equals"
      threshold   = 1
      summary     = "ExternalSecret or PushSecret is not Ready."
      description = "An ExternalSecret or PushSecret has had its Ready condition False for 15 minutes. An ExternalSecret keeps its Secret's last value and a PushSecret leaves the secret in its store as it was. Run kubectl describe on it for its condition's message, e.g. a 403 from Vault, and check its SecretStore and the external-secrets controller's logs."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # A cluster whose nr-agent data stops arriving: a loss of signal incident for its facet. New Relic keeps the
    # incident open until the data returns or, like the Grafana rule's 3 hour lookback, for 3 hours
    KubernetesMetricsMissing = {
      policy       = "kubernetes"
      severity     = "critical"
      for          = 300
      nrql         = "FROM K8sPodSample SELECT count(*) FACET clusterName"
      operator     = "below"
      threshold    = 1
      lossOfSignal = 300
      timeLimit    = 10800
      summary      = "A cluster's Kubernetes metrics have stopped arriving."
      description  = "A cluster sent the New Relic Kubernetes agent's pod samples, but none for at least 5 minutes. Check its nr-agent pods, the newrelic-key secret's licence key and its kube-state-metrics."
      runbook      = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    # A cluster whose containers' logs stop arriving, e.g. newrelic-logging stopped or its excludeLines drops every
    # line, so KubePodLogErrors and KubePodLogWarnings go quiet. It has no Grafana rule. It is in the logs policy, as it
    # is faceted by cluster_name. Only warning and higher, and unlevelled, lines are sent, so it allows 15 minutes
    # without a line
    KubernetesLogsMissing = {
      policy       = "logs"
      severity     = "critical"
      for          = 900
      nrql         = "FROM Log SELECT count(*) WHERE cluster_name IS NOT NULL FACET cluster_name"
      operator     = "below"
      threshold    = 1
      lossOfSignal = 900
      timeLimit    = 10800
      summary      = "A cluster's container logs have stopped arriving."
      description  = "A cluster sent its containers' logs, but none for at least 15 minutes, so KubePodLogErrors and KubePodLogWarnings can't fire. Check its nr-agent newrelic-logging pods and their logs, and its logs.excludeLines and logs.excludeNamespaces values."
      runbook      = "https://github.com/pc-dae/observability/blob/main/newrelic/terraform/README.md#conditions-without-a-grafana-rule"
    }
    # No cluster's nr-agent data at all. It has no cluster, so it is in the platform policy, whose alerts go to
    # github.default's repository
    KubernetesMetricsAbsent = {
      policy       = "platform"
      severity     = "critical"
      for          = 600
      nrql         = "FROM K8sPodSample SELECT count(*)"
      operator     = "below"
      threshold    = 1
      lossOfSignal = 600
      summary      = "No Kubernetes metrics in New Relic."
      description  = "New Relic has had no pod samples from the New Relic Kubernetes agent on any cluster for 10 minutes, so the other conditions can't fire. Check that nr-agent is deployed and its licence key is right."
      runbook      = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
  }

  # The otel conditions, on the metrics the otel gateway sends to New Relic. Some use different metrics from their
  # Grafana rule, because New Relic gets different data, see README.md
  otel_conditions = {
    KubePodCrashLooping = {
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_pod_status_phase) WHERE phase IN ('Pending', 'Unknown', 'Failed') AND k8s.job.name IS NULL FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name"
      operator    = "above"
      threshold   = 0
      summary     = "Pod has been in a non-ready state for more than 15 minutes."
      description = "A pod has been Pending, Unknown or Failed for 15 minutes."
    }
    KubeContainerImagePullFailing = {
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_deployment_spec_replicas) - max(kube_deployment_status_replicas_available) FACET k8s.cluster.name, k8s.namespace.name, k8s.deployment.name"
      operator    = "above"
      threshold   = 0
      summary     = "Deployment has not matched the expected number of replicas."
      description = "A deployment has had fewer available replicas than it wants for 15 minutes."
    }
    KubeStatefulSetReplicasMismatch = {
      policy      = "otel-kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT abs(max(kube_statefulset_replicas) - max(kube_statefulset_status_replicas_ready)) FACET k8s.cluster.name, k8s.namespace.name, k8s.statefulset.name"
      operator    = "above"
      threshold   = 0
      summary     = "StatefulSet has not matched the expected number of replicas."
      description = "A StatefulSet has not had the replicas it wants ready for 15 minutes."
    }
    KubeDaemonSetRolloutStuck = {
      policy      = "otel-kubernetes"
      severity    = "warning"
      for         = 900
      nrql        = "FROM Metric SELECT max(kube_daemonset_status_desired_number_scheduled) - max(kube_daemonset_status_number_ready) FACET k8s.cluster.name, k8s.namespace.name, k8s.daemonset.name"
      operator    = "above"
      threshold   = 0
      summary     = "DaemonSet rollout is stuck."
      description = "A DaemonSet has had fewer ready pods than it should have scheduled for 15 minutes."
    }
    KubeJobFailed = {
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
      severity    = "critical"
      for         = 60
      nrql        = "FROM Metric SELECT min(k8s.volume.available) / max(k8s.volume.capacity) WHERE k8s.persistentvolumeclaim.name IS NOT NULL FACET k8s.cluster.name, k8s.namespace.name, k8s.persistentvolumeclaim.name"
      operator    = "below"
      threshold   = 0.03
      summary     = "Persistent volume is filling up."
      description = "A persistent volume claim's volume has less than 3% free space."
    }
    KubePersistentVolumeClaimPending = {
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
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
      policy      = "otel-kubernetes"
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
      policy       = "otel-kubernetes"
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
      policy       = "otel-platform"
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
    # The containers' logs, when the otel gateways send them to New Relic, targets.newrelic.logs, with their OTLP
    # severity, severity.text, or, when they have none, a level in the line, as Loki's detected_level
    KubePodLogErrors = {
      policy      = "otel-kubernetes"
      severity    = "warning"
      for         = local.logs.errors.duration
      window      = local.logs.errors.window
      nrql        = "FROM Log SELECT count(*) WHERE k8s.namespace.name IS NOT NULL AND (lower(severity.text) IN ('error', 'critical', 'fatal') OR ${local.log_match.errors}) FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name, k8s.container.name"
      operator    = "above"
      threshold   = local.logs.errors.count
      summary     = "Container is logging errors."
      description = "A container logged more than ${local.logs.errors.count} error lines in ${local.logs.errors.window} seconds, for ${local.logs.errors.duration} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
    KubePodLogWarnings = {
      policy      = "otel-kubernetes"
      severity    = "warning"
      for         = local.logs.warnings.duration
      window      = local.logs.warnings.window
      nrql        = "FROM Log SELECT count(*) WHERE k8s.namespace.name IS NOT NULL AND (lower(severity.text) IN ('warn', 'warning') OR ${local.log_match.warnings}) FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name, k8s.container.name"
      operator    = "above"
      threshold   = local.logs.warnings.count
      summary     = "Container is logging many warnings."
      description = "A container logged more than ${local.logs.warnings.count} warning lines in ${local.logs.warnings.window} seconds, for ${local.logs.warnings.duration} seconds."
      runbook     = "https://github.com/pc-dae/observability/blob/main/grafana/README.md#alert-rules"
    }
  }

  # The voters apps' APM data, from the New Relic Java agent, its NEW_RELIC_APP_NAMEs, apm.apps. Faceted by appName and
  # tags.namespace, the namespace the voters repository's deploy/tracing sets in NEW_RELIC_LABELS, when New Relic adds
  # it to the Transaction events. They have no cluster, so they go to github.default's repository
  apm_apps = join(", ", [for a in var.apm.apps : "'${a}'"])
  apm_conditions = {
    ApmErrorRateHigh = {
      policy      = "apm"
      severity    = "warning"
      for         = var.apm.errorRate.duration
      nrql        = "FROM Transaction SELECT percentage(count(*), WHERE error IS true) WHERE appName IN (${local.apm_apps}) FACET appName, tags.namespace"
      operator    = "above"
      threshold   = var.apm.errorRate.percent
      summary     = "App's error rate is above ${var.apm.errorRate.percent}%."
      description = "More than ${var.apm.errorRate.percent}% of an app's transactions have failed for ${var.apm.errorRate.duration} seconds. See its errors in New Relic APM, or the Voters APM dashboard."
      runbook     = "https://github.com/pc-dae/observability/blob/main/newrelic/terraform/README.md#apm"
    }
    ApmResponseTimeHigh = {
      policy      = "apm"
      severity    = "warning"
      for         = var.apm.responseTime.duration
      nrql        = "FROM Transaction SELECT percentile(duration, 95) WHERE appName IN (${local.apm_apps}) AND transactionType = 'Web' FACET appName, tags.namespace"
      operator    = "above"
      threshold   = var.apm.responseTime.seconds
      summary     = "App's 95th percentile response time is above ${var.apm.responseTime.seconds} seconds."
      description = "An app's web transactions' 95th percentile response time has been above ${var.apm.responseTime.seconds} seconds for ${var.apm.responseTime.duration} seconds. See its slowest transactions in New Relic APM, or the Voters APM dashboard."
      runbook     = "https://github.com/pc-dae/observability/blob/main/newrelic/terraform/README.md#apm"
    }
    # Too few transactions, or none at all, a loss of signal incident, e.g. the app is down or its agent is off. The
    # incident closes after 3 hours without data, e.g. for an app that was removed
    ApmThroughputLow = {
      policy       = "apm"
      severity     = "critical"
      for          = var.apm.throughput.duration
      nrql         = "FROM Transaction SELECT count(*) WHERE appName IN (${local.apm_apps}) FACET appName, tags.namespace"
      operator     = "below"
      threshold    = var.apm.throughput.perMinute
      lossOfSignal = var.apm.throughput.duration
      timeLimit    = 10800
      summary      = "App's throughput is below ${var.apm.throughput.perMinute} transactions a minute."
      description  = "An app has had fewer than ${var.apm.throughput.perMinute} transactions a minute, or none, for ${var.apm.throughput.duration} seconds. Check its pods, and that its New Relic agent is enabled, votersNewRelic."
      runbook      = "https://github.com/pc-dae/observability/blob/main/newrelic/terraform/README.md#apm"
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

  sources     = toset(var.sources)
  apm_enabled = var.apm.enabled && length(var.apm.apps) > 0
  condition_set = merge(
    contains(local.sources, "nr-agent") ? { for k, c in local.nr_agent_conditions : "nr-agent/${k}" => merge(c, { name = k }) } : {},
    contains(local.sources, "otel") ? { for k, c in local.otel_conditions : "otel/${k}" => merge(c, { name = k }) } : {},
    contains(local.sources, "nr-agent") ? { for k, c in local.app_log_conditions["nr-agent"] : "nr-agent/${k}" => merge(c, { name = k }) } : {},
    contains(local.sources, "otel") ? { for k, c in local.app_log_conditions["otel"] : "otel/${k}" => merge(c, { name = k }) } : {},
    local.apm_enabled ? { for k, c in local.apm_conditions : "apm/${k}" => merge(c, { name = k }) } : {},
    var.synthetic ? { for k, c in local.synthetic_conditions : "synthetic/${k}" => merge(c, { name = k }) } : {},
  )

  # Keyed <set>/<name>, e.g. nr-agent/KubePodCrashLooping, as both sources have conditions of the same name
  conditions = var.alerts.enabled ? {
    for key, c in local.condition_set : key => c if !contains(var.alerts.disabled, c.name)
  } : {}

  # Each policy's issues are routed by the cluster attribute its conditions facet by, see notifications.tf
  all_policies = {
    kubernetes      = { name = "Kubernetes", route = "nr-agent", enabled = contains(local.sources, "nr-agent") }
    platform        = { name = "Kubernetes platform", route = "nr-agent", enabled = contains(local.sources, "nr-agent") }
    logs            = { name = "Kubernetes logs", route = "logs", enabled = contains(local.sources, "nr-agent") }
    apm             = { name = "APM", route = "nr-agent", enabled = local.apm_enabled }
    otel-kubernetes = { name = "Kubernetes (otel)", route = "otel", enabled = contains(local.sources, "otel") }
    otel-platform   = { name = "Kubernetes platform (otel)", route = "otel", enabled = contains(local.sources, "otel") }
    synthetic       = { name = "Synthetic probes", route = "otel", enabled = var.synthetic }
  }
  policies = var.alerts.enabled ? { for k, p in local.all_policies : k => p if p.enabled } : {}

  # The cluster attribute each route's issues have as a tag, from its conditions' facets
  route_cluster_tags = {
    nr-agent = "clusterName"
    logs     = "cluster_name"
    otel     = "k8s.cluster.name"
  }
}

# Checks that no app's <name>Errors or <name>Tracebacks is a built-in condition's name, which it would replace in
# condition_set, and share alerts.disabled with
resource "terraform_data" "app_logs" {
  count = length(var.alerts.appLogs) > 0 ? 1 : 0

  lifecycle {
    precondition {
      condition = length(setintersection(
        toset(flatten([for a in var.alerts.appLogs : ["${a.name}Errors", "${a.name}Tracebacks"]])),
        toset(concat(keys(local.nr_agent_conditions), keys(local.otel_conditions))),
      )) == 0
      error_message = "alerts.appLogs names can't make a built-in condition's name, e.g. KubePodLog makes KubePodLogErrors."
    }
  }
}

resource "newrelic_alert_policy" "this" {
  for_each = local.policies

  name = "${var.name_prefix}${each.value.name}"
  # One issue per incident, i.e. per condition and facet, as Grafana has one alert per series, so each becomes a
  # GitHub issue of its own
  incident_preference = "PER_CONDITION_AND_TARGET"
}

resource "newrelic_nrql_alert_condition" "this" {
  for_each = local.conditions

  policy_id   = newrelic_alert_policy.this[each.value.policy].id
  name        = each.value.name
  type        = "static"
  enabled     = true
  description = "${each.value.summary} ${each.value.description}"
  # The issue's title, the GitHub issue's summary. Its facets, e.g. the cluster and pod, are its tags
  title_template = each.value.summary
  runbook_url    = lookup(each.value, "runbook", "${var.alerts.runbookBaseUrl}/${lower(each.value.name)}")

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
