# tofu test, with a mocked New Relic provider, so it needs no account: checks the conditions, policies, dashboards
# and GitHub workflows the variables make, and that the validations reject bad values. Run from newrelic/terraform:
#   tofu init -backend=false && tofu test
mock_provider "newrelic" {
  mock_resource "newrelic_alert_policy" {
    defaults = { id = "1234" }
  }
}

variables {
  account_id = 1234567
  api_key    = "NRAK-TEST"
}

run "defaults" {
  assert {
    condition     = length(local.app_log_conditions["nr-agent"]) == 0 && length(local.app_log_conditions["otel"]) == 0
    error_message = "alerts.appLogs is empty by default, so there are no app log conditions"
  }
  assert {
    condition     = length([for k in keys(newrelic_nrql_alert_condition.this) : k if startswith(k, "nr-agent/")]) == 25
    error_message = "the defaults should make the 25 nr-agent conditions"
  }
  assert {
    condition     = toset([for k in keys(newrelic_nrql_alert_condition.this) : k if !startswith(k, "nr-agent/")]) == toset(["apm/ApmErrorRateHigh", "apm/ApmResponseTimeHigh", "apm/ApmThroughputLow"])
    error_message = "the defaults should make the APM conditions, and no otel or synthetic ones"
  }
  assert {
    condition     = toset(keys(newrelic_alert_policy.this)) == toset(["kubernetes", "platform", "logs", "apm"])
    error_message = "the defaults should make the nr-agent and APM policies"
  }
  assert {
    condition     = toset(keys(newrelic_one_dashboard.this)) == toset(["kubernetes", "voters-apm"])
    error_message = "the defaults should make the Kubernetes and Voters APM dashboards, not the otel or synthetic ones"
  }
  assert {
    condition     = [for p in newrelic_one_dashboard.this["kubernetes"].page : p.name] == ["Overview", "Nodes", "Pods", "Volumes", "Flux and secrets", "Logs"]
    error_message = "the Kubernetes dashboard's pages should be in order"
  }
  assert {
    condition     = newrelic_one_dashboard.this["kubernetes"].variable[0].name == "cluster" && strcontains(newrelic_one_dashboard.this["kubernetes"].variable[0].nrql_query[0].query, "clusterName")
    error_message = "the Kubernetes dashboard's variable should be nr-agent's clusterName"
  }
  assert {
    condition     = newrelic_one_dashboard.this["voters-apm"].variable[0].name == "app" && strcontains(newrelic_one_dashboard.this["voters-apm"].variable[0].nrql_query[0].query, "appName IN ('voters-api', 'sim-api')")
    error_message = "the Voters APM dashboard's variable should be the voters apps"
  }
  assert {
    condition = alltrue(flatten([for p in newrelic_one_dashboard.this["kubernetes"].page : [
      for w in concat(p.widget_billboard, p.widget_line, p.widget_table) : strcontains(w.nrql_query[0].query, "IN ({{cluster}})")
    ]]))
    error_message = "every Kubernetes dashboard chart should filter by the cluster variable"
  }
  assert {
    condition     = length(newrelic_workflow.github) == 0 && length(newrelic_notification_destination.github) == 0
    error_message = "github is off by default"
  }
  # Every Kubernetes condition is faceted by its source's cluster attribute first, so its alerts can be routed, except
  # KubernetesMetricsAbsent's, which is about all clusters
  assert {
    condition = alltrue([
      for k, c in newrelic_nrql_alert_condition.this : strcontains(c.nrql[0].query, "FACET clusterName") || strcontains(c.nrql[0].query, "FACET cluster_name")
      if startswith(k, "nr-agent/") && k != "nr-agent/KubernetesMetricsAbsent"
    ])
    error_message = "every nr-agent condition but KubernetesMetricsAbsent should facet by clusterName, or cluster_name for logs, first"
  }
  assert {
    condition     = alltrue([for k, c in local.conditions : strcontains(c.nrql, "FACET cluster_name") == (c.policy == "logs")])
    error_message = "the conditions faceted by cluster_name, nr-agent's logs, should be in the logs policy, as they are routed by it"
  }
  assert {
    condition     = alltrue([for c in newrelic_nrql_alert_condition.this : !strcontains(upper(c.nrql[0].query), " SINCE ") && !strcontains(upper(c.nrql[0].query), "TIMESERIES")])
    error_message = "alert condition queries can't have SINCE or TIMESERIES"
  }
  assert {
    condition     = alltrue([for k, c in newrelic_nrql_alert_condition.this : c.name == split("/", k)[1]])
    error_message = "each condition should have the Grafana rule's name, without its source"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubePodCrashLooping"].warning[0].threshold_duration == 900 && length(newrelic_nrql_alert_condition.this["nr-agent/KubePodCrashLooping"].critical) == 0
    error_message = "a warning rule's threshold should be a warning term with its for"
  }
  assert {
    condition     = startswith(newrelic_nrql_alert_condition.this["nr-agent/KubePodCrashLooping"].nrql[0].query, "FROM K8sContainerSample ")
    error_message = "the nr-agent conditions should query nri-kubernetes' events"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubePersistentVolumeFillingUp"].critical[0].operator == "below"
    error_message = "a critical rule's threshold should be a critical term"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubernetesMetricsMissing"].open_violation_on_expiration && !newrelic_nrql_alert_condition.this["nr-agent/KubernetesMetricsMissing"].close_violations_on_expiration
    error_message = "KubernetesMetricsMissing should open an incident on loss of signal"
  }
  # The conditions without a Grafana rule: the node's disk, which on kind also holds the PVCs, and logs that stop
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubeNodeDiskFillingUp"].critical[0].operator == "above" && newrelic_nrql_alert_condition.this["nr-agent/KubeNodeDiskFillingUp"].critical[0].threshold == 85 && newrelic_nrql_alert_condition.this["nr-agent/KubeNodeDiskFillingUp"].critical[0].threshold_duration == 300
    error_message = "KubeNodeDiskFillingUp should be critical above 85% for 5 minutes by default"
  }
  assert {
    condition     = strcontains(newrelic_nrql_alert_condition.this["nr-agent/KubeNodeDiskFillingUp"].nrql[0].query, "FROM K8sNodeSample SELECT max(fsCapacityUtilization) FACET clusterName, nodeName") && local.conditions["nr-agent/KubeNodeDiskFillingUp"].policy == "kubernetes"
    error_message = "KubeNodeDiskFillingUp should be on K8sNodeSample's fsCapacityUtilization, faceted by node, in the kubernetes policy"
  }
  assert {
    condition     = local.conditions["nr-agent/KubernetesLogsMissing"].policy == "logs" && startswith(newrelic_nrql_alert_condition.this["nr-agent/KubernetesLogsMissing"].nrql[0].query, "FROM Log ")
    error_message = "KubernetesLogsMissing should be on Log, in the logs policy, so it is routed by cluster_name"
  }
  assert {
    condition = (
      newrelic_nrql_alert_condition.this["nr-agent/KubernetesLogsMissing"].open_violation_on_expiration
      && !newrelic_nrql_alert_condition.this["nr-agent/KubernetesLogsMissing"].close_violations_on_expiration
      && newrelic_nrql_alert_condition.this["nr-agent/KubernetesLogsMissing"].expiration_duration == 900
      && newrelic_nrql_alert_condition.this["nr-agent/KubernetesLogsMissing"].critical[0].operator == "below"
      && newrelic_nrql_alert_condition.this["nr-agent/KubernetesLogsMissing"].critical[0].threshold_duration == 900
    )
    error_message = "KubernetesLogsMissing should open an incident when a cluster's logs stop for 15 minutes"
  }
  assert {
    condition     = local.conditions["nr-agent/KubernetesMetricsAbsent"].policy == "platform"
    error_message = "KubernetesMetricsAbsent should be in the platform policy"
  }
  assert {
    condition     = !newrelic_nrql_alert_condition.this["nr-agent/KubeJobFailed"].open_violation_on_expiration && newrelic_nrql_alert_condition.this["nr-agent/KubeJobFailed"].close_violations_on_expiration
    error_message = "the other conditions should close their incidents when their facet stops reporting"
  }
  # nri-kubernetes' utilizations are percentages, the otel collectors' ratios
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubeContainerCPUHigh"].warning[0].threshold == 75
    error_message = "nr-agent's KubeContainerCPUHigh threshold should be the grafana chart's default, 75%"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubeJobFailed"].runbook_url == "https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubejobfailed"
    error_message = "a condition without a runbook should use the kubernetes-mixin's"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubePodLogErrors"].aggregation_window == 300 && newrelic_nrql_alert_condition.this["nr-agent/KubePodLogErrors"].warning[0].threshold == 10 && newrelic_nrql_alert_condition.this["nr-agent/KubePodLogWarnings"].warning[0].threshold_duration == 900
    error_message = "the log conditions should have the grafana chart's alerting.rules.logs defaults"
  }
  assert {
    condition     = alltrue([for n in ["FluxReconciliationFailure", "FluxReconciliationStuck", "ExternalSecretNotReady"] : strcontains(newrelic_nrql_alert_condition.this["nr-agent/${n}"].nrql[0].query, "FACET clusterName, customresource_kind, exported_namespace, name")])
    error_message = "the Flux and ExternalSecret conditions should facet by the object"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/FluxReconciliationStuck"].warning[0].threshold_duration == 1800 && newrelic_nrql_alert_condition.this["nr-agent/ExternalSecretNotReady"].warning[0].threshold_duration == 900
    error_message = "the Flux and ExternalSecret conditions should have the Grafana rules' for"
  }
  assert {
    condition     = strcontains(newrelic_nrql_alert_condition.this["apm/ApmErrorRateHigh"].nrql[0].query, "appName IN ('voters-api', 'sim-api')") && newrelic_nrql_alert_condition.this["apm/ApmErrorRateHigh"].warning[0].threshold == 5
    error_message = "the APM conditions should be on the voters apps"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["apm/ApmThroughputLow"].open_violation_on_expiration && newrelic_nrql_alert_condition.this["apm/ApmThroughputLow"].expiration_duration == 600
    error_message = "ApmThroughputLow should open an incident when an app's transactions stop"
  }
}

