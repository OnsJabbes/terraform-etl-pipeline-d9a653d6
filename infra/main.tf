
# ─────────────────────────────────────────────────────────────────────────────
# Remote backend — state stored in S3, locking via DynamoDB
# (Provisioned by the bootstrap/ folder)
# ─────────────────────────────────────────────────────────────────────────────
terraform {
  backend "s3" {
    bucket         = "tfstate-etl-pipeline-2o1awxvn"
    key            = "infra/terraform.tfstate"
    region         = "us-east-1"
    dynamodb_table = "tflock-etl-pipeline-2o1awxvn"
    encrypt        = true
  }
}

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

resource "random_string" "suffix" {
  length  = 18
  upper   = false
  special = false
}

locals {
  random_suffix       = random_string.suffix.result
  scripts_bucket_name = "${var.name_prefix}-scripts-${local.random_suffix}"
  output_bucket_name  = "${var.name_prefix}-output-${local.random_suffix}"
  glue_job_name       = "${var.name_prefix}-glue-${local.random_suffix}"
  rds_identifier      = "${var.name_prefix}-rds-${local.random_suffix}"
  vpc_name            = "${var.name_prefix}-vpc-${local.random_suffix}"
  sg_name             = "${var.name_prefix}-sg-${local.random_suffix}"
  iam_role_name       = "${var.name_prefix}-glue-role-${local.random_suffix}"
  db_username         = var.db_username
  db_password         = var.db_password
}

resource "aws_vpc" "main" {
  cidr_block           = "10.20.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = local.vpc_name
  }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "${var.name_prefix}-igw-${local.random_suffix}"
  }
}

resource "aws_subnet" "public_a" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.20.1.0/24"
  availability_zone       = "${data.aws_region.current.name}a"
  map_public_ip_on_launch = true

  tags = {
    Name = "${var.name_prefix}-public-a-${local.random_suffix}"
  }
}

resource "aws_subnet" "private_a" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.20.11.0/24"
  availability_zone = "${data.aws_region.current.name}a"

  tags = {
    Name = "${var.name_prefix}-private-a-${local.random_suffix}"
  }
}

resource "aws_subnet" "private_b" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.20.12.0/24"
  availability_zone = "${data.aws_region.current.name}b"

  tags = {
    Name = "${var.name_prefix}-private-b-${local.random_suffix}"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = {
    Name = "${var.name_prefix}-public-rt-${local.random_suffix}"
  }
}

resource "aws_route_table_association" "public_a" {
  subnet_id      = aws_subnet.public_a.id
  route_table_id = aws_route_table.public.id
}

resource "aws_db_subnet_group" "main" {
  name       = "${var.name_prefix}-dbsubnet-${local.random_suffix}"
  subnet_ids = [aws_subnet.private_a.id, aws_subnet.private_b.id]

  tags = {
    Name = "${var.name_prefix}-dbsubnet-${local.random_suffix}"
  }
}

resource "aws_security_group" "etl" {
  name        = local.sg_name
  description = "ETL security group"
  vpc_id      = aws_vpc.main.id

  tags = {
    Name = local.sg_name
  }
}

resource "aws_vpc_security_group_egress_rule" "etl_all" {
  security_group_id = aws_security_group.etl.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_glue" {
  security_group_id            = aws_security_group.etl.id
  referenced_security_group_id = aws_security_group.etl.id
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
}

resource "aws_s3_bucket" "scripts" {
  bucket        = local.scripts_bucket_name
  force_destroy = true

  tags = {
    Name = local.scripts_bucket_name
  }
}

resource "aws_s3_bucket" "output" {
  bucket        = local.output_bucket_name
  force_destroy = true

  tags = {
    Name = local.output_bucket_name
  }
}

