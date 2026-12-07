variable "aws_region" {
  type        = string
  description = "AWS region to deploy resources into"
  default     = "us-east-1"
}

variable "table_name" {
  type        = string
  description = "Generic table name to monitor"
  default     = "Table_Transactions"
}

variable "database_name" {
  type        = string
  description = "Athena/Glue database name containing the table"
  default     = "analytics_db"
}

variable "timestamp_column" {
  type        = string
  description = "Timestamp column name in the monitored table"
  default     = "created_at"
}

variable "athena_workgroup" {
  type        = string
  description = "Athena workgroup to use for queries"
  default     = "primary"
}

variable "anthropic_api_key" {
  type        = string
  description = "Anthropic API Key for Claude diagnosis (stored in SSM Parameter Store)"
  sensitive   = true
  default     = ""
}

variable "langfuse_secret_key" {
  type        = string
  description = "Langfuse Secret Key for LLM observability and tracing"
  sensitive   = true
  default     = ""
}

variable "langfuse_public_key" {
  type        = string
  description = "Langfuse Public Key"
  default     = ""
}

variable "langfuse_base_url" {
  type        = string
  description = "Langfuse API host URL"
  default     = "https://us.cloud.langfuse.com"
}

variable "cron_schedule" {
  type        = string
  description = "Cron expression for EventBridge trigger (default: 15 past every hour)"
  default     = "cron(15 * * * ? *)"
}

variable "ops_notification_email" {
  type        = string
  description = "Email address for Ops alert topic subscription"
  default     = ""
}

variable "manager_notification_email" {
  type        = string
  description = "Email address for Manager escalation topic subscription"
  default     = ""
}
