# SSH to the RHEL VM: ssh_public_key in ec2-user's authorized_keys, set by a State Manager association when the VM is
# created, when the key changes and on deploy_schedule, without replacing the VM. Connect through SSM port forwarding,
# see Logging in to the VMs in otel/host/README.md. The Windows VM's PowerShell is an SSM session

locals {
  ssh_public_key   = trimspace(var.ssh_public_key)
  rhel_access      = var.rhel_enabled && local.ssh_public_key != ""
  access_rhel_path = "/home/ec2-user/.ssh/authorized_keys"
}

resource "aws_ssm_document" "access_rhel" {
  name            = "${local.name}-access-rhel"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"
  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Sets ec2-user's authorized key, see otel/host/README.md"
    parameters = {
      SshPublicKey = {
        type           = "String"
        description    = "The OpenSSH public key"
        allowedPattern = "^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+( [^'\\\\]*)?$"
      }
    }
    mainSteps = [{
      action       = "aws:runShellScript"
      name         = "authorizedKey"
      precondition = { StringEquals = ["platformType", "Linux"] }
      inputs = {
        runCommand = [
          "set -eu",
          "install -d -m 700 -o ec2-user -g ec2-user /home/ec2-user/.ssh",
          "printf '%s\\n' '{{ SshPublicKey }}' > ${local.access_rhel_path}",
          "chown ec2-user:ec2-user ${local.access_rhel_path}",
          "chmod 600 ${local.access_rhel_path}",
          "restorecon -R /home/ec2-user/.ssh || true",
          "echo \"ec2-user's authorized key set\"",
        ]
      }
    }]
  })
}

resource "aws_ssm_association" "access_rhel" {
  count            = local.rhel_access ? 1 : 0
  association_name = "${local.name}-access-rhel"
  name             = aws_ssm_document.access_rhel.name
  document_version = aws_ssm_document.access_rhel.latest_version
  parameters       = { SshPublicKey = local.ssh_public_key }
  # A key added by hand is replaced at the next run
  schedule_expression = var.deploy_schedule

  targets {
    key    = "tag:${local.target_tag}"
    values = ["${var.eks_cluster_name}-rhel"]
  }

  output_location {
    s3_bucket_name = aws_s3_bucket.packages.id
    s3_key_prefix  = "ssm-output/access-rhel"
  }
}
