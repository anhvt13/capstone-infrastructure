locals {
  health_check_name = "capstone-dr-primary-health-check"
  metric_namespace  = "Capstone/DR"
  # Must match the Target dimension written by function/primary-health-check/index.mjs.
  metric_target = "primary-ap-southeast-1"
}

# =====================
# Health-check function
# =====================
resource "aws_cloudwatch_log_group" "primary_health_check" {
  name              = "/aws/lambda/${local.health_check_name}"
  retention_in_days = 14
  tags              = var.tags
}

data "aws_iam_policy_document" "health_check_lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

# Writes to its own log group only. Metrics are extracted from the log line (EMF),
# so no CloudWatch API permission is needed.
data "aws_iam_policy_document" "health_check_lambda" {
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.primary_health_check.arn}:*"]
  }
}

resource "aws_iam_role" "health_check_lambda" {
  name               = "capstone-dr-health-check-lambda"
  assume_role_policy = data.aws_iam_policy_document.health_check_lambda_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "health_check_lambda" {
  name   = "write-own-logs"
  role   = aws_iam_role.health_check_lambda.id
  policy = data.aws_iam_policy_document.health_check_lambda.json
}

resource "aws_lambda_function" "primary_health_check" {
  function_name    = local.health_check_name
  description      = "Checks the primary region's database path every minute and records the result as a metric"
  role             = aws_iam_role.health_check_lambda.arn
  runtime          = "nodejs22.x"
  architectures    = ["arm64"]
  handler          = "index.handler"
  filename         = data.archive_file.primary_health_check.output_path
  source_code_hash = data.archive_file.primary_health_check.output_base64sha256
  memory_size      = 128
  timeout          = 15

  environment {
    variables = {
      DEEP_URL           = "http://${data.terraform_remote_state.primary_infrastructure.outputs.capstone_alb_dns}${var.deep_health_path}"
      EXPECTED_STRING    = var.health_search_string
      REQUEST_TIMEOUT_MS = tostring(var.request_timeout_ms)
      METRIC_NAMESPACE   = local.metric_namespace
      FORCE_FAIL         = tostring(var.drill_level != "none")
    }
  }

  # The log group must exist first. Otherwise Lambda's log lines have nowhere to go.
  depends_on = [
    aws_cloudwatch_log_group.primary_health_check,
    aws_iam_role_policy.health_check_lambda,
  ]
  tags = var.tags
}

# =====================
# Schedule
# =====================
data "aws_iam_policy_document" "health_check_scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_iam_policy_document" "health_check_scheduler" {
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.primary_health_check.arn]
  }
}

resource "aws_iam_role" "health_check_scheduler" {
  name               = "capstone-dr-health-check-scheduler"
  assume_role_policy = data.aws_iam_policy_document.health_check_scheduler_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "health_check_scheduler" {
  name   = "invoke-health-check"
  role   = aws_iam_role.health_check_scheduler.id
  policy = data.aws_iam_policy_document.health_check_scheduler.json
}

# Schedules do not support tags; only schedule groups do.
resource "aws_scheduler_schedule" "primary_health_check" {
  name                = local.health_check_name
  description         = "Runs the primary database health check"
  schedule_expression = var.health_check_schedule
  state               = var.detection_enabled ? "ENABLED" : "DISABLED"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_lambda_function.primary_health_check.arn
    role_arn = aws_iam_role.health_check_scheduler.arn

    # A late check is useless: skip it and wait for the next minute.
    retry_policy {
      maximum_retry_attempts       = 0
      maximum_event_age_in_seconds = 60
    }
  }

  depends_on = [aws_iam_role_policy.health_check_scheduler]
}
