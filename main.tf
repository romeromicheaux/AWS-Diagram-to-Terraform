# AWS Sample Web Application Architecture
# Generated from architecture diagram analysis
# Resources: VPC, Subnets, IGW, ALB, EC2 (Web Servers), RDS MySQL, Route 53, Security Groups
# Region: us-east-1 with two Availability Zones (us-east-1a, us-east-1b)

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
  # Assumption: Remote state backend should be configured before use.
  # Uncomment and configure as appropriate for your environment.
  # backend "s3" {
  #   bucket         = "your-terraform-state-bucket"
  #   key            = "web-app/terraform.tfstate"
  #   region         = "us-east-1"
  #   encrypt        = true
  #   dynamodb_table = "terraform-state-lock"
  # }
}

provider "aws" {
  region = var.aws_region
}
# ---------------------------------------------------------------------------
# Variables
# ---------------------------------------------------------------------------

variable "aws_region" {
  description = "AWS region to deploy resources into"
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Project name used as a prefix for all resource names"
  type        = string
  default     = "webapp"
}

variable "environment" {
  description = "Deployment environment (e.g. dev, staging, prod)"
  type        = string
  default     = "prod"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC (must match diagram: 10.0.0.0/16)"
  type        = string
  default     = "10.0.0.0/16"
}

variable "public_subnet_az_a_cidr" {
  description = "CIDR for public subnet in us-east-1a"
  type        = string
  default     = "10.0.1.0/24"
}

variable "public_subnet_az_b_cidr" {
  description = "CIDR for public subnet in us-east-1b"
  type        = string
  default     = "10.0.2.0/24"
}

variable "private_subnet_az_a_cidr" {
  description = "CIDR for private subnet in us-east-1a"
  type        = string
  default     = "10.0.3.0/24"
}

variable "private_subnet_az_b_cidr" {
  description = "CIDR for private subnet in us-east-1b"
  type        = string
  default     = "10.0.4.0/24"
}

variable "az_a" {
  description = "First availability zone"
  type        = string
  default     = "us-east-1a"
}

variable "az_b" {
  description = "Second availability zone"
  type        = string
  default     = "us-east-1b"
}

variable "ec2_instance_type" {
  description = "EC2 instance type for web servers"
  type        = string
  default     = "t3.micro"
}

variable "ec2_ami_id" {
  description = "AMI ID for EC2 web server instances (Amazon Linux 2023 recommended)"
  type        = string
  # Assumption: Caller must supply a valid AMI ID for the target region.
  # Example: ami-0c02fb55956c7d316 (Amazon Linux 2023, us-east-1)
}

# Phase 1 (CKV_AWS_24 / decision D1): SSH access and the EC2 key pair have been
# removed. Administrative access is via AWS Systems Manager Session Manager only.

variable "rds_instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.t3.micro"
}

variable "rds_allocated_storage" {
  description = "Allocated storage in GB for RDS"
  type        = number
  default     = 20
}

variable "rds_db_name" {
  description = "Initial database name for RDS MySQL"
  type        = string
  default     = "appdb"
}

variable "rds_username" {
  description = "Master username for RDS MySQL"
  type        = string
  default     = "dbadmin"
  sensitive   = true
}

# Phase 1 (finding R1): the rds_password variable has been removed. The master
# password is generated and stored by RDS in AWS Secrets Manager
# (manage_master_user_password = true), so it never appears in Terraform state.

variable "route53_zone_id" {
  description = "Route 53 Hosted Zone ID for the domain (must exist prior to apply)"
  type        = string
  default     = ""
}

variable "domain_name" {
  description = "Fully qualified domain name to point at the ALB (e.g. app.example.com)"
  type        = string
  default     = ""
}

variable "alb_certificate_arn" {
  description = "ACM certificate ARN (same region as the ALB) for the mandatory HTTPS listener"
  type        = string
  # Phase 1 (CKV_AWS_2): HTTPS is mandatory, so there is no default.

  validation {
    condition     = can(regex("^arn:aws[a-zA-Z-]*:acm:[a-z0-9-]+:[0-9]{12}:certificate/[A-Za-z0-9-]+$", var.alb_certificate_arn))
    error_message = "alb_certificate_arn must be a valid ACM certificate ARN (arn:aws:acm:<region>:<account>:certificate/<id>)."
  }
}

variable "tags" {
  description = "Common tags applied to all resources"
  type        = map(string)
  default     = {}
}

variable "waf_common_rule_set_count_mode" {
  description = "Run the AWS Common Rule Set in COUNT mode (log only) during initial tuning. Set to false after reviewing WAF logs to enforce blocking."
  type        = bool
  default     = true
}

variable "waf_rate_limit" {
  description = "Maximum requests per 5-minute window from a single IP before the WAF blocks it"
  type        = number
  default     = 2000

  validation {
    condition     = var.waf_rate_limit >= 100 && var.waf_rate_limit <= 2000000000
    error_message = "waf_rate_limit must be between 100 and 2,000,000,000."
  }
}