run "otel" {
  variables {
    sources = ["otel"]
  }
  assert {
    condition     = length(newrelic_nrql_alert_condition.this) == 23 && alltrue([for k in keys(newrelic_nrql_alert_condition.this) : startswith(k, "otel/") || startswith(k, "apm/")])
    error_message = "otel should make the 20 otel and 3 APM conditions"
  }
  assert {
    condition     = toset(keys(newrelic_alert_policy.this)) == toset(["otel-kubernetes", "otel-platform", "apm"])
    error_message = "otel should make the otel and APM policies"
  }
  assert {
    condition     = newrelic_alert_policy.this["otel-kubernetes"].name == "Kubernetes (otel)"
    error_message = "the otel policies' names should say otel"
  }
  assert {
    condition     = toset(keys(newrelic_one_dashboard.this)) == toset(["otel-collectors", "voters-apm"])
    error_message = "otel should make the OpenTelemetry collectors dashboard, and not the Kubernetes one"
  }
  assert {
    condition     = [for p in newrelic_one_dashboard.this["otel-collectors"].page : p.name] == ["Overview", "Exporters", "Receivers"]
    error_message = "the collectors dashboard's pages should be in order"
  }
  assert {
    condition = alltrue([
      for k, c in newrelic_nrql_alert_condition.this : strcontains(c.nrql[0].query, "FACET k8s.cluster.name") if startswith(k, "otel/") && k != "otel/KubernetesMetricsAbsent"
    ])
    error_message = "every otel condition but KubernetesMetricsAbsent should facet by k8s.cluster.name first"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["otel/KubeContainerCPUHigh"].warning[0].threshold == 0.75
    error_message = "otel's KubeContainerCPUHigh threshold should be the ratio, 0.75"
  }
  assert {
    condition     = strcontains(newrelic_nrql_alert_condition.this["otel/KubePodLogErrors"].nrql[0].query, "severity.text")
    error_message = "the otel log conditions should use the OTLP severity"
  }
}

