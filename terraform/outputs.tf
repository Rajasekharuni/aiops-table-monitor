output "lambda_function_name" {
  description = "Name of the AIOps Lambda function"
  value       = aws_lambda_function.monitor.function_name
}

output "ops_alerts_sns_topic_arn" {
  description = "ARN of the SNS topic for Ops Level 1 alerts"
  value       = aws_sns_topic.ops_alerts.arn
}

output "manager_escalations_sns_topic_arn" {
  description = "ARN of the SNS topic for Level 2 escalations"
  value       = aws_sns_topic.manager_escalations.arn
}

output "ssm_state_parameter_name" {
  description = "Name of the SSM parameter tracking consecutive outages"
  value       = aws_ssm_parameter.state.name
}
