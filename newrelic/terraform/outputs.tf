output "dashboards" {
  description = "The dashboards' links"
  value       = { for k, d in newrelic_one_dashboard.this : k => d.permalink }
}

output "alert_policies" {
  description = "The alert policies' IDs"
  value       = { for k, p in newrelic_alert_policy.this : k => p.id }
}

output "alert_conditions" {
  description = "The names of the alert conditions created"
  value       = sort(keys(newrelic_nrql_alert_condition.this))
}

output "github_workflows" {
  description = "The workflows sending alerts to GitHub, by <repository entry name>/<route>"
  value       = { for k, w in newrelic_workflow.github : k => w.id }
}