variable "log_retention_days" {
  description = "Retention in days for ALB access logs, VPC flow logs (S3) and RDS logs (CloudWatch Logs)"
  type        = number
  default     = 365

  validation {
    # Must be a CloudWatch Logs-supported retention value of at least one year.
    condition     = contains([365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a CloudWatch Logs retention value of at least 365 days (365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288 or 3653)."
  }
}

# ---------------------------------------------------------------------------
# Local values
# ---------------------------------------------------------------------------

locals {
  name_prefix = "${var.project_name}-${var.environment}"

  common_tags = merge(
    {
      Project     = var.project_name
      Environment = var.environment
      ManagedBy   = "Terraform"
    },
    var.tags
  )

  # Determine whether a Route 53 record should be created
  create_dns_record = var.route53_zone_id != "" && var.domain_name != ""

  # Phase 3: identifiers shared by RDS, its CloudWatch log groups and the KMS key policy
  rds_identifier  = "${local.name_prefix}-mysql"
  rds_log_exports = toset(["error", "slowquery"])
  account_id      = data.aws_caller_identity.current.account_id
  partition       = data.aws_partition.current.partition
  alb_log_prefix  = "alb"
  flow_log_prefix = "vpc-flow-logs"

  # Phase 4: WAF log group names must start with "aws-waf-logs-".
  waf_log_group_name = "aws-waf-logs-${local.name_prefix}"
}

# Phase 3: account/partition lookups used to scope KMS and S3 bucket policies.
data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

# ---------------------------------------------------------------------------
# VPC
# ---------------------------------------------------------------------------

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-vpc"
  })
}

# Phase 1 (CKV2_AWS_12): take ownership of the VPC default security group and
# strip all of its rules so it cannot be used accidentally.
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-default-sg-restricted"
  })
}

# ---------------------------------------------------------------------------
# Internet Gateway
# ---------------------------------------------------------------------------

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-igw"
  })
}

# ---------------------------------------------------------------------------
# Public Subnets
# ---------------------------------------------------------------------------

resource "aws_subnet" "public_az_a" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = var.public_subnet_az_a_cidr
  availability_zone = var.az_a
  # Assumption: EC2 instances in public subnets receive public IPs via the ALB;
  # map_public_ip_on_launch is false — instances are accessed through the ALB only.
  map_public_ip_on_launch = false

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-public-subnet-az-a"
    Tier = "Public"
  })
}

resource "aws_subnet" "public_az_b" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = var.public_subnet_az_b_cidr
  availability_zone       = var.az_b
  map_public_ip_on_launch = false

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-public-subnet-az-b"
    Tier = "Public"
  })
}

# ---------------------------------------------------------------------------
# Private Subnets (RDS)
# ---------------------------------------------------------------------------

resource "aws_subnet" "private_az_a" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = var.private_subnet_az_a_cidr
  availability_zone = var.az_a

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-private-subnet-az-a"
    Tier = "Private"
  })
}

resource "aws_subnet" "private_az_b" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = var.private_subnet_az_b_cidr
  availability_zone = var.az_b

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-private-subnet-az-b"
    Tier = "Private"
  })
}

# ---------------------------------------------------------------------------
# Route Tables — Public
# ---------------------------------------------------------------------------

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-public-rt"
  })
}

resource "aws_route_table_association" "public_az_a" {
  subnet_id      = aws_subnet.public_az_a.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "public_az_b" {
  subnet_id      = aws_subnet.public_az_b.id
  route_table_id = aws_route_table.public.id
}

# ---------------------------------------------------------------------------
# Route Tables — Private
# Assumption: No NAT Gateway is shown in the diagram. Private subnets have
# no outbound internet route. Add a NAT Gateway if EC2/RDS needs outbound
# internet access (e.g. for OS updates).
# ---------------------------------------------------------------------------

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-private-rt"
  })
}

resource "aws_route_table_association" "private_az_a" {
  subnet_id      = aws_subnet.private_az_a.id
  route_table_id = aws_route_table.private.id
}

resource "aws_route_table_association" "private_az_b" {
  subnet_id      = aws_subnet.private_az_b.id
  route_table_id = aws_route_table.private.id
}

# ---------------------------------------------------------------------------
# Security Groups
# Phase 1 (CKV_AWS_382 / CKV_AWS_24): all rules are defined as standalone
# aws_vpc_security_group_*_rule resources (no inline rules, which must never be
# mixed with standalone rules). This avoids the ALB<->web and web<->RDS
# reference cycles and replaces the allow-all egress with least-privilege
# egress. Terraform removes AWS's default allow-all egress rule on SG creation.
# ---------------------------------------------------------------------------

resource "aws_security_group" "alb" {
  name        = "${local.name_prefix}-alb-sg"
  description = "Security group for the Application Load Balancer"
  vpc_id      = aws_vpc.main.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-alb-sg"
  })
}

resource "aws_security_group" "web" {
  name        = "${local.name_prefix}-web-sg"
  description = "Security group for EC2 web server instances"
  vpc_id      = aws_vpc.main.id

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-web-sg"
  })
}

