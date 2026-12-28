output "runbook_name" {
  description = "Name of the promotion runbook, for manual starts"
  value       = aws_ssm_document.promote_database.name
}

output "start_rule_arn" {
  description = "ARN of the rule that starts the runbook, for event replays"
  value       = aws_cloudwatch_event_rule.start_promotion.arn
}

output "approver_policy_arn" {
  description = "ARN of the policy to attach to the approver role"
  value       = aws_iam_policy.approver.arn
}