run "both_sources_and_synthetic" {
  variables {
    sources   = ["nr-agent", "otel"]
    synthetic = true
    apm       = { enabled = false }
  }
  assert {
    condition     = length(newrelic_nrql_alert_condition.this) == 47
    error_message = "both sources and synthetic should make the 25 nr-agent, 20 otel and 2 synthetic conditions"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubePodCrashLooping"].name == newrelic_nrql_alert_condition.this["otel/KubePodCrashLooping"].name
    error_message = "both sources' conditions should have the Grafana rule's name"
  }
  assert {
    condition     = local.conditions["nr-agent/KubePodCrashLooping"].policy == "kubernetes" && local.conditions["otel/KubePodCrashLooping"].policy == "otel-kubernetes" && newrelic_alert_policy.this["otel-kubernetes"].name != newrelic_alert_policy.this["kubernetes"].name
    error_message = "each source's conditions should be in policies of their own"
  }
  assert {
    condition     = toset(keys(newrelic_one_dashboard.this)) == toset(["kubernetes", "otel-collectors", "synthetic-probes"])
    error_message = "both sources and synthetic should make their dashboards, and apm.enabled = false no APM one"
  }
  assert {
    condition     = toset(keys(newrelic_alert_policy.this)) == toset(["kubernetes", "platform", "logs", "otel-kubernetes", "otel-platform", "synthetic"])
    error_message = "both sources and synthetic should make their policies"
  }
}