resource "aws_security_group" "rds" {
  name        = "${local.name_prefix}-rds-sg"
  description = "Security group for RDS MySQL instance"
  vpc_id      = aws_vpc.main.id

  # No egress rules: RDS does not need to initiate outbound connections.

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-rds-sg"
  })
}

# --- ALB rules --------------------------------------------------------------

# Port 80 stays open only to serve the HTTP -> HTTPS 301 redirect
# (residual risk CKV_AWS_260, documented — not suppressed).
resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTP from internet (redirected to HTTPS by the listener)"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = "0.0.0.0/0"

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-alb-in-http" })
}

resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTPS from internet"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-alb-in-https" })
}

resource "aws_vpc_security_group_egress_rule" "alb_to_web" {
  security_group_id            = aws_security_group.alb.id
  description                  = "HTTP to web server targets and health checks only"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.web.id

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-alb-out-web" })
}

# --- Web server rules -------------------------------------------------------

resource "aws_vpc_security_group_ingress_rule" "web_from_alb" {
  security_group_id            = aws_security_group.web.id
  description                  = "HTTP from the ALB only"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.alb.id

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-web-in-alb" })
}

# Web server egress is limited to: MySQL to RDS, HTTPS to the SSM interface
# endpoints, and HTTPS to the regional S3 prefix list (AL2023 package repos via
# the S3 gateway endpoint). DNS (VPC resolver), NTP (169.254.169.123) and IMDS
# (169.254.169.254) are link-local / VPC services not filtered by security groups.
resource "aws_vpc_security_group_egress_rule" "web_to_rds" {
  security_group_id            = aws_security_group.web.id
  description                  = "MySQL to the RDS instance only"
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
  referenced_security_group_id = aws_security_group.rds.id

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-web-out-rds" })
}

# Phase 2: HTTPS to the SSM / SSM Messages interface endpoints only.
resource "aws_vpc_security_group_egress_rule" "web_to_vpce" {
  security_group_id            = aws_security_group.web.id
  description                  = "HTTPS to SSM interface endpoints (Session Manager)"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = aws_security_group.vpce.id

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-web-out-vpce" })
}

# Phase 2: HTTPS to Amazon S3 in this region only (via the gateway endpoint),
# used by dnf for the AL2023 repositories. The endpoint policy further limits
# access to the AL2023 repository bucket.
resource "aws_vpc_security_group_egress_rule" "web_to_s3" {
  security_group_id = aws_security_group.web.id
  description       = "HTTPS to regional S3 prefix list (AL2023 repos via gateway endpoint)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = aws_vpc_endpoint.s3.prefix_list_id

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-web-out-s3" })
}

# --- RDS rules --------------------------------------------------------------

resource "aws_vpc_security_group_ingress_rule" "rds_from_web" {
  security_group_id            = aws_security_group.rds.id
  description                  = "MySQL from web servers only"
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
  referenced_security_group_id = aws_security_group.web.id

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-rds-in-web" })
}

# ---------------------------------------------------------------------------
# Phase 2 — Private connectivity for the web tier (no NAT gateway, matching the
# diagram). The web servers have no public IPs, so all AWS service traffic
# they need stays on the AWS network:
#   * S3 gateway endpoint (free)    -> AL2023 dnf repositories
#   * ssm + ssmmessages interfaces  -> Session Manager (replaces SSH)
# ec2messages is intentionally omitted: since SSM Agent 3.3.40.0 the agent uses
# ssmmessages instead when available. No CloudWatch Logs/Monitoring endpoints
# are created (the CloudWatch agent policy has been removed — decision D4).
# ---------------------------------------------------------------------------

locals {
  # AWS-owned bucket hosting the AL2023 repositories (same suffix in every
  # region), reached at https://al2023-repos-<region>-de612dc2.s3.dualstack.<region>.amazonaws.com
  al2023_repo_bucket = "al2023-repos-${var.aws_region}-de612dc2"

  ssm_interface_endpoints = toset(["ssm", "ssmmessages"])
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"

  # Only the route table used by the web servers needs the S3 route.
  route_table_ids = [aws_route_table.public.id]

  # Least privilege: the endpoint can only be used to read the AL2023
  # repository bucket. Principal "*" is required because dnf fetches the
  # public repository objects anonymously; access is constrained by Resource.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowAL2023RepositoryReadOnly"
        Effect    = "Allow"
        Principal = "*"
        Action    = ["s3:GetObject"]
        Resource  = ["arn:aws:s3:::${local.al2023_repo_bucket}/*"]
      }
    ]
  })

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-vpce-s3"
  })
}

resource "aws_security_group" "vpce" {
  name        = "${local.name_prefix}-vpce-sg"
  description = "Security group for SSM interface VPC endpoints"
  vpc_id      = aws_vpc.main.id

  # No egress rules: interface endpoints only answer inbound connections
  # (security groups are stateful).

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-vpce-sg"
  })
}

resource "aws_vpc_security_group_ingress_rule" "vpce_from_web" {
  security_group_id            = aws_security_group.vpce.id
  description                  = "HTTPS from web servers only"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = aws_security_group.web.id

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-vpce-in-web" })
}

