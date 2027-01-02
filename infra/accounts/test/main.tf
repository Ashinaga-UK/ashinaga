provider "aws" {
  region = var.aws_region
}

# ECR Repository for API
module "api_ecr" {
  source = "../../modules/ecr_repository"

  repository_name = "${var.project_name}-api-${var.environment}"
  environment     = var.environment
}

# Database password stored in AWS Secrets Manager
module "db_password" {
  source = "../../modules/secrets_manager"

  secret_name_prefix = "${var.project_name}-db-password-${var.environment}-"
  description        = "Database password for ${var.project_name} ${var.environment} environment"
  environment        = var.environment
  password_length    = 32

  additional_tags = {
    Purpose = "Database"
    Service = "PostgreSQL"
  }
}

# Better Auth secret stored in AWS Secrets Manager
module "better_auth_secret" {
  source = "../../modules/secrets_manager"

  secret_name_prefix = "${var.project_name}-auth-secret-${var.environment}-"
  description        = "Better Auth secret for ${var.project_name} ${var.environment} environment"
  environment        = var.environment
  password_length    = 64 # Longer for auth secret

  additional_tags = {
    Purpose = "Authentication"
    Service = "BetterAuth"
  }
}

# Resend API Key stored in AWS Secrets Manager
module "resend_api_key" {
  source = "../../modules/secrets_manager"

  secret_name_prefix = "${var.project_name}-resend-api-key-${var.environment}-"
  description        = "Resend API key for ${var.project_name} ${var.environment} environment"
  environment        = var.environment
  password_length    = 32

  additional_tags = {
    Purpose = "EmailService"
    Service = "Resend"
  }
}

# Cron bearer for ASH-86 notification jobs
module "notification_cron_secret" {
  source = "../../modules/secrets_manager"

  secret_name_prefix = "${var.project_name}-notification-cron-secret-${var.environment}-"
  description        = "Cron secret for notification jobs in ${var.project_name} ${var.environment}"
  environment        = var.environment
  password_length    = 32

  additional_tags = {
    Purpose = "NotificationJobs"
    Service = "API"
  }
}

# S3 Bucket for Scholar Data
module "scholar_data_bucket" {
  source = "../../modules/s3_bucket"

  bucket_name       = "${var.project_name}-scholar-data-${var.environment}"
  environment       = var.environment
  enable_versioning = true
  lifecycle_days    = 90
  cors_allowed_origins = [
    "https://staff-test.ashinaga-uk.org",
    "https://scholar-test.ashinaga-uk.org",
    "http://localhost:*",
  ]
}

# VPC and networking
module "vpc" {
  source = "../../modules/vpc"

  additional_tags = {
    Project = var.project_name
  }
}

module "private_data_plane" {
  source = "../../modules/private_data_plane"

  project_name               = var.project_name
  environment                = var.environment
  aws_region                 = var.aws_region
  vpc_id                     = module.vpc.vpc_id
  vpc_cidr_block             = module.vpc.vpc_cidr_block
  public_subnet_ids          = module.vpc.subnet_ids
  private_subnet_cidrs       = var.private_subnet_cidrs
  create_s3_gateway_endpoint = true
  github_actions_role_name   = var.github_actions_role_name
}

# Security group for RDS
resource "aws_security_group" "rds" {
  name_prefix = "${var.project_name}-rds-${var.environment}-"
  vpc_id      = module.vpc.vpc_id

  # Ingress is managed by the rules below. Leave this argument unset:
  # ingress = [] revokes every ingress rule on each apply.

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name        = "${var.project_name}-rds-${var.environment}"
    Environment = var.environment
  }
}

module "rds_public_ingress" {
  source = "../../modules/rds_public_ingress"

  security_group_id = aws_security_group.rds.id
  cidr_blocks       = var.db_ingress_cidr_blocks
  locked            = var.lock_database_network
}

import {
  for_each = module.rds_public_ingress.adopted_rule_ids
  to       = module.rds_public_ingress.aws_vpc_security_group_ingress_rule.rds_public[each.key]
  id       = each.value
}