run "thresholds_and_disabled" {
  variables {
    alerts = {
      disabled = ["KubeJobFailed"]
      resources = {
        containerCPU = { percent = 90, duration = 300 }
        nodeDisk     = { percent = 75, duration = 600 }
      }
      logs = { errors = { count = 3, window = 600, duration = 1200 } }
    }
    apm = { apps = ["voters-api"], responseTime = { seconds = 1 } }
  }
  assert {
    condition     = length(newrelic_nrql_alert_condition.this) == 27 && !contains(keys(newrelic_nrql_alert_condition.this), "nr-agent/KubeJobFailed")
    error_message = "disabled should leave conditions out"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubeContainerCPUHigh"].warning[0].threshold == 90 && newrelic_nrql_alert_condition.this["nr-agent/KubeContainerCPUHigh"].warning[0].threshold_duration == 300
    error_message = "containerCPU's percent and for should set the threshold"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubeContainerMemoryHigh"].warning[0].threshold == 70
    error_message = "the other thresholds keep their defaults"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubeNodeDiskFillingUp"].critical[0].threshold == 75 && newrelic_nrql_alert_condition.this["nr-agent/KubeNodeDiskFillingUp"].critical[0].threshold_duration == 600
    error_message = "nodeDisk's percent and duration should set KubeNodeDiskFillingUp's threshold"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/KubePodLogErrors"].aggregation_window == 600 && newrelic_nrql_alert_condition.this["nr-agent/KubePodLogErrors"].warning[0].threshold == 3 && newrelic_nrql_alert_condition.this["nr-agent/KubePodLogErrors"].warning[0].threshold_duration == 1200
    error_message = "alerts.logs should set the log conditions' window, count and duration"
  }
  assert {
    condition     = strcontains(newrelic_nrql_alert_condition.this["apm/ApmResponseTimeHigh"].nrql[0].query, "appName IN ('voters-api')") && newrelic_nrql_alert_condition.this["apm/ApmResponseTimeHigh"].warning[0].threshold == 1
    error_message = "apm should set the apps and thresholds"
  }
}

