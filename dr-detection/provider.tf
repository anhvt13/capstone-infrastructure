# Tokyo: every resource in this project is created here.
provider "aws" {
  region = var.dr_region
}

# Singapore: read-only lookups. Never create resources with this provider.
provider "aws" {
  alias  = "primary"
  region = var.primary_region
}
