# Consumed by Phase 2, the promotion runbook.
output "confirmed_alarm_name" {
  description = "Name of the CONFIRMED alarm that Phase 2 listens for"
  value       = aws_cloudwatch_composite_alarm.confirmed.alarm_name
}

output "confirmed_alarm_arn" {
  description = "ARN of the CONFIRMED alarm"
  value       = aws_cloudwatch_composite_alarm.confirmed.arn
}

output "signal_alarm_names" {
  description = "Alarms behind CONFIRMED, for the Phase 2 preflight"
  value = {
    system_health_check = aws_cloudwatch_metric_alarm.system_health_check.alarm_name
  }
}

output "dr_alerts_topic_arn" {
  description = "ARN of the shared DR alert topic"
  value       = aws_sns_topic.dr_alerts.arn
}

output "detection_archive_arn" {
  description = "ARN of the detection event archive, for replay"
  value       = aws_cloudwatch_event_archive.detection.arn
}

output "health_check_function_name" {
  description = "Name of the health-check function, for drills and break-glass"
  value       = aws_lambda_function.primary_health_check.function_name
}
