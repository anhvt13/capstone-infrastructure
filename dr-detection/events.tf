locals {
  # State changes of this project's alarms only. Other alarms in the account are ignored.
  detection_event_pattern = jsonencode({
    source        = ["aws.cloudwatch"]
    "detail-type" = ["CloudWatch Alarm State Change"]
    detail = {
      alarmName = [{ prefix = "capstone-dr-" }]
    }
  })
}

# =====================
# Archive, for replay
# =====================
resource "aws_cloudwatch_event_archive" "detection" {
  name             = "capstone-dr-detection-archive"
  description      = "Detection alarm events, kept for replay"
  event_source_arn = data.aws_cloudwatch_event_bus.default.arn
  event_pattern    = local.detection_event_pattern
  retention_days   = 90
}

# =====================
# Audit log
# =====================
resource "aws_cloudwatch_log_group" "detection_audit" {
  name              = "/aws/events/capstone-dr-detection"
  retention_in_days = 90
  tags              = var.tags
}

data "aws_iam_policy_document" "detection_audit" {
  statement {
    sid       = "AllowEventBridge"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.detection_audit.arn}:*"]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com", "delivery.logs.amazonaws.com"]
    }
  }
}

resource "aws_cloudwatch_log_resource_policy" "detection_audit" {
  policy_name     = "capstone-dr-detection-audit"
  policy_document = data.aws_iam_policy_document.detection_audit.json
}

resource "aws_cloudwatch_event_rule" "detection_audit" {
  name          = "capstone-dr-detection-audit"
  description   = "Records every detection alarm state change in the audit log"
  event_pattern = local.detection_event_pattern
  tags          = var.tags
}

resource "aws_cloudwatch_event_target" "detection_audit" {
  rule = aws_cloudwatch_event_rule.detection_audit.name
  arn  = aws_cloudwatch_log_group.detection_audit.arn

  # Without the policy, EventBridge cannot write to the log group.
  depends_on = [aws_cloudwatch_log_resource_policy.detection_audit]
}
