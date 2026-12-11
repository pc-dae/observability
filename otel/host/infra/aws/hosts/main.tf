# The host collectors' test VMs, in the EKS cluster's VPC's private subnets: they reach the otel forwarder's ingress at
# its private addresses, the ingress domain's private hosted zone is associated with the VPC, GitHub, for the
# otelcol-contrib packages, and SSM through the VPC's NAT gateway, and the synthetic prober's pods reach their
# otlp/synthetic receivers on port 4330. See Deploying to AWS in otel/host/README.md

locals {
  name = "otel-hosts-${var.eks_cluster_name}"
  tags = merge({
    Project   = "otel-hosts"
    ManagedBy = "tofu-controller"
  }, var.owner_email == "" ? {} : { email = var.owner_email })
  # The tag the SSM associations target the VMs by
  target_tag = "otel-host"
}

data "aws_caller_identity" "current" {}

data "aws_eks_cluster" "this" {
  name = var.eks_cluster_name
}

data "aws_vpc" "eks" {
  id = data.aws_eks_cluster.this.vpc_config[0].vpc_id
}

# The cluster's subnets are the VPC's private subnets, see mac-k8s terraform/aws/eks
data "aws_subnets" "private" {
  filter {
    name   = "subnet-id"
    values = data.aws_eks_cluster.this.vpc_config[0].subnet_ids
  }
  filter {
    name   = "map-public-ip-on-launch"
    values = ["false"]
  }
}

# The config packages and the forwarder ingress's CA certificate, uploaded by otel/host/collector/upload-packages.sh,
# s3://<bucket>/<environment>/{rhel,windows}/ and s3://<bucket>/<environment>/ca.crt
resource "aws_s3_bucket" "packages" {
  bucket = "otel-hosts-${data.aws_caller_identity.current.account_id}-${var.region}-${var.eks_cluster_name}"
  # The packages can be rebuilt, the bucket is destroyed with the VMs
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "packages" {
  bucket                  = aws_s3_bucket.packages.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# The VMs' role: SSM, reading the packages and writing the deployment's output
resource "aws_iam_role" "host" {
  name = local.name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.host.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "packages" {
  name = "read-packages"
  role = aws_iam_role.host.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "${aws_s3_bucket.packages.arn}/*"
      },
      {
        # The deployment's output, see the associations' output_location in ssm.tf
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${aws_s3_bucket.packages.arn}/ssm-output/*"
      },
      {
        # A missing package is then 404, not 403
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = aws_s3_bucket.packages.arn
      },
    ]
  })
}

resource "aws_iam_instance_profile" "host" {
  name = local.name
  role = aws_iam_role.host.name
}

resource "aws_security_group" "host" {
  name_prefix = "${local.name}-"
  description = "Host collector test VMs"
  vpc_id      = data.aws_vpc.eks.id

  # The synthetic prober's probes, from its pods
  ingress {
    from_port   = 4330
    to_port     = 4330
    protocol    = "tcp"
    cidr_blocks = [data.aws_vpc.eks.cidr_block]
    description = "otlp/synthetic receiver"
  }

  # SSH and RDP from access_cidrs, SSM port forwarding needs no rule, see access.tf
  dynamic "ingress" {
    for_each = length(var.access_cidrs) > 0 ? { ssh = 22, rdp = 3389 } : {}
    content {
      from_port   = ingress.value
      to_port     = ingress.value
      protocol    = "tcp"
      cidr_blocks = var.access_cidrs
      description = upper(ingress.key)
    }
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
    description = "The forwarder, GitHub, S3 and SSM"
  }

  tags = {
    Name = local.name
  }

  lifecycle {
    create_before_destroy = true
  }
}

data "aws_ami" "rhel" {
  most_recent = true
  # Red Hat
  owners = ["309956199498"]
  filter {
    name   = "name"
    values = ["RHEL-9.*_HVM-*-x86_64-*-Hourly2-GP3"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
}

data "aws_ami" "windows" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["Windows_Server-2022-English-Full-Base-*"]
  }
}

resource "aws_instance" "rhel" {
  count                  = var.rhel_enabled ? 1 : 0
  ami                    = data.aws_ami.rhel.id
  instance_type          = var.rhel_instance_type
  subnet_id              = data.aws_subnets.private.ids[0]
  vpc_security_group_ids = [aws_security_group.host.id]
  iam_instance_profile   = aws_iam_instance_profile.host.name
  # RHEL's AMIs don't have the SSM agent
  user_data                   = file("${path.module}/user-data-rhel.sh")
  user_data_replace_on_change = true

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
    encrypted   = true
  }

  # A newer AMI doesn't replace the VM, the packages are upgraded in place
  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name               = "${local.name}-rhel"
    (local.target_tag) = "${var.eks_cluster_name}-rhel"
  }
}

resource "aws_instance" "windows" {
  count                  = var.windows_enabled ? 1 : 0
  ami                    = data.aws_ami.windows.id
  instance_type          = var.windows_instance_type
  subnet_id              = data.aws_subnets.private.ids[0]
  vpc_security_group_ids = [aws_security_group.host.id]
  iam_instance_profile   = aws_iam_instance_profile.host.name

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_size = 50
    volume_type = "gp3"
    encrypted   = true
  }

  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name               = "${local.name}-windows"
    (local.target_tag) = "${var.eks_cluster_name}-windows"
  }
}
