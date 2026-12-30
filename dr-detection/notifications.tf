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

# The email subscription is managed outside Terraform, so that no address reaches a plan file, a log or
# a public artifact. Subscribe by hand, then confirm from the email that AWS sends:
#   aws sns subscribe --region ap-northeast-1 --protocol email \
#     --topic-arn <ARN of Automation-capstone-dr-alerts> --notification-endpoint <address>
# This block stops tracking the earlier subscription without deleting it.
removed {
  from = aws_sns_topic_subscription.dr_alerts_email

  lifecycle {
    destroy = false
  }
}
