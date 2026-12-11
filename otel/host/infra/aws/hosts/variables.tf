# region, owner_email and eks_cluster_name are set from the EKS cluster's tf-config ConfigMap, the rest by the
# Terraform object, see ../flux/hosts.yaml

variable "region" {
  description = "AWS region"
  type        = string
}

variable "owner_email" {
  description = "Email address added to the resources' tags"
  type        = string
  default     = ""
}

variable "eks_cluster_name" {
  description = "The EKS cluster whose VPC's private subnets the VMs are in, and whose otel forwarder they send to"
  type        = string
}

variable "ingress_domain" {
  description = "The EKS cluster's ingress domain, the forwarder's endpoints are otel-forwarder-<name>.<domain>"
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9.-]+$", var.ingress_domain))
    error_message = "ingress_domain must be a DNS domain."
  }
}

variable "environment" {
  description = "The config packages' environment, otel/host/collector/environments/<environment>.yaml"
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.environment))
    error_message = "environment must be lower case letters, digits and hyphens."
  }
}

variable "collector_version" {
  description = "The otelcol-contrib release installed from GitHub, e.g. 0.162.0"
  type        = string
  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.collector_version))
    error_message = "collector_version must be <major>.<minor>.<patch>."
  }
}

variable "config_version" {
  description = "The otelcol-host-config packages' version, uploaded by otel/host/collector/upload-packages.sh"
  type        = string
  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.config_version))
    error_message = "config_version must be <major>.<minor>.<patch>."
  }
}

variable "rhel_enabled" {
  description = "Create the RHEL 9 VM"
  type        = bool
  default     = true
}

variable "windows_enabled" {
  description = "Create the Windows Server 2022 VM"
  type        = bool
  default     = true
}

variable "rhel_instance_type" {
  description = "The RHEL VM's instance type"
  type        = string
  default     = "t3.small"
}

variable "windows_instance_type" {
  description = "The Windows VM's instance type, Windows needs 4 GiB"
  type        = string
  default     = "t3.medium"
}

variable "deploy_schedule" {
  description = "How often State Manager checks the VMs have the versions, as well as when the associations change"
  type        = string
  default     = "rate(30 minutes)"
}

# Access to the VMs, from the <app>-hosts-access Secret in flux-system, see Logging in to the VMs in otel/host/README.md

variable "ssh_public_key" {
  description = "The public key ec2-user's authorized_keys has on the RHEL VM, empty for no SSH access"
  type        = string
  default     = ""
  validation {
    condition     = var.ssh_public_key == "" || can(regex("^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+( .*)?$", trimspace(var.ssh_public_key)))
    error_message = "ssh_public_key must be one OpenSSH public key, e.g. the contents of ~/.ssh/id_ed25519.pub."
  }
}

variable "windows_admin_password" {
  description = "The Windows VM's Administrator password, for RDP, empty to leave it unset"
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = var.windows_admin_password == "" || length(var.windows_admin_password) >= 14
    error_message = "windows_admin_password must have at least 14 characters, with three of upper case, lower case, digits and symbols."
  }
}

variable "access_cidrs" {
  description = "Addresses allowed to connect to SSH, 22, and RDP, 3389, directly, e.g. a VPN's. Not needed with SSM port forwarding"
  type        = list(string)
  default     = []
}
