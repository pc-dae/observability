variable "account_id" {
  description = "The New Relic account the dashboards and alerts are created in, the one nr-agent and the otel gateway send to"
  type        = number
}

variable "api_key" {
  description = "A New Relic User API key, NRAK-..., of a user who can manage dashboards, alerts and workflows"
  type        = string
  sensitive   = true
}

variable "region" {
  description = "The account's New Relic region, EU or US"
  type        = string
  default     = "EU"
  validation {
    condition     = contains(["EU", "US"], var.region)
    error_message = "region must be EU or US."
  }
}

variable "name_prefix" {
  description = "Prefix for the dashboards', alert policies' and workflows' names, e.g. to tell apart two sets in one account"
  type        = string
  default     = ""
}

variable "sources" {
  description = <<-EOT
    The Kubernetes data in the account, which decides the alert conditions and dashboards: nr-agent, the New Relic
    Kubernetes agent, the newrelic/nr-agent chart, and otel, the otel collectors with the otel gateway's newrelic target.
    Both makes each source's conditions, in policies of their own, so each problem opens an issue from each
  EOT
  type        = list(string)
  default     = ["nr-agent"]
  validation {
    condition     = alltrue([for s in var.sources : contains(["nr-agent", "otel"], s)])
    error_message = "sources may only contain nr-agent and otel."
  }
}

variable "synthetic" {
  description = "Create the synthetic prober's conditions and Synthetic probes dashboard, which need the prober and the otel gateways"
  type        = bool
  default     = false
}

variable "dashboards_enabled" {
  description = "Create the dashboards: Kubernetes for nr-agent, OpenTelemetry collectors for otel, Voters APM for apm and Synthetic probes for synthetic"
  type        = bool
  default     = true
}

variable "apm" {
  description = <<-EOT
    The APM conditions and dashboard for apps, the New Relic Java agent's NEW_RELIC_APP_NAMEs, the voters apps by
    default: errorRate, the percentage of failed transactions, responseTime, the web transactions' 95th percentile in
    seconds, and throughput, the fewest transactions a minute, each with a duration in seconds, a multiple of 60
  EOT
  type = object({
    enabled      = optional(bool, true)
    apps         = optional(list(string), ["voters-api", "sim-api"])
    errorRate    = optional(object({ percent = optional(number, 5), duration = optional(number, 300) }), {})
    responseTime = optional(object({ seconds = optional(number, 2), duration = optional(number, 300) }), {})
    throughput   = optional(object({ perMinute = optional(number, 1), duration = optional(number, 600) }), {})
  })
  default = {}

  validation {
    condition = alltrue([
      for d in [var.apm.errorRate.duration, var.apm.responseTime.duration, var.apm.throughput.duration] : d >= 60 && d % 60 == 0
    ])
    error_message = "apm durations must be multiples of 60 seconds, the conditions' aggregation window."
  }
  validation {
    condition     = alltrue([for a in var.apm.apps : can(regex("^[^']+$", a))])
    error_message = "apm.apps names can't have single quotes."
  }
}

