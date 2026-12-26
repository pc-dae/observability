variable "account_id" {
  description = "The New Relic account the dashboards and alerts are created in, the one the otel gateway sends to"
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

variable "dashboards_enabled" {
  description = "Create the OpenTelemetry collectors and synthetic probes dashboards"
  type        = bool
  default     = true
}

variable "alerts" {
  description = <<-EOT
    The alert conditions, the New Relic equivalents of the grafana chart's alerting.rules. disabled names conditions to
    leave out, e.g. ["KubeJobFailed"]. resources are the CPU and memory thresholds, as the grafana chart's
    alerting.rules.resources: percent, a whole number from 1 to 100, and duration, how many seconds the usage must be above it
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
    }), {})
    synthetic = optional(bool, true)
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
}

variable "github" {
  description = <<-EOT
    Sends the alerts to GitHub as repository_dispatch events, as the grafana chart's alerting.github does, so the
    configuration repository's alerts workflow opens an issue for each. repositories are the configuration
    repositories, each with the clusters, k8s.cluster.name values, whose alerts it gets. default names the repository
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
