locals {
  document_name = "capstone-dr-promote-database"
  account_id    = data.aws_caller_identity.current.account_id

  # Values of the existing stacks that no state exports.
  primary_cluster_identifier = "capstone-cluster"
  ecs_cluster_name           = "capstone-ecs-cluster"
  ecs_service_names          = ["driver-service", "bff-client"]

  detection  = data.terraform_remote_state.detection.outputs
  topic_arn  = local.detection.dr_alerts_topic_arn
  alarm_name = local.detection.confirmed_alarm_name

  target_cluster_identifier = data.terraform_remote_state.primary_infrastructure.outputs.dr_capstone_aurora_cluster_identifier[0]
  target_cluster_arn        = "arn:aws:rds:${var.dr_region}:${local.account_id}:cluster:${local.target_cluster_identifier}"
  primary_cluster_arn       = "arn:aws:rds:${var.primary_region}:${local.account_id}:cluster:${local.primary_cluster_identifier}"
  global_cluster_arn        = "arn:aws:rds::${local.account_id}:global-cluster:${var.global_cluster_identifier}"
  health_check_function_arn = "arn:aws:lambda:${var.dr_region}:${local.account_id}:function:${local.detection.health_check_function_name}"

  # Built by name, so the document can name the role and the role policy can name the document.
  document_definition_arn = "arn:aws:ssm:${var.dr_region}:${local.account_id}:automation-definition/${local.document_name}"
}

resource "aws_ssm_document" "promote_database" {
  name            = local.document_name
  document_type   = "Automation"
  document_format = "YAML"
  tags            = var.tags

  content = templatefile("${path.module}/runbook/promote-database.yaml.tftpl", {
    runbook_role_arn         = aws_iam_role.promotion_runbook.arn
    topic_arn                = local.topic_arn
    approver_arns            = var.approver_arns
    approval_timeout_seconds = var.approval_timeout_seconds
    assess_script            = file("${path.module}/runbook/assess.py")
    wait_script              = file("${path.module}/runbook/wait_for_writer.py")
    config = {
      Region                  = var.dr_region
      PrimaryRegion           = var.primary_region
      DocumentName            = local.document_name
      GlobalClusterId         = var.global_cluster_identifier
      TargetClusterArn        = local.target_cluster_arn
      TargetClusterId         = local.target_cluster_identifier
      PrimaryClusterId        = local.primary_cluster_identifier
      ConfirmedAlarmName      = local.alarm_name
      HealthAlarmName         = local.detection.signal_alarm_names.system_health_check
      HealthCheckFunctionName = local.detection.health_check_function_name
      EcsCluster              = local.ecs_cluster_name
      EcsServices             = local.ecs_service_names
    }
  })
}

# =====================
# Runbook role
# =====================
data "aws_iam_policy_document" "runbook_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ssm.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:ssm:${var.dr_region}:${local.account_id}:automation-execution/*"]
    }
  }
}

data "aws_iam_policy_document" "runbook" {
  # Granted only in failover mode: a dry run cannot move the database.
  dynamic "statement" {
    for_each = var.promotion_mode == "failover" ? [1] : []
    content {
      sid       = "Failover"
      actions   = ["rds:FailoverGlobalCluster"]
      resources = [local.global_cluster_arn, local.target_cluster_arn]
    }
  }

  statement {
    sid       = "ReadGlobalCluster"
    actions   = ["rds:DescribeGlobalClusters"]
    resources = [local.global_cluster_arn]
  }

  statement {
    sid       = "ReadClusters"
    actions   = ["rds:DescribeDBClusters"]
    resources = [local.target_cluster_arn, local.primary_cluster_arn]
  }

  statement {
    sid       = "ReadTokyoInstances"
    actions   = ["rds:DescribeDBInstances"]
    resources = ["arn:aws:rds:${var.dr_region}:${local.account_id}:db:dr-capstone-*"]
  }

  # "*": DescribeAlarms returns composite alarms only with this scope, and the other two have no resource.
  statement {
    sid       = "ReadWithoutResourceScope"
    actions   = ["cloudwatch:DescribeAlarms", "cloudwatch:GetMetricData", "ssm:DescribeAutomationExecutions"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadDrillSwitch"
    actions   = ["lambda:GetFunctionConfiguration"]
    resources = [local.health_check_function_arn]
  }

  statement {
    sid     = "ReadSingaporeServices"
    actions = ["ecs:DescribeServices"]
    resources = [
      for name in local.ecs_service_names :
      "arn:aws:ecs:${var.primary_region}:${local.account_id}:service/${local.ecs_cluster_name}/${name}"
    ]
  }

  statement {
    sid       = "Notify"
    actions   = ["sns:Publish"]
    resources = [local.topic_arn]
  }
}

resource "aws_iam_role" "promotion_runbook" {
  name               = "capstone-dr-promotion-runbook"
  assume_role_policy = data.aws_iam_policy_document.runbook_trust.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "promotion_runbook" {
  name   = "capstone-dr-promotion-runbook"
  role   = aws_iam_role.promotion_runbook.id
  policy = data.aws_iam_policy_document.runbook.json
}