resource "aws_vpc_endpoint" "ssm" {
  for_each = local.ssm_interface_endpoints

  vpc_id              = aws_vpc.main.id
  service_name        = "com.amazonaws.${var.aws_region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true # requires enable_dns_support/hostnames (set on the VPC)

  # One ENI per AZ, in the private subnets, so Session Manager survives an AZ outage.
  subnet_ids         = [aws_subnet.private_az_a.id, aws_subnet.private_az_b.id]
  security_group_ids = [aws_security_group.vpce.id]

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-vpce-${each.key}"
  })
}

# ---------------------------------------------------------------------------
# IAM Role for EC2 Instances (SSM Session Manager access)
# Assumption: Using SSM Session Manager as the preferred access method
# instead of direct SSH, following AWS security best practices.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ec2_web" {
  name               = "${local.name_prefix}-ec2-web-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
  description        = "IAM role for EC2 web server instances"

  tags = local.common_tags
}

# Attach AWS managed policy for SSM Session Manager (least-privilege remote access)
resource "aws_iam_role_policy_attachment" "ec2_ssm" {
  role       = aws_iam_role.ec2_web.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Phase 2 (decision D4): the CloudWatch agent policy has been removed. The web
# tier has no CloudWatch Logs/Monitoring endpoints, so the agent could not ship
# data anyway. EC2 detailed monitoring (monitoring = true) is unaffected.

resource "aws_iam_instance_profile" "ec2_web" {
  name = "${local.name_prefix}-ec2-web-profile"
  role = aws_iam_role.ec2_web.name

  tags = local.common_tags
}

# ---------------------------------------------------------------------------
# EC2 Web Server — Availability Zone A
# ---------------------------------------------------------------------------

resource "aws_instance" "web_az_a" {
  ami                    = var.ec2_ami_id
  instance_type          = var.ec2_instance_type
  subnet_id              = aws_subnet.public_az_a.id
  vpc_security_group_ids = [aws_security_group.web.id]
  iam_instance_profile   = aws_iam_instance_profile.ec2_web.name
  ebs_optimized          = true # Phase 1 (CKV_AWS_135); t3 default, no cost

  # Assumption: User data installs and starts a basic web server.
  # Replace with your application bootstrap script or use an AMI baked with your app.
  # Phase 2: AL2023 uses dnf; packages come from the AL2023 S3 repos via the
  # S3 gateway endpoint (the instance has no public IP / internet access).
  user_data = base64encode(<<-EOF
    #!/bin/bash
    set -e
    dnf update -y
    dnf install -y httpd
    systemctl enable httpd
    systemctl start httpd
    echo "<h1>Web Server - AZ A ($(hostname -f))</h1>" > /var/www/html/index.html
  EOF
  )

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 20
    encrypted             = true
    delete_on_termination = true
  }

  metadata_options {
    # Enforce IMDSv2 for enhanced security
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    http_endpoint               = "enabled"
  }

  monitoring = true

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-web-az-a"
    Role = "WebServer"
    AZ   = var.az_a
  })
}

# ---------------------------------------------------------------------------
# EC2 Web Server — Availability Zone B
# ---------------------------------------------------------------------------

resource "aws_instance" "web_az_b" {
  ami                    = var.ec2_ami_id
  instance_type          = var.ec2_instance_type
  subnet_id              = aws_subnet.public_az_b.id
  vpc_security_group_ids = [aws_security_group.web.id]
  iam_instance_profile   = aws_iam_instance_profile.ec2_web.name
  ebs_optimized          = true # Phase 1 (CKV_AWS_135); t3 default, no cost

  user_data = base64encode(<<-EOF
    #!/bin/bash
    set -e
    dnf update -y
    dnf install -y httpd
    systemctl enable httpd
    systemctl start httpd
    echo "<h1>Web Server - AZ B ($(hostname -f))</h1>" > /var/www/html/index.html
  EOF
  )

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 20
    encrypted             = true
    delete_on_termination = true
  }

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    http_endpoint               = "enabled"
  }

  monitoring = true

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-web-az-b"
    Role = "WebServer"
    AZ   = var.az_b
  })
}

# ---------------------------------------------------------------------------
# Application Load Balancer
# ---------------------------------------------------------------------------

resource "aws_lb" "main" {
  name               = "${local.name_prefix}-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = [aws_subnet.public_az_a.id, aws_subnet.public_az_b.id]

  # Enable deletion protection in production environments
  enable_deletion_protection = var.environment == "prod" ? true : false

  # Phase 1 (CKV_AWS_131): drop malformed headers to mitigate HTTP desync /
  # request smuggling.
  drop_invalid_header_fields = true

  # Phase 3 (CKV_AWS_91): access logs to the central, SSE-S3 encrypted log bucket.
  access_logs {
    bucket  = aws_s3_bucket.logs.id
    prefix  = local.alb_log_prefix
    enabled = true
  }

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-alb"
  })

  # ELB validates bucket permissions when logging is enabled.
  depends_on = [aws_s3_bucket_policy.logs]
}

# ---------------------------------------------------------------------------
# ALB Target Group
# ---------------------------------------------------------------------------