run "alerts_and_dashboards_off" {
  variables {
    alerts             = { enabled = false }
    dashboards_enabled = false
  }
  assert {
    condition     = length(newrelic_nrql_alert_condition.this) == 0 && length(newrelic_alert_policy.this) == 0 && length(newrelic_one_dashboard.this) == 0
    error_message = "enabled = false should make nothing"
  }
}

run "github" {
  variables {
    sources      = ["nr-agent", "otel"]
    name_prefix  = "voters "
    github_token = "github_pat_TEST"
    github = {
      enabled = true
      repositories = [
        { name = "aws-eks-voters", repository = "pc-dae-gitops/aws-eks-voters", clusters = ["voters"] },
        { name = "prod-env", repository = "pc-dae-gitops/prod-env", clusters = ["prod-1", "prod-2"] },
      ]
      default = "aws-eks-voters"
    }
  }
  assert {
    condition     = toset(keys(newrelic_workflow.github)) == toset(["aws-eks-voters/nr-agent", "aws-eks-voters/logs", "aws-eks-voters/otel", "prod-env/nr-agent", "prod-env/logs", "prod-env/otel"])
    error_message = "each repository should have a workflow for each route"
  }
  assert {
    condition     = one([for p in newrelic_notification_destination.github["prod-env"].property : p.value if p.key == "url"]) == "https://api.github.com/repos/pc-dae-gitops/prod-env/dispatches"
    error_message = "the destination should post to the repository's dispatches"
  }
  assert {
    condition     = newrelic_notification_destination.github["prod-env"].auth_token[0].prefix == "Bearer"
    error_message = "the destination should send the token as a bearer token"
  }
  assert {
    condition = alltrue([
      for p in newrelic_notification_channel.github["prod-env"].property :
      strcontains(p.value, "\"event_type\": \"grafana-alert\"") && strcontains(p.value, "\"receiver\": \"github-prod-env\"") if p.key == "payload"
    ])
    error_message = "the channel's payload should have the event type and receiver"
  }
  assert {
    condition = one([
      for p in flatten([for f in newrelic_workflow.github["prod-env/nr-agent"].issues_filter : f.predicate]) : p if p.attribute == "accumulations.tag.clusterName"
    ]).operator == "EXACTLY_MATCHES"
    error_message = "an entry's nr-agent workflow should match its clusters' clusterName"
  }
  assert {
    condition = one([
      for p in flatten([for f in newrelic_workflow.github["prod-env/logs"].issues_filter : f.predicate]) : p.values if p.attribute == "accumulations.tag.cluster_name"
    ]) == tolist(["prod-1", "prod-2"])
    error_message = "an entry's logs workflow should match its clusters' cluster_name"
  }
  assert {
    condition = one([
      for p in flatten([for f in newrelic_workflow.github["prod-env/otel"].issues_filter : f.predicate]) : p if p.attribute == "accumulations.tag.k8s.cluster.name"
    ]).operator == "EXACTLY_MATCHES"
    error_message = "an entry's otel workflow should match its clusters' k8s.cluster.name"
  }
  assert {
    condition = toset(one([
      for p in flatten([for f in newrelic_workflow.github["prod-env/nr-agent"].issues_filter : f.predicate]) : p.values if p.attribute == "labels.policyIds"
    ])) == toset([newrelic_alert_policy.this["kubernetes"].id, newrelic_alert_policy.this["platform"].id, newrelic_alert_policy.this["apm"].id]) && toset(local.routes["nr-agent"].policies) == toset(["kubernetes", "platform", "apm"]) && local.routes["logs"].policies == ["logs"]
    error_message = "the nr-agent route should get the kubernetes, platform and apm policies' issues, and the logs route the logs policy's"
  }
  assert {
    condition     = alltrue(flatten([for r in ["nr-agent", "logs", "otel"] : [for d in newrelic_workflow.github["prod-env/${r}"].destination : d.channel_id == newrelic_notification_channel.github["prod-env"].id]]))
    error_message = "an entry's workflows should share its channel"
  }
  assert {
    condition = one([
      for p in flatten([for f in newrelic_workflow.github["aws-eks-voters/otel"].issues_filter : f.predicate]) : p if p.attribute == "accumulations.tag.k8s.cluster.name"
      ]).operator == "DOES_NOT_EXACTLY_MATCH" && toset(one([
        for p in flatten([for f in newrelic_workflow.github["aws-eks-voters/otel"].issues_filter : f.predicate]) : p.values if p.attribute == "accumulations.tag.k8s.cluster.name"
    ])) == toset(["prod-1", "prod-2"])
    error_message = "the default's workflow should get every cluster the other entries don't route"
  }
  assert {
    condition     = alltrue([for d in newrelic_workflow.github["prod-env/otel"].destination : toset(d.notification_triggers) == toset(["ACTIVATED", "CLOSED"])])
    error_message = "the workflows should notify when an issue opens and closes"
  }
  assert {
    condition     = newrelic_alert_policy.this["kubernetes"].name == "voters Kubernetes" && newrelic_workflow.github["prod-env/logs"].name == "voters github-prod-env-logs"
    error_message = "name_prefix should prefix the names"
  }
}

