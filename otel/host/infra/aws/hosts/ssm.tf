# The deployment: an SSM Command document per platform, it downloads the config package and the forwarder's CA
# certificate from the packages bucket and runs deploy-rhel.sh or deploy-windows.ps1, which install otelcol-contrib
# from its GitHub release and the config package. A State Manager association runs it on each VM, when the VM first
# registers with SSM, when the association's parameters, the versions, or its document change, and on deploy_schedule.
# A run that fails, e.g. because the packages aren't uploaded yet, is retried at the next one, see Deploying to AWS in
# otel/host/README.md

locals {
  # The parameters' values are checked by the variables' validations, and by allowedPattern before a run
  document_parameters = {
    CollectorVersion = {
      type           = "String"
      description    = "The otelcol-contrib release, e.g. 0.162.0"
      allowedPattern = "^[0-9]+\\.[0-9]+\\.[0-9]+$"
    }
    ConfigVersion = {
      type           = "String"
      description    = "The otelcol-host-config package's version"
      allowedPattern = "^[0-9]+\\.[0-9]+\\.[0-9]+$"
    }
    Environment = {
      type           = "String"
      description    = "The config package's environment, its folder in the bucket"
      allowedPattern = "^[a-z0-9-]+$"
    }
    DnsSuffix = {
      type           = "String"
      description    = "The forwarder's domain, OTEL_MCE_DNS_SUFFIX"
      allowedPattern = "^[a-z0-9.-]+$"
    }
  }
  bucket_url = "https://s3.${var.region}.amazonaws.com/${aws_s3_bucket.packages.id}"
  association_parameters = {
    CollectorVersion = var.collector_version
    ConfigVersion    = var.config_version
    Environment      = var.environment
    DnsSuffix        = var.ingress_domain
  }
  rhel_download_dir    = "/var/tmp/otelcol-host-deploy"
  windows_download_dir = "C:\\Windows\\Temp\\otelcol-host-deploy"
}

resource "aws_ssm_document" "rhel" {
  name            = "${local.name}-deploy-rhel"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"
  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Installs otelcol-contrib and the otelcol-host-config RPM, see otel/host/README.md"
    parameters    = local.document_parameters
    mainSteps = [
      {
        action       = "aws:downloadContent"
        name         = "downloadConfig"
        precondition = { StringEquals = ["platformType", "Linux"] }
        inputs = {
          sourceType      = "S3"
          sourceInfo      = jsonencode({ path = "${local.bucket_url}/{{ Environment }}/rhel/otelcol-host-config-{{ ConfigVersion }}-1.noarch.rpm" })
          destinationPath = "${local.rhel_download_dir}/config"
        }
      },
      {
        action       = "aws:downloadContent"
        name         = "downloadCA"
        precondition = { StringEquals = ["platformType", "Linux"] }
        inputs = {
          sourceType      = "S3"
          sourceInfo      = jsonencode({ path = "${local.bucket_url}/{{ Environment }}/ca.crt" })
          destinationPath = "${local.rhel_download_dir}/ca"
        }
      },
      {
        action       = "aws:runShellScript"
        name         = "deploy"
        precondition = { StringEquals = ["platformType", "Linux"] }
        inputs = {
          timeoutSeconds = "1800"
          # Written to a file and run with bash, the agent runs the commands with sh
          runCommand = concat(
            ["cat > /var/tmp/otelcol-host-deploy.sh <<'OTELCOL_HOST_DEPLOY'"],
            split("\n", trimspace(file("${path.module}/deploy-rhel.sh"))),
            [
              "OTELCOL_HOST_DEPLOY",
              join(" ", [
                "COLLECTOR_VERSION='{{ CollectorVersion }}'",
                "CONFIG_VERSION='{{ ConfigVersion }}'",
                "DNS_SUFFIX='{{ DnsSuffix }}'",
                "DOWNLOAD_DIR='${local.rhel_download_dir}'",
                "bash /var/tmp/otelcol-host-deploy.sh",
              ]),
            ],
          )
        }
      },
    ]
  })
}

resource "aws_ssm_document" "windows" {
  name            = "${local.name}-deploy-windows"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"
  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Installs otelcol-contrib and the otelcol-host-config MSI, see otel/host/README.md"
    parameters    = local.document_parameters
    mainSteps = [
      {
        action       = "aws:downloadContent"
        name         = "downloadConfig"
        precondition = { StringEquals = ["platformType", "Windows"] }
        inputs = {
          sourceType      = "S3"
          sourceInfo      = jsonencode({ path = "${local.bucket_url}/{{ Environment }}/windows/otelcol-host-config-{{ ConfigVersion }}-x64.msi" })
          destinationPath = "${local.windows_download_dir}\\config"
        }
      },
      {
        action       = "aws:downloadContent"
        name         = "downloadCA"
        precondition = { StringEquals = ["platformType", "Windows"] }
        inputs = {
          sourceType      = "S3"
          sourceInfo      = jsonencode({ path = "${local.bucket_url}/{{ Environment }}/ca.crt" })
          destinationPath = "${local.windows_download_dir}\\ca"
        }
      },
      {
        action       = "aws:runPowerShellScript"
        name         = "deploy"
        precondition = { StringEquals = ["platformType", "Windows"] }
        inputs = {
          timeoutSeconds = "1800"
          runCommand = concat(
            [
              "$CollectorVersion = '{{ CollectorVersion }}'",
              "$ConfigVersion = '{{ ConfigVersion }}'",
              "$DnsSuffix = '{{ DnsSuffix }}'",
              "$DownloadDir = '${local.windows_download_dir}'",
            ],
            split("\n", trimspace(file("${path.module}/deploy-windows.ps1"))),
          )
        }
      },
    ]
  })
}

resource "aws_ssm_association" "rhel" {
  count            = var.rhel_enabled ? 1 : 0
  association_name = "${local.name}-rhel"
  name             = aws_ssm_document.rhel.name
  document_version = aws_ssm_document.rhel.latest_version
  parameters       = local.association_parameters
  # Runs when it is created or changed, as well as on the schedule
  schedule_expression = var.deploy_schedule
  max_concurrency     = "1"
  max_errors          = "1"
  compliance_severity = "MEDIUM"

  targets {
    key    = "tag:${local.target_tag}"
    values = ["${var.eks_cluster_name}-rhel"]
  }

  output_location {
    s3_bucket_name = aws_s3_bucket.packages.id
    s3_key_prefix  = "ssm-output/rhel"
  }
}

resource "aws_ssm_association" "windows" {
  count               = var.windows_enabled ? 1 : 0
  association_name    = "${local.name}-windows"
  name                = aws_ssm_document.windows.name
  document_version    = aws_ssm_document.windows.latest_version
  parameters          = local.association_parameters
  schedule_expression = var.deploy_schedule
  max_concurrency     = "1"
  max_errors          = "1"
  compliance_severity = "MEDIUM"

  targets {
    key    = "tag:${local.target_tag}"
    values = ["${var.eks_cluster_name}-windows"]
  }

  output_location {
    s3_bucket_name = aws_s3_bucket.packages.id
    s3_key_prefix  = "ssm-output/windows"
  }
}