resource "aws_lb_target_group" "web" {
  name        = "${local.name_prefix}-web-tg"
  port        = 80
  protocol    = "HTTP"
  vpc_id      = aws_vpc.main.id
  target_type = "instance"

  health_check {
    enabled             = true
    path                = "/"
    port                = "traffic-port"
    protocol            = "HTTP"
    healthy_threshold   = 3
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 30
    matcher             = "200-299"
  }

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-web-tg"
  })
}

# ---------------------------------------------------------------------------
# ALB Target Group Attachments
# ---------------------------------------------------------------------------

resource "aws_lb_target_group_attachment" "web_az_a" {
  target_group_arn = aws_lb_target_group.web.arn
  target_id        = aws_instance.web_az_a.id
  port             = 80
}

resource "aws_lb_target_group_attachment" "web_az_b" {
  target_group_arn = aws_lb_target_group.web.arn
  target_id        = aws_instance.web_az_b.id
  port             = 80
}

# ---------------------------------------------------------------------------
# ALB Listener — HTTP (port 80)
# Phase 1 (CKV_AWS_2): HTTP never serves content; it always issues a 301
# redirect to HTTPS.
# ---------------------------------------------------------------------------

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"

    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-http-listener"
  })
}

# ---------------------------------------------------------------------------
# ALB Listener — HTTPS (port 443) — mandatory
# ---------------------------------------------------------------------------

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.main.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.alb_certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-https-listener"
  })
}

# ---------------------------------------------------------------------------
# RDS Subnet Group (spans both private subnets for Multi-AZ support)
# ---------------------------------------------------------------------------

resource "aws_db_subnet_group" "main" {
  name        = "${local.name_prefix}-db-subnet-group"
  description = "DB subnet group spanning private subnets in both AZs"
  subnet_ids  = [aws_subnet.private_az_a.id, aws_subnet.private_az_b.id]

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-db-subnet-group"
  })
}

# ---------------------------------------------------------------------------
# RDS Parameter Group — MySQL 8.4 (LTS)
# MySQL 8.0 reached RDS end of standard support on 31 July 2026 and is now
# available only under paid RDS Extended Support; 8.4 is under standard
# support until 31 July 2029. The name includes the major version because
# "family" is immutable (changing it replaces the parameter group).
# ---------------------------------------------------------------------------

resource "aws_db_parameter_group" "mysql" {
  name        = "${local.name_prefix}-mysql84-params"
  family      = "mysql8.4"
  description = "Custom parameter group for MySQL 8.4"

  parameter {
    name  = "character_set_server"
    value = "utf8mb4"
  }

  parameter {
    name  = "collation_server"
    value = "utf8mb4_unicode_ci"
  }

  # Phase 1 (CKV2_AWS_69): reject any client connection that does not use TLS.
  # RDS exposes this as a boolean parameter; "1" (ON) is the value AWS documents
  # ("Requiring SSL/TLS for all connections to a MySQL DB instance on Amazon RDS")
  # and avoids perpetual plan drift from RDS normalising "ON" to "1".
  parameter {
    name         = "require_secure_transport"
    value        = "1"
    apply_method = "immediate"
  }

  # Phase 3 (CKV_AWS_129): RDS only publishes the slow query log to CloudWatch
  # Logs when it is enabled and written to FILE (the RDS default is TABLE).
  parameter {
    name         = "slow_query_log"
    value        = "1"
    apply_method = "immediate"
  }

  parameter {
    name         = "long_query_time"
    value        = "2"
    apply_method = "immediate"
  }

  parameter {
    name         = "log_output"
    value        = "FILE"
    apply_method = "immediate"
  }

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-mysql84-params"
  })
}

# ---------------------------------------------------------------------------
# RDS MySQL Instance
# Assumption: The diagram shows a single RDS icon. Multi-AZ is enabled here
# as a best practice for production workloads. The standby replica resides
# in the private subnet of AZ B (10.0.4.0/24).
# ---------------------------------------------------------------------------

