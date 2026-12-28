locals {
  # Keyed by a short hash, so resource addresses and plan output never show an email address.
  alert_emails_by_key = { for email in toset(var.alert_email_endpoints) : substr(sha256(email), 0, 8) => email }
}

# Not encrypted with the AWS-managed SNS key: CloudWatch alarms cannot publish to such a topic.
# The "Automation" prefix is required: Phase 2 sends its approval requests here with the SSM aws:approve action.
resource "aws_sns_topic" "dr_alerts" {
  name = "Automation-capstone-dr-alerts"
  tags = var.tags
}

data "aws_iam_policy_document" "dr_alerts" {
  statement {
    sid       = "AllowCloudWatchAlarms"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.dr_alerts.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:cloudwatch:${var.dr_region}:${data.aws_caller_identity.current.account_id}:alarm:capstone-dr-*"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "dr_alerts" {
  arn    = aws_sns_topic.dr_alerts.arn
  policy = data.aws_iam_policy_document.dr_alerts.json
}

# Each recipient must confirm the subscription from the email that AWS sends.
resource "aws_sns_topic_subscription" "dr_alerts_email" {
  for_each = nonsensitive(toset(keys(local.alert_emails_by_key)))

  topic_arn = aws_sns_topic.dr_alerts.arn
  protocol  = "email"
  endpoint  = local.alert_emails_by_key[each.key]
}
