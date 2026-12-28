# Lets an approver view, approve and reject runs. NOT attached yet: the user attaches it to the approver role.
# Who counts as an approver is also fixed in the runbook (var.approver_arns).
data "aws_iam_policy_document" "approver" {
  # Listing has no resource-level permissions.
  statement {
    sid       = "ListRuns"
    actions   = ["ssm:DescribeAutomationExecutions", "ssm:ListDocuments"]
    resources = ["*"]
  }

  # IAM cannot limit these to the runs of one runbook.
  statement {
    sid = "ViewAndDecide"
    actions = [
      "ssm:GetAutomationExecution",
      "ssm:DescribeAutomationStepExecutions",
      "ssm:SendAutomationSignal",
    ]
    resources = ["arn:aws:ssm:${var.dr_region}:${local.account_id}:automation-execution/*"]
  }

  statement {
    sid       = "ReadRunbook"
    actions   = ["ssm:DescribeDocument", "ssm:GetDocument"]
    resources = ["arn:aws:ssm:${var.dr_region}:${local.account_id}:document/${local.document_name}"]
  }
}

resource "aws_iam_policy" "approver" {
  name        = "capstone-dr-promotion-approver"
  description = "View, approve and reject runs of the DR promotion runbook"
  policy      = data.aws_iam_policy_document.approver.json
  tags        = var.tags
}
