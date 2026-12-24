data "aws_caller_identity" "current" {}

# The primary ALB, looked up by name because aws-infrastructure does not export its DNS name.
# data "aws_lb" "primary_alb" {
#   provider = aws.primary
#   name     = var.primary_alb_name
# }

#===========================================================
# References to remote terraform primary infrastructure
#===========================================================
data "terraform_remote_state" "primary_infrastructure" {
  backend = "s3"
  config = {
    bucket = "capstone-terraform-state-249899229305-ap-southeast-1-an"
    key    = "infras/primary/terraform.tfstate"
    region = "ap-southeast-1"
  }
}

data "aws_cloudwatch_event_bus" "default" {
  name = "default"
}

# Zips index.mjs only. The function has no dependencies, so there is no build step.
data "archive_file" "primary_health_check" {
  type        = "zip"
  source_file = "${path.module}/function/primary-health-check/index.mjs"
  output_path = "${path.module}/.build/primary-health-check.zip"
}
