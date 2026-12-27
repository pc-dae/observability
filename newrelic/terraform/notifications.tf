# Sends the alert policies' issues to GitHub as repository_dispatch events, as the grafana chart's alerting.github
# contact points do, see grafana/README.md#alerts-to-github. Each github.repositories entry has a webhook destination,
# posting to <apiUrl>/repos/<repository>/dispatches with the token, a channel with the payload, and a workflow, which
# sends it the issues whose k8s.cluster.name is one of the entry's clusters. The default entry's workflow also gets the
# issues no entry's clusters match, and those without a cluster, e.g. the platform policy's. New Relic workflows can't
# match a regular expression, so there is no clusterRegex.
#
# The payload is the shape pc-dae-gitops/mac-k8s's alert_issues.py reads from Grafana, Alertmanager's webhook fields:
# client_payload's alerts, each with a status, a fingerprint, the issue's ID, which finds its GitHub issue again, labels
# and annotations. Its source is newrelic, so the issues say so. New Relic sends one notification per issue and event,
# each with one alert, when the issue is activated and when it closes, the resolved alert, which closes the GitHub issue.
locals {
  # Whether the token is set isn't a secret, so it can decide which resources there are
  github_enabled      = coalesce(var.github.enabled, nonsensitive(var.github_token != ""))
  github_repositories = local.github_enabled ? { for r in var.github.repositories : r.name => r } : {}

  # The clusters some entry routes, which the default entry's catch-all leaves out
  routed_clusters = distinct(flatten([for r in var.github.repositories : r.clusters]))

  # The payload template, Handlebars, which New Relic renders, see templates/github-payload.hbs
  github_payload = file("${path.module}/templates/github-payload.hbs")
}

# Checks github's settings when it is on
resource "terraform_data" "github_settings" {
  count = local.github_enabled ? 1 : 0

  lifecycle {
    precondition {
      condition     = length(var.github.repositories) > 0
      error_message = "github.repositories must have at least one entry when GitHub notifications are on."
    }
    precondition {
      condition     = contains([for r in var.github.repositories : r.name], var.github.default)
      error_message = "github.default must be one of github.repositories' names."
    }
    precondition {
      condition     = var.github_token != ""
      error_message = "github_token must be set when github.enabled is true."
    }
  }
}

resource "newrelic_notification_destination" "github" {
  for_each = local.github_repositories

  name = "${var.name_prefix}github-${each.key}"
  type = "WEBHOOK"

  property {
    key   = "url"
    value = "${trimsuffix(var.github.apiUrl, "/")}/repos/${each.value.repository}/dispatches"
  }

  auth_token {
    prefix = "Bearer"
    token  = var.github_token
  }

  depends_on = [terraform_data.github_settings]
}

resource "newrelic_notification_channel" "github" {
  for_each = local.github_repositories

  name           = "${var.name_prefix}github-${each.key}"
  type           = "WEBHOOK"
  product        = "IINT"
  destination_id = newrelic_notification_destination.github[each.key].id

  property {
    key   = "headers"
    value = jsonencode({ Accept = "application/vnd.github+json", "X-GitHub-Api-Version" = "2022-11-28" })
  }

  # eventType and receiver are filled in here, the rest by New Relic
  property {
    key   = "payload"
    label = "Payload Template"
    value = replace(replace(local.github_payload, "{{json eventType}}", jsonencode(var.github.eventType)), "{{json receiver}}", jsonencode("github-${each.key}"))
  }
}

resource "newrelic_workflow" "github" {
  for_each = local.github_repositories

  name                  = "${var.name_prefix}github-${each.key}"
  muting_rules_handling = "DONT_NOTIFY_FULLY_MUTED_ISSUES"

  issues_filter {
    name = "github-${each.key}"
    type = "FILTER"

    predicate {
      attribute = "labels.policyIds"
      operator  = "EXACTLY_MATCHES"
      values    = [for p in newrelic_alert_policy.this : p.id]
    }

    # An entry's clusters, or for the default entry, every cluster no entry routes. The default with no routed
    # clusters gets every issue
    dynamic "predicate" {
      for_each = each.key != var.github.default ? [1] : []
      content {
        attribute = "accumulations.tag.k8s.cluster.name"
        operator  = "EXACTLY_MATCHES"
        values    = each.value.clusters
      }
    }

    dynamic "predicate" {
      for_each = each.key == var.github.default && length(setsubtract(local.routed_clusters, each.value.clusters)) > 0 ? [1] : []
      content {
        attribute = "accumulations.tag.k8s.cluster.name"
        operator  = "DOES_NOT_EXACTLY_MATCH"
        values    = tolist(setsubtract(local.routed_clusters, each.value.clusters))
      }
    }
  }

  destination {
    channel_id            = newrelic_notification_channel.github[each.key].id
    notification_triggers = ["ACTIVATED", "CLOSED"]
  }

  lifecycle {
    precondition {
      condition     = each.key == var.github.default || length(each.value.clusters) > 0
      error_message = "github.repositories entries other than the default must have clusters."
    }
  }
}
