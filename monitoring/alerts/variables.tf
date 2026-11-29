variable "aws_region" {
  type    = string
  default = "us-east-1"
}

variable "endpoint_name" {
  type    = string
  default = "northstar-churn-prod"
}

variable "variants" {
  description = "Production variants deployed by canary_deploy_realtime.py"
  type        = list(string)
  default     = ["champion", "canary"]
}

variable "metric_namespace" {
  description = "Namespace monitoring/publish_metrics.py writes to"
  type        = string
  default     = "NorthStar/ChurnModel"
}

variable "glue_job_prefix" {
  type    = string
  default = "northstar-dev-"
}

variable "vcpus_per_instance" {
  description = "ml.t2.medium and ml.m5.large both have 2 vCPUs; CPUUtilization sums per core"
  type        = number
  default     = 2
}

variable "p1_email" {
  description = "Optional: subscribe an email to the P1 topic to see a real notification. Leave empty to skip."
  type        = string
  default     = ""
}

# Must match DRIFT_PLAN in monitoring/evidently_drift.py and section 1.2 of
# docs/lab6-runbook.md. Seasonal features are the ones expected to drift every
# promotion window; their alert is suppressed while a promotion is active.
variable "core_drift_features" {
  type = list(string)
  default = [
    "days_since_last_purchase",
    "purchase_frequency_180d",
    "category_diversity_score",
    "avg_order_value",
  ]
}

variable "seasonal_drift_features" {
  type = list(string)
  default = [
    "purchase_frequency_30d",
    "total_spend_90d",
  ]
}