resource "aws_s3_bucket_versioning" "scripts" {
  bucket = aws_s3_bucket.scripts.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_versioning" "output" {
  bucket = aws_s3_bucket.output.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "scripts" {
  bucket = aws_s3_bucket.scripts.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "output" {
  bucket = aws_s3_bucket.output.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "local_file" "glue_test_script" {
  filename = "${path.module}/glue_test_script.py"
  content  = <<EOF
print("Hello from TEST script")
EOF
}

resource "aws_s3_object" "glue_test_script" {
  bucket       = aws_s3_bucket.scripts.id
  key          = "scripts/glue_test_script.py"
  source       = local_file.glue_test_script.filename
  content_type = "text/x-python"
}

resource "aws_iam_role" "glue" {
  name = local.iam_role_name

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "sts:AssumeRole"
        Principal = {
          Service = "glue.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "glue_service" {
  role       = aws_iam_role.glue.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSGlueServiceRole"
}

resource "aws_iam_role_policy_attachment" "glue_admin" {
  role       = aws_iam_role.glue.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

resource "aws_iam_role_policy" "glue_s3_rds" {
  name = "${var.name_prefix}-glue-inline-${local.random_suffix}"
  role = aws_iam_role.glue.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:*"
        ]
        Resource = [
          aws_s3_bucket.scripts.arn,
          "${aws_s3_bucket.scripts.arn}/*",
          aws_s3_bucket.output.arn,
          "${aws_s3_bucket.output.arn}/*"
        ]
      },
      {
        Effect = "Allow"
        Action = [
          "rds:*",
          "ec2:*",
          "logs:*",
          "cloudwatch:*"
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_db_instance" "main" {
  identifier                      = local.rds_identifier
  allocated_storage               = 20
  engine                          = "mysql"
  engine_version                  = "8.0"
  instance_class                  = var.db_instance_class
  db_name                         = var.db_name
  username                        = local.db_username
  password                        = local.db_password
  db_subnet_group_name            = aws_db_subnet_group.main.name
  vpc_security_group_ids          = [aws_security_group.etl.id]
  publicly_accessible             = false
  skip_final_snapshot             = true
  apply_immediately               = true
  auto_minor_version_upgrade      = true
  backup_retention_period         = 0
  storage_encrypted               = true
  deletion_protection             = false
  multi_az                        = false
  performance_insights_enabled    = false
  enabled_cloudwatch_logs_exports = ["error", "general", "slowquery"]

  tags = {
    Name = local.rds_identifier
  }
}

resource "aws_glue_job" "etl" {
  name              = local.glue_job_name
  role_arn          = aws_iam_role.glue.arn
  glue_version      = "5.0"
  number_of_workers = 2
  worker_type       = "G.1X"
  timeout           = 60
  max_retries       = 0
  connections       = []

  command {
    name            = "glueetl"
    script_location = "s3://${aws_s3_bucket.scripts.bucket}/${aws_s3_object.glue_test_script.key}"
    python_version  = "3"
  }

  default_arguments = {
    "--job-language"                     = "python"
    "--TempDir"                          = "s3://${aws_s3_bucket.scripts.bucket}/temp/"
    "--enable-continuous-cloudwatch-log" = "true"
    "--enable-metrics"                   = ""
    "--enable-auto-scaling"              = "true"
    "--additional-python-modules"        = "pymysql"
    "--source_rds_endpoint"              = aws_db_instance.main.address
    "--source_rds_port"                  = tostring(aws_db_instance.main.port)
    "--source_rds_db_name"               = aws_db_instance.main.db_name
    "--target_s3_output_bucket"          = aws_s3_bucket.output.bucket
  }

  execution_property {
    max_concurrent_runs = 1
  }

  depends_on = [
    aws_iam_role_policy_attachment.glue_service,
    aws_iam_role_policy_attachment.glue_admin,
    aws_iam_role_policy.glue_s3_rds,
    aws_s3_object.glue_test_script,
    aws_db_instance.main,
    aws_vpc_security_group_ingress_rule.rds_from_glue,
    aws_vpc_security_group_egress_rule.etl_all
  ]
}