# The token alone turns it on
run "github_default_only" {
  variables {
    github_token = "github_pat_TEST"
    github = {
      repositories = [{ name = "aws-eks-voters", repository = "pc-dae-gitops/aws-eks-voters" }]
      default      = "aws-eks-voters"
    }
  }
  assert {
    condition     = alltrue([for w in newrelic_workflow.github : length([for p in flatten([for f in w.issues_filter : f.predicate]) : p if startswith(p.attribute, "accumulations.tag.")]) == 0])
    error_message = "a lone default entry should get every issue"
  }
}

run "github_without_token" {
  command = plan
  variables {
    github = {
      enabled      = true
      repositories = [{ name = "aws-eks-voters", repository = "pc-dae-gitops/aws-eks-voters" }]
      default      = "aws-eks-voters"
    }
  }
  expect_failures = [terraform_data.github_settings]
}

run "github_bad_default" {
  command = plan
  variables {
    github_token = "github_pat_TEST"
    github = {
      enabled      = true
      repositories = [{ name = "aws-eks-voters", repository = "pc-dae-gitops/aws-eks-voters" }]
      default      = "other"
    }
  }
  expect_failures = [terraform_data.github_settings]
}

run "github_bad_repository" {
  command = plan
  variables {
    github = {
      repositories = [{ name = "x", repository = "not-a-repository" }]
    }
  }
  expect_failures = [var.github]
}

run "bad_percent" {
  command = plan
  variables {
    alerts = { resources = { nodeCPU = { percent = 0 }, nodeDisk = { percent = 101 } } }
  }
  expect_failures = [var.alerts]
}

run "bad_for" {
  command = plan
  variables {
    alerts = { resources = { nodeMemory = { duration = 90 } } }
  }
  expect_failures = [var.alerts]
}

run "bad_source" {
  command = plan
  variables {
    sources = ["prometheus"]
  }
  expect_failures = [var.sources]
}

run "bad_log_window" {
  command = plan
  variables {
    alerts = { logs = { warnings = { window = 300, duration = 400 } } }
  }
  expect_failures = [var.alerts]
}

