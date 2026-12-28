data "aws_caller_identity" "current" {}

#===========================================================
# Upstream projects, read through their remote state
#===========================================================
data "terraform_remote_state" "detection" {
  backend = "s3"
  config = {
    bucket = "capstone-terraform-state-249899229305-ap-southeast-1-an"
    key    = "dr-detection/terraform.tfstate"
    region = "ap-southeast-1"
  }
}

data "terraform_remote_state" "primary_infrastructure" {
  backend = "s3"
  config = {
    bucket = "capstone-terraform-state-249899229305-ap-southeast-1-an"
    key    = "infras/primary/terraform.tfstate"
    region = "ap-southeast-1"
  }
}
