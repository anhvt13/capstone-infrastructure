# Automation history lasts 30 days. This keeps run and step status changes for 90.
locals {
  promotion_event_pattern = jsonencode({
    source = ["aws.ssm"]
    "detail-type" = [
      "EC2 Automation Execution Status-change Notification",
      "EC2 Automation Step Status-change Notification",
    ]
    detail = {
      Definition = [local.document_name]
    }
  })
}

resource "aws_cloudwatch_log_group" "promotion_audit" {
  name              = "/aws/events/capstone-dr-promotion"
  retention_in_days = 90
  tags              = var.tags
}

data "aws_iam_policy_document" "promotion_audit" {
  statement {
    sid       = "AllowEventBridge"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.promotion_audit.arn}:*"]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com", "delivery.logs.amazonaws.com"]
    }
  }
}

resource "aws_cloudwatch_log_resource_policy" "promotion_audit" {
  policy_name     = "capstone-dr-promotion-audit"
  policy_document = data.aws_iam_policy_document.promotion_audit.json
}

resource "aws_cloudwatch_event_rule" "promotion_audit" {
  name          = "capstone-dr-promotion-audit"
  description   = "Records every status change of the promotion runbook in the audit log"
  event_pattern = local.promotion_event_pattern
  tags          = var.tags
}

resource "aws_cloudwatch_event_target" "promotion_audit" {
  rule = aws_cloudwatch_event_rule.promotion_audit.name
  arn  = aws_cloudwatch_log_group.promotion_audit.arn

  # Without the policy, EventBridge cannot write to the log group.
  depends_on = [aws_cloudwatch_log_resource_policy.promotion_audit]
}
