# =====================
# Start from CONFIRMED
# =====================
resource "aws_cloudwatch_event_rule" "start_promotion" {
  name        = "capstone-dr-start-promotion"
  description = "Starts the promotion runbook when the CONFIRMED alarm goes to ALARM"
  state       = var.promotion_enabled ? "ENABLED" : "DISABLED"
  tags        = var.tags

  event_pattern = jsonencode({
    source        = ["aws.cloudwatch"]
    "detail-type" = ["CloudWatch Alarm State Change"]
    detail = {
      alarmName = [local.alarm_name]
      state     = { value = ["ALARM"] }
    }
  })
}

resource "aws_cloudwatch_event_target" "start_promotion" {
  rule     = aws_cloudwatch_event_rule.start_promotion.name
  arn      = "${local.document_definition_arn}:$DEFAULT"
  role_arn = aws_iam_role.promotion_trigger.arn

  input_transformer {
    input_paths = {
      time = "$.detail.state.timestamp"
    }
    # Written by hand: jsonencode would escape the <time> placeholder.
    input_template = "{\"Mode\":[\"${var.promotion_mode}\"],\"AlarmCheck\":[\"required\"],\"IncidentTime\":[<time>]}"
  }

  # A start older than 5 minutes is dropped, and the start-failed alarm reports it.
  retry_policy {
    maximum_event_age_in_seconds = 300
    maximum_retry_attempts       = 10
  }

  depends_on = [aws_ssm_document.promote_database, aws_iam_role_policy.promotion_trigger]
}

# =====================
# Trigger role
# =====================
data "aws_iam_policy_document" "trigger_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

data "aws_iam_policy_document" "trigger" {
  statement {
    sid     = "StartThisRunbook"
    actions = ["ssm:StartAutomationExecution"]
    # IAM checks the document and the execution. The automation-definition form is deprecated but still listed.
    resources = [
      "${local.document_definition_arn}:*",
      "arn:aws:ssm:${var.dr_region}:${local.account_id}:document/${local.document_name}",
      "arn:aws:ssm:${var.dr_region}:${local.account_id}:automation-execution/*",
    ]
  }

  statement {
    sid       = "PassRunbookRole"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.promotion_runbook.arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ssm.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "promotion_trigger" {
  name               = "capstone-dr-promotion-trigger"
  assume_role_policy = data.aws_iam_policy_document.trigger_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "promotion_trigger" {
  name   = "capstone-dr-promotion-trigger"
  role   = aws_iam_role.promotion_trigger.id
  policy = data.aws_iam_policy_document.trigger.json
}

# =====================
# Start failed
# =====================
resource "aws_cloudwatch_metric_alarm" "start_failed" {
  alarm_name          = "capstone-dr-promotion-start-failed"
  alarm_description   = "EventBridge could not start the promotion runbook. Start it by hand."
  namespace           = "AWS/Events"
  metric_name         = "FailedInvocations"
  dimensions          = { RuleName = aws_cloudwatch_event_rule.start_promotion.name }
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.topic_arn]
  tags                = var.tags
}
