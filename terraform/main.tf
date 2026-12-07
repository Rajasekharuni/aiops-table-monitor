terraform {
  required_version = ">= 1.3.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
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

data "aws_caller_identity" "current" {}

locals {
  name_prefix = "aiops-${lower(var.table_name)}"
}

# -----------------------------------------------------------------------------
# S3 Bucket for Athena Results
# -----------------------------------------------------------------------------
resource "aws_s3_bucket" "athena_results" {
  bucket        = "${local.name_prefix}-athena-${data.aws_caller_identity.current.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "athena_results" {
  bucket = aws_s3_bucket.athena_results.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# -----------------------------------------------------------------------------
# SNS Topics
# -----------------------------------------------------------------------------
resource "aws_sns_topic" "ops_alerts" {
  name = "${local.name_prefix}-alerts"
}

resource "aws_sns_topic" "manager_escalations" {
  name = "${local.name_prefix}-escalations"
}

resource "aws_sns_topic_subscription" "ops_email" {
  count     = var.ops_notification_email != "" ? 1 : 0
  topic_arn = aws_sns_topic.ops_alerts.arn
  protocol  = "email"
  endpoint  = var.ops_notification_email
}

resource "aws_sns_topic_subscription" "manager_email" {
  count     = var.manager_notification_email != "" ? 1 : 0
  topic_arn = aws_sns_topic.manager_escalations.arn
  protocol  = "email"
  endpoint  = var.manager_notification_email
}

# -----------------------------------------------------------------------------
# SSM Parameter Store
# -----------------------------------------------------------------------------
resource "aws_ssm_parameter" "state" {
  name  = "/aiops/${lower(var.table_name)}/state"
  type  = "String"
  value = jsonencode({
    status               = "OK"
    consecutive_breaches = 0
    incident_started_at  = null
  })

  lifecycle {
    ignore_changes = [value]
  }
}

resource "aws_ssm_parameter" "anthropic_key" {
  count = var.anthropic_api_key != "" ? 1 : 0
  name  = "/aiops/anthropic-api-key"
  type  = "SecureString"
  value = var.anthropic_api_key
}

resource "aws_ssm_parameter" "langfuse_secret" {
  count = var.langfuse_secret_key != "" ? 1 : 0
  name  = "/aiops/langfuse-secret-key"
  type  = "SecureString"
  value = var.langfuse_secret_key
}

# -----------------------------------------------------------------------------
# IAM Role & Policies for Lambda
# -----------------------------------------------------------------------------
resource "aws_iam_role" "lambda_role" {
  name = "${local.name_prefix}-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action    = "sts:AssumeRole"
        Effect    = "Allow"
        Principal = { Service = "lambda.amazonaws.com" }
      }
    ]
  })
}

resource "aws_iam_role_policy" "lambda_policy" {
  name = "${local.name_prefix}-policy"
  role = aws_iam_role.lambda_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents",
          "logs:FilterLogEvents"
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ssm:GetParameter",
          "ssm:PutParameter"
        ]
        Resource = [
          aws_ssm_parameter.state.arn,
          "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/aiops/anthropic-api-key",
          "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/aiops/langfuse-secret-key"
        ]
      },
      {
        Effect = "Allow"
        Action = ["sns:Publish"]
        Resource = [
          aws_sns_topic.ops_alerts.arn,
          aws_sns_topic.manager_escalations.arn
        ]
      },
      {
        Effect = "Allow"
        Action = [
          "athena:StartQueryExecution",
          "athena:GetQueryExecution",
          "athena:GetQueryResults"
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "glue:GetTable",
          "glue:GetPartitions",
          "glue:GetDatabase"
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "s3:GetBucketLocation",
          "s3:GetObject",
          "s3:ListBucket",
          "s3:PutObject"
        ]
        Resource = [
          aws_s3_bucket.athena_results.arn,
          "${aws_s3_bucket.athena_results.arn}/*"
        ]
      }
    ]
  })
}

# -----------------------------------------------------------------------------
# Lambda Packaging & Function
# -----------------------------------------------------------------------------
data "archive_file" "lambda_zip" {
  type        = "zip"
  source_dir  = "${path.module}/../lambda"
  output_path = "${path.module}/build/lambda.zip"
}

resource "aws_lambda_function" "monitor" {
  function_name = "${local.name_prefix}-monitor"
  role          = aws_iam_role.lambda_role.arn
  handler       = "monitor.lambda_handler"
  runtime       = "python3.11"
  timeout       = 120
  memory_size   = 256

  filename         = data.archive_file.lambda_zip.output_path
  source_code_hash = data.archive_file.lambda_zip.output_base64sha256

  environment {
    variables = {
      TABLE_NAME                = var.table_name
      DATABASE_NAME             = var.database_name
      TIMESTAMP_COLUMN          = var.timestamp_column
      ATHENA_WORKGROUP          = var.athena_workgroup
      ATHENA_OUTPUT_S3          = "s3://${aws_s3_bucket.athena_results.id}/"
      SSM_STATE_PARAM           = aws_ssm_parameter.state.name
      SSM_API_KEY_PARAM         = "/aiops/anthropic-api-key"
      SSM_LANGFUSE_SECRET_PARAM = "/aiops/langfuse-secret-key"
      LANGFUSE_PUBLIC_KEY       = var.langfuse_public_key
      LANGFUSE_BASE_URL         = var.langfuse_base_url
      SNS_ALERT_TOPIC_ARN       = aws_sns_topic.ops_alerts.arn
      SNS_ESCALATE_TOPIC_ARN    = aws_sns_topic.manager_escalations.arn
      THRESHOLD_MIN_RECORDS     = "0"
      ESCALATION_HOURS          = "2"
    }
  }
}

# -----------------------------------------------------------------------------
# EventBridge Hourly Trigger
# -----------------------------------------------------------------------------
resource "aws_cloudwatch_event_rule" "hourly" {
  name                = "${local.name_prefix}-hourly-rule"
  schedule_expression = var.cron_schedule
  description         = "Triggers AIOps monitor for ${var.table_name}"
}

resource "aws_cloudwatch_event_target" "lambda_target" {
  rule      = aws_cloudwatch_event_rule.hourly.name
  target_id = "TriggerMonitorLambda"
  arn       = aws_lambda_function.monitor.arn
}

resource "aws_lambda_permission" "allow_eventbridge" {
  statement_id  = "AllowExecutionFromEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.monitor.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.hourly.arn
}