variable "alerts" {
  description = <<-EOT
    The alert conditions, the New Relic equivalents of the grafana chart's alerting.rules. disabled names conditions to
    leave out, e.g. ["KubeJobFailed"], from every source. resources are the CPU, memory and node disk thresholds, as the grafana
    chart's alerting.rules.resources, which has no nodeDisk: percent, a whole number from 1 to 100, and duration, how many seconds the usage
    must be above it. logs are the log conditions' thresholds, as alerting.rules.logs. appLogs are the apps, each a name and a
    namespace, that get their own log conditions, which fire on a single error or traceback
  EOT
  type = object({
    enabled        = optional(bool, true)
    disabled       = optional(list(string), [])
    runbookBaseUrl = optional(string, "https://runbooks.prometheus-operator.dev/runbooks/kubernetes")
    resources = optional(object({
      containerCPU    = optional(object({ percent = optional(number, 75), duration = optional(number, 60) }), {})
      containerMemory = optional(object({ percent = optional(number, 70), duration = optional(number, 60) }), {})
      nodeCPU         = optional(object({ percent = optional(number, 75), duration = optional(number, 60) }), {})
      nodeMemory      = optional(object({ percent = optional(number, 70), duration = optional(number, 60) }), {})
      # KubeNodeDiskFillingUp, which the grafana chart has no rule for
      nodeDisk = optional(object({ percent = optional(number, 85), duration = optional(number, 300) }), {})
    }), {})
    # KubePodLogErrors and KubePodLogWarnings: more than count lines in each window seconds, for duration seconds
    logs = optional(object({
      errors   = optional(object({ count = optional(number, 10), window = optional(number, 300), duration = optional(number, 300) }), {})
      warnings = optional(object({ count = optional(number, 100), window = optional(number, 300), duration = optional(number, 900) }), {})
    }), {})
    # An <name>Errors and a <name>Tracebacks condition on each app's namespace, which fire on one ERROR or CRITICAL
    # line, or one traceback, in 5 minutes, see README.md's App log conditions
    appLogs = optional(list(object({
      name      = string
      namespace = string
      runbook   = optional(string, "https://github.com/pc-dae/observability/blob/main/newrelic/terraform/README.md#app-log-conditions")
    })), [])
  })
  default = {}

  validation {
    condition = alltrue([
      for r in values(var.alerts.resources) : r.percent >= 1 && r.percent <= 100 && floor(r.percent) == r.percent
    ])
    error_message = "alerts.resources percent values must be whole numbers from 1 to 100."
  }
  validation {
    condition     = alltrue([for r in values(var.alerts.resources) : r.duration >= 60 && r.duration % 60 == 0])
    error_message = "alerts.resources duration values must be multiples of 60 seconds, the conditions' aggregation window."
  }
  validation {
    condition = alltrue([
      for l in values(var.alerts.logs) : l.window >= 60 && l.window % 60 == 0 && l.duration >= l.window && l.duration % l.window == 0 && l.count >= 0
    ])
    error_message = "alerts.logs windows must be multiples of 60 seconds, and durations multiples of their window."
  }
  validation {
    condition     = alltrue([for a in var.alerts.appLogs : can(regex("^[A-Z][A-Za-z0-9]*$", a.name)) && can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", a.namespace))])
    error_message = "alerts.appLogs names must be PascalCase letters and digits, e.g. ClaudeOrchestrator, and namespaces Kubernetes namespace names."
  }
  validation {
    condition     = length(distinct([for a in var.alerts.appLogs : a.name])) == length(var.alerts.appLogs)
    error_message = "alerts.appLogs names must be unique."
  }
}

variable "github" {
  description = <<-EOT
    Sends the alerts to GitHub as repository_dispatch events, as the grafana chart's alerting.github does, so the
    configuration repository's alerts workflow opens an issue for each. repositories are the configuration
    repositories, each with the clusters, the cluster names nr-agent and the otel collectors are given, whose alerts it gets. default names the repository
    that gets the alerts no entry's clusters match, including those without a cluster, e.g. KubernetesMetricsAbsent
  EOT
  type = object({
    # null, the default, turns it on when github_token is set
    enabled = optional(bool)
    apiUrl  = optional(string, "https://api.github.com")
    # The event type the alerts workflow accepts, see pc-dae-gitops/mac-k8s's alerts workflow
    eventType = optional(string, "grafana-alert")
    repositories = optional(list(object({
      name       = string
      repository = string
      clusters   = optional(list(string), [])
    })), [])
    default = optional(string, "")
  })
  default = {}

  validation {
    condition     = length(distinct([for r in var.github.repositories : r.name])) == length(var.github.repositories)
    error_message = "github.repositories names must be unique."
  }
  validation {
    condition     = alltrue([for r in var.github.repositories : can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", r.repository))])
    error_message = "github.repositories repository values must be <owner>/<repo>."
  }
}

variable "github_token" {
  description = <<-EOT
    A token with Contents read and write on github.repositories' repositories, for repository_dispatch. New Relic keeps
    it, so it must be long lived, e.g. a fine-grained personal access token: it can't use the GitHub App's hourly
    installation tokens as Grafana does
  EOT
  type        = string
  default     = ""
  sensitive   = true
}
