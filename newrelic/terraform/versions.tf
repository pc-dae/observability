# New Relic dashboards, alert conditions and notifications, see README.md. Applied by tofu-controller from the
# Terraform object in ../flux, or by hand with tofu or terraform. tofu-controller keeps the state in a Secret in its
# namespace, its default backend, so there is no backend block here
terraform {
  required_version = ">= 1.6"
  required_providers {
    newrelic = {
      source  = "newrelic/newrelic"
      version = "~> 3.104"
    }
  }
}

provider "newrelic" {
  account_id = var.account_id
  api_key    = var.api_key
  region     = var.region
}
