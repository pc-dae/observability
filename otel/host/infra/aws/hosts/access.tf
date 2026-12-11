# Logging in to the VMs: ssh_public_key in ec2-user's authorized_keys on the RHEL VM, and windows_admin_password as the
# Windows VM's Administrator password. A State Manager association per VM sets them when it is created and when they
# change, without replacing the VMs. The password is a SecureString parameter, which the Windows VM reads, so it isn't
# in the association's parameters or its output. Connect through SSM port forwarding, see Logging in to the VMs in
# otel/host/README.md

locals {
  ssh_public_key   = trimspace(var.ssh_public_key)
  password_name    = "/${local.name}/windows-admin-password"
  rhel_access      = var.rhel_enabled && local.ssh_public_key != ""
  windows_access   = var.windows_enabled && nonsensitive(var.windows_admin_password != "")
  access_rhel_path = "/home/ec2-user/.ssh/authorized_keys"
}

resource "aws_ssm_parameter" "windows_admin_password" {
  count       = local.windows_access ? 1 : 0
  name        = local.password_name
  description = "The host collector Windows VM's Administrator password"
  type        = "SecureString"
  value       = var.windows_admin_password
}

resource "aws_iam_role_policy" "windows_admin_password" {
  count = local.windows_access ? 1 : 0
  name  = "read-windows-admin-password"
  role  = aws_iam_role.host.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      # Decrypted with the aws/ssm key, which allows it through SSM
      Effect   = "Allow"
      Action   = ["ssm:GetParameter"]
      Resource = aws_ssm_parameter.windows_admin_password[0].arn
    }]
  })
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

resource "aws_ssm_document" "access_windows" {
  name            = "${local.name}-access-windows"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"
  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Sets the Administrator password from a SecureString parameter, see otel/host/README.md"
    parameters = {
      PasswordParameter = {
        type           = "String"
        description    = "The SecureString parameter's name"
        allowedPattern = "^[a-zA-Z0-9/_.-]+$"
      }
      PasswordVersion = {
        type           = "String"
        description    = "The parameter's version, so a new password runs the association again"
        allowedPattern = "^[0-9]+$"
      }
      Region = {
        type           = "String"
        description    = "The parameter's region"
        allowedPattern = "^[a-z0-9-]+$"
      }
    }
    mainSteps = [{
      action       = "aws:runPowerShellScript"
      name         = "administratorPassword"
      precondition = { StringEquals = ["platformType", "Windows"] }
      inputs = {
        runCommand = [
          "$ErrorActionPreference = 'Stop'",
          # The AWS Tools for PowerShell are in AWS's Windows AMIs
          "Import-Module AWSPowerShell",
          "$password = (Get-SSMParameter -Name '{{ PasswordParameter }}' -WithDecryption $true -Region '{{ Region }}').Value",
          "$administrator = Get-LocalUser | Where-Object { $_.SID -like 'S-1-5-*-500' }",
          "Set-LocalUser -InputObject $administrator -Password (ConvertTo-SecureString $password -AsPlainText -Force)",
          "Enable-LocalUser -InputObject $administrator",
          "Write-Output \"$($administrator.Name)'s password set, version {{ PasswordVersion }}\"",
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

resource "aws_ssm_association" "access_windows" {
  count            = local.windows_access ? 1 : 0
  association_name = "${local.name}-access-windows"
  name             = aws_ssm_document.access_windows.name
  document_version = aws_ssm_document.access_windows.latest_version
  parameters = {
    PasswordParameter = aws_ssm_parameter.windows_admin_password[0].name
    PasswordVersion   = tostring(aws_ssm_parameter.windows_admin_password[0].version)
    Region            = var.region
  }
  schedule_expression = var.deploy_schedule

  targets {
    key    = "tag:${local.target_tag}"
    values = ["${var.eks_cluster_name}-windows"]
  }

  output_location {
    s3_bucket_name = aws_s3_bucket.packages.id
    s3_key_prefix  = "ssm-output/access-windows"
  }

  depends_on = [aws_iam_role_policy.windows_admin_password]
}