resource "aws_db_instance" "mysql" {
  identifier        = local.rds_identifier
  engine            = "mysql"
  engine_version    = "8.4"
  instance_class    = var.rds_instance_class
  allocated_storage = var.rds_allocated_storage
  storage_type      = "gp3"
  storage_encrypted = true
  # Phase 3: encrypt storage, automated backups and snapshots with the
  # project's customer managed key (rotation enabled) instead of aws/rds.
  kms_key_id = aws_kms_key.main.arn

  # Phase 3 (CKV_AWS_129): publish the error and slow query logs to the
  # pre-created, KMS-encrypted log groups with defined retention.
  enabled_cloudwatch_logs_exports = sort(tolist(local.rds_log_exports))

  db_name  = var.rds_db_name
  username = var.rds_username

  # Phase 1 (R1): RDS generates the master password and stores it in AWS
  # Secrets Manager; it is never written to Terraform state.
  manage_master_user_password = true

  # Phase 1 (CKV_AWS_161): allow IAM token authentication (password auth still works).
  iam_database_authentication_enabled = true

  # Phase 1 (CKV2_AWS_60): propagate tags to automated and final snapshots.
  copy_tags_to_snapshot = true

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  parameter_group_name   = aws_db_parameter_group.mysql.name

  # Multi-AZ for high availability (standby in AZ B private subnet)
  multi_az = true

  # Disable public accessibility — RDS is in private subnets only
  publicly_accessible = false

  # Automated backups
  backup_retention_period = 7
  backup_window           = "03:00-04:00"
  maintenance_window      = "Mon:04:00-Mon:05:00"

  # Enable enhanced monitoring
  monitoring_interval = 60
  monitoring_role_arn = aws_iam_role.rds_monitoring.arn

  # Phase 3 (decision D2 / CKV_AWS_354): Performance Insights is not supported
  # for RDS for MySQL on db.t3.micro, so it is disabled and its retention/KMS
  # settings are removed. Enhanced Monitoring (above) remains enabled.
  performance_insights_enabled = false

  # Enable automated minor version upgrades
  auto_minor_version_upgrade = true

  # Never run on (or fall back into) paid RDS Extended Support. If the major
  # version reaches end of standard support, RDS requires an upgrade instead
  # of silently billing Extended Support charges.
  engine_lifecycle_support = "open-source-rds-extended-support-disabled"

  # Prevent accidental deletion in production
  deletion_protection = var.environment == "prod" ? true : false

  # Snapshot on deletion for data safety
  skip_final_snapshot       = var.environment == "prod" ? false : true
  final_snapshot_identifier = var.environment == "prod" ? "${local.name_prefix}-mysql-final-snapshot" : null

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-mysql"
  })

  # Log groups must exist (with retention + KMS) before RDS starts exporting,
  # otherwise RDS creates them unencrypted with no expiry.
  depends_on = [aws_cloudwatch_log_group.rds]
}

# ---------------------------------------------------------------------------
# IAM Role for RDS Enhanced Monitoring
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "rds_monitoring_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "rds_monitoring" {
  name               = "${local.name_prefix}-rds-monitoring-role"
  assume_role_policy = data.aws_iam_policy_document.rds_monitoring_assume_role.json
  description        = "IAM role for RDS Enhanced Monitoring"

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  role       = aws_iam_role.rds_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

# ---------------------------------------------------------------------------
# Route 53 DNS Record (optional — created only when zone ID and domain are set)
# Assumption: The hosted zone must already exist in Route 53.
# ---------------------------------------------------------------------------

resource "aws_route53_record" "alb" {
  count = local.create_dns_record ? 1 : 0

  zone_id = var.route53_zone_id
  name    = var.domain_name
  type    = "A"

  alias {
    name                   = aws_lb.main.dns_name
    zone_id                = aws_lb.main.zone_id
    evaluate_target_health = true
  }
}

# ---------------------------------------------------------------------------
# Phase 3 — Encryption key, log storage and log delivery
# ---------------------------------------------------------------------------

# Customer managed key for RDS storage/backups and the RDS CloudWatch log
# groups. ($1/month + requests.) The account root statement keeps IAM-based
# administration (AWS default key policy); CloudWatch Logs may use the key
# only for this project's RDS log groups.
resource "aws_kms_key" "main" {
  description             = "${local.name_prefix} - RDS storage and RDS/WAF CloudWatch log groups"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableIAMPolicies"
        Effect    = "Allow"
        Principal = { AWS = "arn:${local.partition}:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "AllowCloudWatchLogsForRdsLogGroups"
        Effect    = "Allow"
        Principal = { Service = "logs.${var.aws_region}.amazonaws.com" }
        Action = [
          "kms:Encrypt*",
          "kms:Decrypt*",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:Describe*"
        ]
        Resource = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = [
              "arn:${local.partition}:logs:${var.aws_region}:${local.account_id}:log-group:/aws/rds/instance/${local.rds_identifier}/*",
              "arn:${local.partition}:logs:${var.aws_region}:${local.account_id}:log-group:${local.waf_log_group_name}"
            ]
          }
        }
      }
    ]
  })

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-kms"
  })
}

resource "aws_kms_alias" "main" {
  name          = "alias/${local.name_prefix}"
  target_key_id = aws_kms_key.main.key_id
}

# RDS log groups, pre-created so they are KMS-encrypted and expire.
resource "aws_cloudwatch_log_group" "rds" {
  for_each = local.rds_log_exports

  name              = "/aws/rds/instance/${local.rds_identifier}/${each.key}"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.main.arn

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-rds-${each.key}-logs"
  })
}

# Central log bucket for ALB access logs and VPC flow logs.
# SSE-S3 is used because ALB access logging supports only SSE-S3.
resource "aws_s3_bucket" "logs" {
  bucket = "${local.name_prefix}-logs-${local.account_id}-${var.aws_region}"

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-logs"
  })
}