resource "terraform_data" "rds_public_ingress_adoption" {
  lifecycle {
    precondition {
      condition     = var.lock_database_network || length(module.rds_public_ingress.duplicate_public_cidrs) == 0
      error_message = "More than one public 5432 rule matches a configured CIDR. Refusing to guess which sgr- id to adopt."
    }

    precondition {
      condition     = var.lock_database_network || length(module.rds_public_ingress.unadopted_rule_ids) == 0
      error_message = "A public 5432 rule on this security group was not adopted into rds_public. Refusing to create a second one."
    }
  }
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_connector" {
  count = var.lock_database_network ? 1 : 0

  security_group_id            = aws_security_group.rds.id
  referenced_security_group_id = module.private_data_plane.connector_security_group_id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  description                  = "App Runner VPC connector"
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_migration" {
  count = var.lock_database_network ? 1 : 0

  security_group_id            = aws_security_group.rds.id
  referenced_security_group_id = module.private_data_plane.migration_security_group_id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  description                  = "In-VPC database tasks"
}

# DB subnet group
resource "aws_db_subnet_group" "postgres" {
  name       = "${var.project_name}-db-subnet-group-${var.environment}"
  subnet_ids = module.vpc.subnet_ids

  tags = {
    Name        = "${var.project_name}-db-subnet-group-${var.environment}"
    Environment = var.environment
  }
}

# RDS PostgreSQL instance
resource "aws_db_instance" "postgres" {
  identifier            = "${var.project_name}-postgres-${var.environment}"
  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_max_allocated_storage
  storage_type          = "gp3"
  engine                = "postgres"
  engine_version        = "17"
  instance_class        = var.db_instance_class
  db_name               = var.db_name
  username              = var.db_username
  password              = module.db_password.secret_value
  publicly_accessible   = var.lock_database_network ? false : var.publicly_accessible

  # Encryption at rest cannot be switched on in place. It is turned on by
  # restoring an encrypted snapshot copy under this identifier: see
  # infra/scripts/encrypt-rds.sh. Changing storage_encrypted forces a new instance.
  storage_encrypted           = var.db_storage_encrypted
  snapshot_identifier         = var.db_restore_snapshot_identifier
  apply_immediately           = var.apply_db_changes_immediately
  allow_major_version_upgrade = true

  vpc_security_group_ids = [aws_security_group.rds.id]
  db_subnet_group_name   = aws_db_subnet_group.postgres.name

  backup_retention_period = var.backup_retention_period
  backup_window           = "03:00-04:00"
  maintenance_window      = "sun:04:00-sun:05:00"

  skip_final_snapshot      = var.skip_final_snapshot
  deletion_protection      = var.enable_deletion_protection
  delete_automated_backups = true # Delete backups immediately on destroy

  # Proper lifecycle management
  lifecycle {
    ignore_changes = [
      password,            # Don't recreate if password changes
      snapshot_identifier, # Only read at create; never replace the restored instance over it
      engine_version,      # RDS applies minor upgrades itself; bump major versions deliberately
    ]
  }

  # Add longer timeout for destroy operations
  timeouts {
    create = "40m"
    update = "80m"
    delete = "60m" # Increased to 60 minutes for destroy
  }

  # Ensure proper cleanup order
  depends_on = [
    aws_db_subnet_group.postgres,
    aws_security_group.rds
  ]

  tags = {
    Name        = "${var.project_name}-postgres-${var.environment}"
    Environment = var.environment
  }
}

# Push a Hello World Docker image to ECR only once during initial setup
# This provides a working image for App Runner to start with
# GitHub Actions will push the real API images for subsequent deployments
resource "null_resource" "push_initial_image" {
  depends_on = [module.api_ecr]

  provisioner "local-exec" {
    command = <<-EOT
      set -e  # Exit on any error
      
      # Get repository details
      REPO_URI="${module.api_ecr.repository_url}"
      REGION="${var.aws_region}"
      
      echo "Checking if image already exists in $REPO_URI"
      
      # Check if an image with 'latest' tag already exists
      if aws ecr describe-images --repository-name ${module.api_ecr.repository_name} --region $REGION --image-ids imageTag=latest >/dev/null 2>&1; then
        echo "Image with 'latest' tag already exists in ECR. Skipping Hello World image push."
        echo "This means GitHub Actions or another process has already pushed a real image."
        exit 0
      fi
      
      echo "No 'latest' image found. Building and pushing Hello World API to $REPO_URI"
      
      # Check if Docker is running
      if ! docker info >/dev/null 2>&1; then
        echo "ERROR: Docker is not running. Please start Docker Desktop."
        exit 1
      fi
      
      # Login to ECR
      echo "Logging in to ECR..."
      aws ecr get-login-password --region $REGION | docker login --username AWS --password-stdin $REPO_URI
      
      # Navigate to hello-world directory
      cd "${path.module}/../../scripts/hello-world"
      
      # Build the hello world Docker image for linux/amd64 (App Runner requirement)
      echo "Building Hello World API Docker image for linux/amd64..."
      docker build --platform linux/amd64 -t hello-world-api .
      
      echo "Tagging image for ECR..."
      docker tag hello-world-api $REPO_URI:latest
      
      echo "Pushing to ECR..."
      docker push $REPO_URI:latest
      
      echo "SUCCESS: Pushed Hello World API to $REPO_URI:latest"
      
      # Verify the image was pushed
      aws ecr describe-images --repository-name ${module.api_ecr.repository_name} --region $REGION --query 'imageDetails[0].imageTags' --output text
    EOT
  }

  # Only trigger once when ECR repository is created - never rebuild after that
  triggers = {
    ecr_repository_url = module.api_ecr.repository_url
  }
}

