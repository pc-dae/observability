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
    condition     = length(newrelic_nrql_alert_condition.this) == 20
    error_message = "the defaults should make the 18 Kubernetes and 2 synthetic probe conditions"
  }
  assert {
    condition     = toset(keys(newrelic_alert_policy.this)) == toset(["kubernetes", "platform", "synthetic"])
    error_message = "the defaults should make the kubernetes, platform and synthetic policies"
  }
  assert {
    condition     = toset(keys(newrelic_one_dashboard.this)) == toset(["otel-collectors", "synthetic-probes"])
    error_message = "the defaults should make both dashboards"
  }
  assert {
    condition     = [for p in newrelic_one_dashboard.this["otel-collectors"].page : p.name] == ["Overview", "Exporters", "Receivers"]
    error_message = "the collectors dashboard's pages should be in order"
  }
  assert {
    condition     = length(newrelic_workflow.github) == 0 && length(newrelic_notification_destination.github) == 0
    error_message = "github is off by default"
  }
  # Every condition is faceted by cluster, so its alerts can be routed, except KubernetesMetricsAbsent's, which is
  # about all clusters
  assert {
    condition = alltrue([
      for k, c in newrelic_nrql_alert_condition.this : strcontains(c.nrql[0].query, "FACET k8s.cluster.name") if k != "KubernetesMetricsAbsent"
    ])
    error_message = "every condition but KubernetesMetricsAbsent should facet by k8s.cluster.name first"
  }
  assert {
    condition     = alltrue([for c in newrelic_nrql_alert_condition.this : !strcontains(upper(c.nrql[0].query), " SINCE ") && !strcontains(upper(c.nrql[0].query), "TIMESERIES")])
    error_message = "alert condition queries can't have SINCE or TIMESERIES"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["KubePodCrashLooping"].warning[0].threshold_duration == 900 && length(newrelic_nrql_alert_condition.this["KubePodCrashLooping"].critical) == 0
    error_message = "a warning rule's threshold should be a warning term with its for"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["KubePersistentVolumeFillingUp"].critical[0].operator == "below"
    error_message = "a critical rule's threshold should be a critical term"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["KubernetesMetricsMissing"].open_violation_on_expiration && !newrelic_nrql_alert_condition.this["KubernetesMetricsMissing"].close_violations_on_expiration
    error_message = "KubernetesMetricsMissing should open an incident on loss of signal"
  }
  assert {
    condition     = !newrelic_nrql_alert_condition.this["KubeJobFailed"].open_violation_on_expiration && newrelic_nrql_alert_condition.this["KubeJobFailed"].close_violations_on_expiration
    error_message = "the other conditions should close their incidents when their facet stops reporting"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["KubeContainerCPUHigh"].warning[0].threshold == 0.75
    error_message = "KubeContainerCPUHigh's threshold should be the grafana chart's default, 75%"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["KubeJobFailed"].runbook_url == "https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubejobfailed"
    error_message = "a condition without a runbook should use the kubernetes-mixin's"
  }
}

run "thresholds_and_disabled" {
  variables {
    alerts = {
      disabled  = ["KubeJobFailed"]
      synthetic = false
      resources = {
        containerCPU = { percent = 90, duration = 300 }
      }
    }
  }
  assert {
    condition     = length(newrelic_nrql_alert_condition.this) == 17 && !contains(keys(newrelic_nrql_alert_condition.this), "KubeJobFailed")
    error_message = "disabled and synthetic = false should leave conditions out"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["KubeContainerCPUHigh"].warning[0].threshold == 0.9 && newrelic_nrql_alert_condition.this["KubeContainerCPUHigh"].warning[0].threshold_duration == 300
    error_message = "containerCPU's percent and for should set the threshold"
  }
  assert {
    condition     = newrelic_nrql_alert_condition.this["KubeContainerMemoryHigh"].warning[0].threshold == 0.7
    error_message = "the other thresholds keep their defaults"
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
    condition     = toset(keys(newrelic_workflow.github)) == toset(["aws-eks-voters", "prod-env"])
    error_message = "each repository should have a workflow"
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
      for p in flatten([for f in newrelic_workflow.github["prod-env"].issues_filter : f.predicate]) : p if p.attribute == "accumulations.tag.k8s.cluster.name"
    ]).operator == "EXACTLY_MATCHES"
    error_message = "an entry's workflow should match its clusters"
  }
  assert {
    condition = one([
      for p in flatten([for f in newrelic_workflow.github["aws-eks-voters"].issues_filter : f.predicate]) : p if p.attribute == "accumulations.tag.k8s.cluster.name"
      ]).operator == "DOES_NOT_EXACTLY_MATCH" && toset(one([
        for p in flatten([for f in newrelic_workflow.github["aws-eks-voters"].issues_filter : f.predicate]) : p.values if p.attribute == "accumulations.tag.k8s.cluster.name"
    ])) == toset(["prod-1", "prod-2"])
    error_message = "the default's workflow should get every cluster the other entries don't route"
  }
  assert {
    condition     = alltrue([for d in newrelic_workflow.github["prod-env"].destination : toset(d.notification_triggers) == toset(["ACTIVATED", "CLOSED"])])
    error_message = "the workflows should notify when an issue opens and closes"
  }
  assert {
    condition     = newrelic_alert_policy.this["kubernetes"].name == "voters Kubernetes"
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
    condition     = length([for p in flatten([for f in newrelic_workflow.github["aws-eks-voters"].issues_filter : f.predicate]) : p if p.attribute == "accumulations.tag.k8s.cluster.name"]) == 0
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
    alerts = { resources = { nodeCPU = { percent = 0 } } }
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
