# =====================
# Operational controls
# =====================
variable "detection_enabled" {
  description = "Master switch: enables or disables the health-check schedule and the alarm actions. Turn it off before a planned primary destroy or maintenance"
  type        = bool
  default     = true
}

variable "drill_level" {
  description = "DR drill switch. \"confirmed\" forces the health-check function to report a failure, which raises CONFIRMED"
  type        = string
  default     = "none"

  validation {
    condition     = contains(["none", "confirmed"], var.drill_level)
    error_message = "drill_level must be \"none\" or \"confirmed\"."
  }
}

# =====================
# Health check
# =====================
variable "deep_health_path" {
  description = "Path of the deep health check, which goes through to Aurora"
  type        = string
  default     = "/driver/health"
}

variable "health_search_string" {
  description = "Text that a healthy response body contains. Must match the exact bytes in the response"
  type        = string
  default     = "\"status\":\"UP\""
}

variable "request_timeout_ms" {
  description = "Timeout of one health-check request, in milliseconds"
  type        = number
  default     = 5000

  validation {
    # The function itself times out at 15 s. A slow target must be recorded as 0, not end as a function error.
    condition     = var.request_timeout_ms > 0 && var.request_timeout_ms <= 10000
    error_message = "request_timeout_ms must be between 1 and 10000."
  }
}

variable "health_check_schedule" {
  description = "EventBridge Scheduler expression for the health check. The alarm expects one datapoint per minute"
  type        = string
  default     = "rate(1 minute)"
}

variable "confirmed_evaluation_periods" {
  description = "Minutes of consecutive failed checks before the system-health-check alarm fires"
  type        = number
  default     = 5

  validation {
    condition     = var.confirmed_evaluation_periods >= 1 && floor(var.confirmed_evaluation_periods) == var.confirmed_evaluation_periods
    error_message = "confirmed_evaluation_periods must be a whole number of at least 1."
  }
}

# =====================
# Notifications
# =====================
variable "alert_email_endpoints" {
  description = "Email addresses that receive the alerts. Set in terraform.tfvars, which is gitignored. Never commit an address"
  type        = list(string)
  default     = []
  sensitive   = true
}

# =====================
# Regions and tags
# =====================
variable "primary_region" {
  description = "AWS primary region, only read by this project"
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
    Component = "dr-detection"
  }
}