# App Runner Service for API
module "api_app_runner" {
  source     = "../../modules/app_runner_service"
  depends_on = [aws_db_instance.postgres, null_resource.push_initial_image, module.private_data_plane]

  service_name       = "${var.project_name}-api-${var.environment}"
  image_identifier   = "${module.api_ecr.repository_url}:latest"
  environment        = var.environment
  port               = var.app_runner_port
  cpu                = var.app_runner_cpu
  memory             = var.app_runner_memory
  vpc_connector_name = "${var.project_name}-api-${var.environment}"
  subnet_ids         = module.private_data_plane.private_subnet_ids
  security_group_ids = [module.private_data_plane.connector_security_group_id]

  # S3 access policy for scholar data
  additional_policy_arns = [module.scholar_data_bucket.s3_access_policy_arn]

  env_vars = {
    NODE_ENV    = "test"
    PORT        = tostring(var.app_runner_port)
    DB_HOST     = aws_db_instance.postgres.address
    DB_PORT     = tostring(aws_db_instance.postgres.port)
    DB_NAME     = aws_db_instance.postgres.db_name
    DB_USER     = aws_db_instance.postgres.username
    DB_SSL      = "true"
    DB_PASSWORD = module.db_password.secret_value

    # Better Auth Configuration
    BETTER_AUTH_SECRET = module.better_auth_secret.secret_value
    BETTER_AUTH_URL    = "https://api-test.ashinaga-uk.org"

    # Staff, scholar, and local dev. The API allows any http://localhost port while
    # NODE_ENV is not production. It does not trust *.vercel.app unless the pattern below is set.
    CORS_ORIGINS = "https://staff-test.ashinaga-uk.org,https://scholar-test.ashinaga-uk.org,http://localhost:4001,http://localhost:4002"

    # Optional. Full-origin regex for this Vercel team's preview hosts. Honoured only
    # when NODE_ENV=test. Empty rejects every *.vercel.app origin. The deploy workflow
    # overwrites this from the GitHub test environment variable of the same name.
    VERCEL_PREVIEW_ORIGIN_PATTERN = ""

    # Email Configuration
    RESEND_API_KEY                    = module.resend_api_key.secret_value
    EMAIL_FROM                        = "noreply@ashinaga-uk.org"
    CRON_SECRET                       = module.notification_cron_secret.secret_value
    NOTIFICATION_REMINDER_DAYS        = "2"
    NOTIFICATION_INACTIVITY_DAYS      = "14"
    NOTIFICATION_MONTHLY_DAY          = "1"
    NOTIFICATION_ACTIVITY_TOUCH_HOURS = "6"
    NOTIFICATION_STAFF_DIGEST_WEEKDAY = "1"

    # Frontend URLs
    STAFF_APP_URL   = "https://staff-test.ashinaga-uk.org"
    SCHOLAR_APP_URL = "https://scholar-test.ashinaga-uk.org"

    # S3 Configuration
    S3_BUCKET_NAME = module.scholar_data_bucket.bucket_name
    AWS_REGION     = var.aws_region
  }
}

# App Runner Custom Domain Association
# This creates the association between App Runner and the custom domain
# You'll need to add the CNAME record in your DNS provider (Cloudflare/Route53)
resource "aws_apprunner_custom_domain_association" "api" {
  domain_name = "api-test.ashinaga-uk.org"
  service_arn = module.api_app_runner.service_arn
}