resource "aws_s3_bucket_public_access_block" "logs" {
  bucket                  = aws_s3_bucket.logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "logs" {
  bucket = aws_s3_bucket.logs.id
  rule {
    object_ownership = "BucketOwnerEnforced" # ACLs disabled
  }
}

resource "aws_s3_bucket_versioning" "logs" {
  bucket = aws_s3_bucket.logs.id
  versioning_configuration {
    status = "Enabled" # protects log objects from overwrite/deletion
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Retention without storage-class transitions: log objects are small, so
# Glacier transition request and minimum-size charges would exceed savings.
resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    id     = "log-retention"
    status = "Enabled"

    filter {}

    expiration {
      days = var.log_retention_days
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.logs]
}

# Least-privilege bucket policy: TLS only; each log service may write only to
# its own prefix for this account, scoped by source ARN/account.
resource "aws_s3_bucket_policy" "logs" {
  bucket = aws_s3_bucket.logs.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.logs.arn, "${aws_s3_bucket.logs.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "AllowAlbAccessLogDelivery"
        Effect    = "Allow"
        Principal = { Service = "logdelivery.elasticloadbalancing.amazonaws.com" }
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.logs.arn}/${local.alb_log_prefix}/AWSLogs/${local.account_id}/*"
        Condition = {
          ArnLike = {
            "aws:SourceArn" = "arn:${local.partition}:elasticloadbalancing:${var.aws_region}:${local.account_id}:loadbalancer/*"
          }
        }
      },
      {
        Sid       = "AllowFlowLogDeliveryWrite"
        Effect    = "Allow"
        Principal = { Service = "delivery.logs.amazonaws.com" }
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.logs.arn}/${local.flow_log_prefix}/AWSLogs/${local.account_id}/*"
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = local.account_id
            "s3:x-amz-acl"      = "bucket-owner-full-control"
          }
          ArnLike = {
            "aws:SourceArn" = "arn:${local.partition}:logs:${var.aws_region}:${local.account_id}:*"
          }
        }
      },
      {
        Sid       = "AllowFlowLogDeliveryAclCheck"
        Effect    = "Allow"
        Principal = { Service = "delivery.logs.amazonaws.com" }
        Action    = ["s3:GetBucketAcl", "s3:ListBucket"]
        Resource  = aws_s3_bucket.logs.arn
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
          ArnLike = {
            "aws:SourceArn" = "arn:${local.partition}:logs:${var.aws_region}:${local.account_id}:*"
          }
        }
      }
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.logs]
}

# Phase 3 (CKV2_AWS_11): VPC flow logs (accepted + rejected traffic) to S3,
# which is cheaper than CloudWatch Logs ingestion and needs no IAM role.
resource "aws_flow_log" "vpc" {
  vpc_id                   = aws_vpc.main.id
  traffic_type             = "ALL"
  log_destination_type     = "s3"
  log_destination          = "${aws_s3_bucket.logs.arn}/${local.flow_log_prefix}/"
  max_aggregation_interval = 600

  destination_options {
    file_format        = "plain-text"
    per_hour_partition = true
  }

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-vpc-flow-log"
  })

  depends_on = [aws_s3_bucket_policy.logs]
}

# ---------------------------------------------------------------------------
# Phase 4 — Edge protection: AWS WAF on the internet-facing ALB
# (CKV2_AWS_28). AWS managed rule groups (no Marketplace subscriptions):
#   * Amazon IP reputation list            — block
#   * Known bad inputs (incl. Log4j RCE)   — block
#   * SQL injection rule set               — block
#   * Core rule set (OWASP-style)          — COUNT during tuning (variable)
#   * Per-IP rate limit                    — block
# ---------------------------------------------------------------------------

resource "aws_wafv2_web_acl" "main" {
  name        = "${local.name_prefix}-web-acl"
  description = "WAF for the ${local.name_prefix} public ALB"
  scope       = "REGIONAL"

  default_action {
    allow {}
  }

  rule {
    name     = "AWSManagedRulesAmazonIpReputationList"
    priority = 10

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesAmazonIpReputationList"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${local.name_prefix}-ip-reputation"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "AWSManagedRulesKnownBadInputsRuleSet"
    priority = 20

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${local.name_prefix}-known-bad-inputs"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "AWSManagedRulesSQLiRuleSet"
    priority = 30

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesSQLiRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${local.name_prefix}-sqli"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "AWSManagedRulesCommonRuleSet"
    priority = 40

    # COUNT while tuning (avoids false-positive outages, e.g. bodies > 8 KB);
    # switch var.waf_common_rule_set_count_mode to false to enforce blocking.
    override_action {
      dynamic "count" {
        for_each = var.waf_common_rule_set_count_mode ? [1] : []
        content {}
      }
      dynamic "none" {
        for_each = var.waf_common_rule_set_count_mode ? [] : [1]
        content {}
      }
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesCommonRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${local.name_prefix}-common"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "PerIpRateLimit"
    priority = 50

    action {
      block {}
    }

    statement {
      rate_based_statement {
        limit              = var.waf_rate_limit
        aggregate_key_type = "IP"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${local.name_prefix}-rate-limit"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${local.name_prefix}-web-acl"
    sampled_requests_enabled   = true
  }

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-web-acl"
  })
}

resource "aws_wafv2_web_acl_association" "alb" {
  resource_arn = aws_lb.main.arn
  web_acl_arn  = aws_wafv2_web_acl.main.arn
}

# WAF logging (CKV2_AWS_31) to a KMS-encrypted log group with retention.
resource "aws_cloudwatch_log_group" "waf" {
  name              = local.waf_log_group_name
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.main.arn

  tags = merge(local.common_tags, {
    Name = local.waf_log_group_name
  })
}

# Project-specific log resource policy so WAF does not create or extend the
# shared account-wide "AWSWAF-LOGS" policy. Scoped to this log group/account.
resource "aws_cloudwatch_log_resource_policy" "waf" {
  policy_name = "${local.name_prefix}-waf-logs"

  policy_document = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowWafLogDelivery"
        Effect    = "Allow"
        Principal = { Service = "delivery.logs.amazonaws.com" }
        Action    = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource  = "${aws_cloudwatch_log_group.waf.arn}:*"
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
          ArnLike = {
            "aws:SourceArn" = "arn:${local.partition}:logs:${var.aws_region}:${local.account_id}:*"
          }
        }
      }
    ]
  })
}

resource "aws_wafv2_web_acl_logging_configuration" "main" {
  resource_arn            = aws_wafv2_web_acl.main.arn
  log_destination_configs = [aws_cloudwatch_log_group.waf.arn]

  # Never store credentials or session tokens in WAF logs.
  redacted_fields {
    single_header {
      name = "authorization"
    }
  }

  redacted_fields {
    single_header {
      name = "cookie"
    }
  }

  # Cost control: keep only requests the WAF blocked or counted.
  logging_filter {
    default_behavior = "DROP"

    filter {
      behavior    = "KEEP"
      requirement = "MEETS_ANY"

      condition {
        action_condition {
          action = "BLOCK"
        }
      }

      condition {
        action_condition {
          action = "COUNT"
        }
      }
    }
  }

  depends_on = [aws_cloudwatch_log_resource_policy.waf]
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "vpc_id" {
  description = "ID of the VPC"
  value       = aws_vpc.main.id
}

output "vpc_cidr_block" {
  description = "CIDR block of the VPC"
  value       = aws_vpc.main.cidr_block
}

output "public_subnet_ids" {
  description = "IDs of the public subnets"
  value = {
    az_a = aws_subnet.public_az_a.id
    az_b = aws_subnet.public_az_b.id
  }
}

output "private_subnet_ids" {
  description = "IDs of the private subnets"
  value = {
    az_a = aws_subnet.private_az_a.id
    az_b = aws_subnet.private_az_b.id
  }
}

output "alb_dns_name" {
  description = "DNS name of the Application Load Balancer"
  value       = aws_lb.main.dns_name
}

output "alb_zone_id" {
  description = "Hosted zone ID of the Application Load Balancer (for Route 53 alias records)"
  value       = aws_lb.main.zone_id
}

output "alb_arn" {
  description = "ARN of the Application Load Balancer"
  value       = aws_lb.main.arn
}

output "web_instance_ids" {
  description = "EC2 instance IDs for the web servers"
  value = {
    az_a = aws_instance.web_az_a.id
    az_b = aws_instance.web_az_b.id
  }
}

output "web_instance_private_ips" {
  description = "Private IP addresses of the web server instances"
  value = {
    az_a = aws_instance.web_az_a.private_ip
    az_b = aws_instance.web_az_b.private_ip
  }
}

output "rds_endpoint" {
  description = "RDS MySQL endpoint (host:port)"
  value       = aws_db_instance.mysql.endpoint
  sensitive   = true
}

output "rds_port" {
  description = "RDS MySQL port"
  value       = aws_db_instance.mysql.port
}

output "rds_db_name" {
  description = "RDS initial database name"
  value       = aws_db_instance.mysql.db_name
}

output "route53_record_fqdn" {
  description = "FQDN of the Route 53 DNS record (if created)"
  value       = local.create_dns_record ? aws_route53_record.alb[0].fqdn : "Route 53 record not created — set route53_zone_id and domain_name variables"
}

output "application_url" {
  description = "Application URL (HTTPS only)"
  value       = local.create_dns_record ? "https://${var.domain_name}" : "https://${aws_lb.main.dns_name}"
}

output "log_bucket_name" {
  description = "S3 bucket holding ALB access logs (alb/) and VPC flow logs (vpc-flow-logs/)"
  value       = aws_s3_bucket.logs.id
}

output "waf_web_acl_arn" {
  description = "ARN of the WAF web ACL protecting the ALB"
  value       = aws_wafv2_web_acl.main.arn
}

output "kms_key_arn" {
  description = "Customer managed KMS key for RDS storage and RDS CloudWatch log groups"
  value       = aws_kms_key.main.arn
}

output "rds_master_user_secret_arn" {
  description = "ARN of the Secrets Manager secret holding the RDS master credentials"
  value       = aws_db_instance.mysql.master_user_secret[0].secret_arn
}

output "security_group_ids" {
  description = "Security group IDs for each tier"
  value = {
    alb = aws_security_group.alb.id
    web = aws_security_group.web.id
    rds = aws_security_group.rds.id
  }
}