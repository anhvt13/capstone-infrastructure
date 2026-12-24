# System health check: the primary has not answered a healthy /driver/health for 5 minutes in a row.
# It has no actions of its own. The composite alarm below notifies.
resource "aws_cloudwatch_metric_alarm" "system_health_check" {
  alarm_name          = "capstone-dr-system-health-check"
  alarm_description   = "The primary (ap-southeast-1) database path has failed every health check in the evaluation window."
  namespace           = local.metric_namespace
  metric_name         = "PrimaryDeepHealthy"
  dimensions          = { Target = local.metric_target }
  statistic           = "Minimum"
  period              = 60
  evaluation_periods  = var.confirmed_evaluation_periods
  datapoints_to_alarm = var.confirmed_evaluation_periods
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  # A silent health check is a detector problem, never an outage.
  treat_missing_data = "notBreaching"
  tags               = var.tags
}

# CONFIRMED: the hand-off to Phase 2, which listens for this alarm name on the default event bus.
# It has one child today, so more checks can be added to the rule without changing Phase 2.
resource "aws_cloudwatch_composite_alarm" "confirmed" {
  alarm_name        = "capstone-dr-primary-db-outage-confirmed"
  alarm_description = "Primary (ap-southeast-1) database path is down as seen from Tokyo. Check the app tier (ECS, Valkey, Cognito) before promoting. Phase 2 hand-off."
  alarm_rule        = "ALARM(\"${aws_cloudwatch_metric_alarm.system_health_check.alarm_name}\")"
  actions_enabled   = var.detection_enabled
  alarm_actions     = [aws_sns_topic.dr_alerts.arn]
  ok_actions        = [aws_sns_topic.dr_alerts.arn]
  tags              = var.tags

  # Alarm actions fail until the topic accepts messages from CloudWatch.
  depends_on = [aws_sns_topic_policy.dr_alerts]
}
