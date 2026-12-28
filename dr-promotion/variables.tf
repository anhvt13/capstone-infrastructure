# =====================
# Operational controls
# =====================
variable "promotion_mode" {
  description = "\"dry_run\" runs everything except the failover, and the role cannot fail over. \"failover\" is the full flow. Set it before an outage"
  type        = string
  default     = "failover"

  validation {
    condition     = contains(["dry_run", "failover"], var.promotion_mode)
    error_message = "promotion_mode must be \"dry_run\" or \"failover\"."
  }
}

variable "promotion_enabled" {
  description = "Enables or disables the rule that starts the runbook from the CONFIRMED event. Manual starts still work"
  type        = bool
  default     = true
}

# =====================
# Approval
# =====================
variable "approver_arns" {
  description = "IAM users or roles that can approve or reject a promotion. One approval is enough"
  type        = list(string)
  default     = ["arn:aws:iam::249899229305:role/architecting-role"]

  validation {
    condition = (
      length(var.approver_arns) >= 1 && length(var.approver_arns) <= 10 &&
      alltrue([for arn in var.approver_arns : can(regex("^arn:aws:(iam|sts)::[0-9]{12}:(user|role|assumed-role)/.+$", arn))])
    )
    error_message = "approver_arns must hold 1 to 10 IAM user or role ARNs."
  }
}

variable "approval_timeout_seconds" {
  description = "How long the runbook waits for an approval"
  type        = number
  default     = 14400

  validation {
    condition = (
      var.approval_timeout_seconds >= 60 && var.approval_timeout_seconds <= 2592000 &&
      floor(var.approval_timeout_seconds) == var.approval_timeout_seconds
    )
    error_message = "approval_timeout_seconds must be a whole number from 60 to 2592000 (30 days)."
  }
}

# =====================
# Database
# =====================
variable "global_cluster_identifier" {
  description = "Identifier of the Aurora global database. A variable, because the primary state has no output for it"
  type        = string
  default     = "capstone-global-cluster"
}

# =====================
# Regions and tags
# =====================
variable "primary_region" {
  description = "AWS primary region, only read at run time"
  type        = string
  default     = "ap-southeast-1"
}

variable "dr_region" {
  description = "AWS disaster recovery region, where every resource is created"
  type        = string
  default     = "ap-northeast-1"
}

variable "tags" {
  description = "Common tags applied to all resources"
  type        = map(string)
  default = {
    Project   = "capstone"
    Component = "dr-promotion"
  }
}
