# Tokyo: every resource in this project is created here. Singapore is only read, at run time, by the runbook.
provider "aws" {
  region = var.dr_region
}