# The apps' log conditions, as newrelic/flux/terraform.yaml sets them for the Claude orchestrator
run "app_logs" {
  variables {
    sources = ["nr-agent", "otel"]
    alerts = { appLogs = [
      { name = "ClaudeOrchestrator", namespace = "claude-orchestrator", runbook = "https://example.com/runbook" },
      { name = "Other", namespace = "other" },
    ] }
  }
  assert {
    condition = toset([for k in keys(newrelic_nrql_alert_condition.this) : k if strcontains(k, "ClaudeOrchestrator") || strcontains(k, "/Other")]) == toset([
      "nr-agent/ClaudeOrchestratorErrors", "nr-agent/ClaudeOrchestratorTracebacks", "nr-agent/OtherErrors", "nr-agent/OtherTracebacks",
      "otel/ClaudeOrchestratorErrors", "otel/ClaudeOrchestratorTracebacks", "otel/OtherErrors", "otel/OtherTracebacks",
    ])
    error_message = "each app should have an Errors and a Tracebacks condition for each source"
  }
  assert {
    condition     = length([for k in keys(newrelic_nrql_alert_condition.this) : k if startswith(k, "nr-agent/")]) == 29
    error_message = "the apps' conditions should be added to the 25 nr-agent conditions"
  }
  assert {
    condition = (
      newrelic_nrql_alert_condition.this["nr-agent/ClaudeOrchestratorErrors"].nrql[0].query == "FROM Log SELECT count(*) WHERE namespace_name = 'claude-orchestrator' AND (upper(level) IN ('ERROR', 'CRITICAL') OR message RLIKE r'\\S+ \\S+ (ERROR|CRITICAL) .*' OR message RLIKE r'(?s)\\{.*\"level\":\\s*\"(ERROR|CRITICAL)\".*') FACET cluster_name, namespace_name, pod_name, container_name"
      && newrelic_nrql_alert_condition.this["nr-agent/ClaudeOrchestratorTracebacks"].nrql[0].query == "FROM Log SELECT count(*) WHERE namespace_name = 'claude-orchestrator' AND (exception IS NOT NULL OR message LIKE 'Traceback (most recent call last)%' OR message RLIKE r'(?s)\\{.*\"exception\":\\s*\".*') FACET cluster_name, namespace_name, pod_name, container_name"
    )
    error_message = "the nr-agent app conditions should match the app's namespace's ERROR and CRITICAL lines, and its tracebacks, in JSON and text"
  }
  assert {
    condition = (
      strcontains(newrelic_nrql_alert_condition.this["otel/ClaudeOrchestratorErrors"].nrql[0].query, "WHERE k8s.namespace.name = 'claude-orchestrator' AND (upper(severity.text) IN ('ERROR', 'CRITICAL')")
      && endswith(newrelic_nrql_alert_condition.this["otel/ClaudeOrchestratorTracebacks"].nrql[0].query, "FACET k8s.cluster.name, k8s.namespace.name, k8s.pod.name, k8s.container.name")
    )
    error_message = "the otel app conditions should use the OTLP attributes"
  }
  assert {
    condition     = local.conditions["nr-agent/ClaudeOrchestratorErrors"].policy == "logs" && local.conditions["otel/ClaudeOrchestratorErrors"].policy == "otel-kubernetes"
    error_message = "the app conditions should be in their source's log policy, so they are routed by its cluster attribute"
  }
  assert {
    condition = alltrue([for k in ["nr-agent/ClaudeOrchestratorErrors", "nr-agent/ClaudeOrchestratorTracebacks", "otel/OtherTracebacks"] : (
      newrelic_nrql_alert_condition.this[k].aggregation_window == 300
      && newrelic_nrql_alert_condition.this[k].warning[0].operator == "above"
      && newrelic_nrql_alert_condition.this[k].warning[0].threshold == 0
      && newrelic_nrql_alert_condition.this[k].warning[0].threshold_duration == 300
      && newrelic_nrql_alert_condition.this[k].warning[0].threshold_occurrences == "at_least_once"
      && length(newrelic_nrql_alert_condition.this[k].critical) == 0
      && newrelic_nrql_alert_condition.this[k].close_violations_on_expiration
    )])
    error_message = "the app conditions should be warnings on one line in a 5 minute window"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/ClaudeOrchestratorErrors"].runbook_url == "https://example.com/runbook" && newrelic_nrql_alert_condition.this["nr-agent/OtherErrors"].runbook_url == "https://github.com/pc-dae/observability/blob/main/newrelic/terraform/README.md#app-log-conditions"
    error_message = "the app conditions should use the app's runbook, or the README's App log conditions"
  }
  # RLIKE matches the whole line, so the patterns are anchored here. The text lines are Python logging's default
  # asctime, as the orchestrator logs before image 0.20.0, the JSON ones its LOG_FORMAT=json
  assert {
    condition = alltrue([for l in [
      "2026-12-31 17:35:45,971 ERROR claude_orchestrator: poll failed",
      "2026-12-31 17:35:45,971 CRITICAL claude_orchestrator.merge: gave up",
      ] : can(regex("^(?:${local.app_log_patterns.text_error})$", l))]) && !anytrue([for l in [
      "2026-12-31 17:35:45,971 INFO claude_orchestrator: no ERROR here",
      "2026-12-31 17:35:45,971 WARNING claude_orchestrator: retrying",
      "ERROR at the start",
    ] : can(regex("^(?:${local.app_log_patterns.text_error})$", l))])
    error_message = "the text error pattern should match Python logging's ERROR and CRITICAL lines, and no others"
  }
  assert {
    condition = (
      can(regex("^(?:${local.app_log_patterns.json_error})$", "{\"time\": \"2027-01-01T10:00:00Z\", \"level\": \"ERROR\", \"event\": \"poll_exception\", \"message\": \"poll failed\"}"))
      && !can(regex("^(?:${local.app_log_patterns.json_error})$", "{\"level\": \"WARNING\", \"message\": \"an ERROR retried\"}"))
      && can(regex("^(?:${local.app_log_patterns.json_exception})$", "{\"level\": \"ERROR\", \"exception\": \"Traceback (most recent call last):\\n  File x\"}"))
      && !can(regex("^(?:${local.app_log_patterns.json_exception})$", "{\"level\": \"ERROR\", \"exception\": null}"))
    )
    error_message = "the JSON patterns should match a line whose level is ERROR, or that has an exception"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["nr-agent/ClaudeOrchestratorErrors"].title_template == "ClaudeOrchestrator logged an error."
    error_message = "the app conditions' issue titles should name the app"
  }
}

run "app_logs_disabled" {
  variables {
    alerts = { appLogs = [{ name = "ClaudeOrchestrator", namespace = "claude-orchestrator" }], disabled = ["ClaudeOrchestratorTracebacks"] }
  }
  assert {
    condition     = contains(keys(newrelic_nrql_alert_condition.this), "nr-agent/ClaudeOrchestratorErrors") && !contains(keys(newrelic_nrql_alert_condition.this), "nr-agent/ClaudeOrchestratorTracebacks")
    error_message = "alerts.disabled should leave out an app's condition"
  }
}

run "app_logs_collides_with_built_in" {
  command = plan
  variables {
    alerts = { appLogs = [{ name = "KubePodLog", namespace = "a" }] }
  }
  expect_failures = [terraform_data.app_logs]
}

run "bad_app_logs_name" {
  command = plan
  variables {
    alerts = { appLogs = [{ name = "claude orchestrator", namespace = "claude-orchestrator" }] }
  }
  expect_failures = [var.alerts]
}

run "bad_app_logs_namespace" {
  command = plan
  variables {
    alerts = { appLogs = [{ name = "ClaudeOrchestrator", namespace = "x' OR 1=1" }] }
  }
  expect_failures = [var.alerts]
}

run "duplicate_app_logs" {
  command = plan
  variables {
    alerts = { appLogs = [{ name = "App", namespace = "a" }, { name = "App", namespace = "b" }] }
  }
  expect_failures = [var.alerts]
}

run "bad_apm_duration" {
  command = plan
  variables {
    apm = { errorRate = { duration = 90 } }
  }
  expect_failures = [var.apm]
}

run "bad_region" {
  command = plan
  variables {
    region = "APAC"
  }
  expect_failures = [var.region]
}

run "github_off_without_token" {
  variables {
    github = {
      repositories = [{ name = "aws-eks-voters", repository = "pc-dae-gitops/aws-eks-voters" }]
      default      = "aws-eks-voters"
    }
  }
  assert {
    condition     = length(newrelic_workflow.github) == 0
    error_message = "without github_token, github should be off"
  }
}
