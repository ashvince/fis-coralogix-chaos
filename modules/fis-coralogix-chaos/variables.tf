############################################
# Identity and mode
############################################

variable "name" {
  description = "Name prefix for every resource (e.g. \"payments-prod\"). Also the `Runner` dimension on guard metrics."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9-]{1,28}$", var.name))
    error_message = "name must be 1-28 lowercase letters, digits or hyphens (it is used in the S3 bucket name)."
  }
}

variable "production" {
  description = <<-EOT
    Production mode. true: FIS templates carry the guard alarms as stop conditions, the guard
    stops the experiment the moment a signal breaches, and a dead guard (no heartbeat) also
    stops it. false: observe only; nothing stops the experiment and a full failure report
    (services + endpoints) is produced at the end. Deliberately has no default.
  EOT
  type        = bool
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

############################################
# FIS experiments
############################################

variable "experiments" {
  description = <<-EOT
    FIS experiment templates, keyed by the name you pass to the state machine
    ({"experiment": "<key>"}). Mirrors the FIS template shape:
      actions: action_id, parameters, targets (FIS target key -> name in `targets`), start_after
      targets: resource_type, selection_mode, resource_arns | resource_tags, filters, parameters
    Stop conditions are added by the module based on `production`.
  EOT
  type = map(object({
    description = string
    actions = map(object({
      action_id   = string
      description = optional(string)
      parameters  = optional(map(string), {})
      targets     = optional(map(string), {})
      start_after = optional(list(string), [])
    }))
    targets = optional(map(object({
      resource_type  = string
      selection_mode = optional(string, "ALL")
      resource_arns  = optional(list(string))
      resource_tags  = optional(map(string))
      filters = optional(list(object({
        path   = string
        values = list(string)
      })), [])
      parameters = optional(map(string))
    })), {})
  }))

  validation {
    condition     = length(var.experiments) > 0
    error_message = "Define at least one experiment."
  }
}

variable "fis_managed_policy_arns" {
  description = "AWS managed policies attached to the FIS execution role. Trim to what your experiments use."
  type        = list(string)
  default = [
    "arn:aws:iam::aws:policy/service-role/AWSFaultInjectionSimulatorNetworkAccess",
    "arn:aws:iam::aws:policy/service-role/AWSFaultInjectionSimulatorEKSAccess",
    "arn:aws:iam::aws:policy/service-role/AWSFaultInjectionSimulatorEC2Access",
  ]
}

variable "eks_access_entries" {
  description = <<-EOT
    EKS clusters the FIS role needs to reach for aws:eks:pod-* actions. Creates an EKS access
    entry mapping the FIS role to `kubernetes_username`; bind that user to a Role in-cluster
    (see README) - this module does not manage Kubernetes RBAC.
  EOT
  type = map(object({
    cluster_name        = string
    kubernetes_username = optional(string, "fis-experiment")
  }))
  default = {}
}

############################################
# Coralogix
############################################

variable "coralogix_domain" {
  description = "Your Coralogix domain, e.g. \"eu2.coralogix.com\". API calls go to https://api.<domain>."
  type        = string
}

variable "coralogix_api_key_secret_arn" {
  description = "Secrets Manager secret holding a Coralogix API key (plain string) with log + metric query permissions (DataQuerying preset)."
  type        = string
}

variable "coralogix_query_tier" {
  description = "DataPrime tier to query."
  type        = string
  default     = "TIER_FREQUENT_SEARCH"
}

variable "signals" {
  description = <<-EOT
    Error-rate signals the guard watches. Each query must return a ratio (0-1) per group.
      kind = "promql":    instant query; use $__range for the window, e.g. rate(x[$__range]).
                          `group_by` is the label to group on.
      kind = "dataprime": query over the window; must output a column named `value_field`
                          (default "ratio") and `group_by` (default "group").
    A group breaches when ratio > max(floor, baseline * multiplier) for `consecutive` polls.
    The run refuses to start if any group's baseline ratio is above `max_baseline_ratio`.
  EOT
  type = list(object({
    name               = string
    kind               = string
    query              = string
    group_by           = optional(string, "group")
    value_field        = optional(string, "ratio")
    floor              = optional(number, 0.01)
    multiplier         = optional(number, 3)
    consecutive        = optional(number, 2)
    max_baseline_ratio = optional(number, 0.05)
  }))

  validation {
    condition     = length(var.signals) > 0 && alltrue([for s in var.signals : contains(["promql", "dataprime"], s.kind)])
    error_message = "Provide at least one signal; kind must be \"promql\" or \"dataprime\"."
  }
}

variable "report_queries" {
  description = <<-EOT
    Extra breakdowns for the end-of-run report (e.g. failing endpoints per service, RUM pages).
    Same shape as `signals`; each is run over the baseline window and the experiment window and
    groups above max(floor, baseline * multiplier) are flagged as failed. `top` caps rows.
    Included in full in observe mode; in production only if `full_report_in_production`.
  EOT
  type = list(object({
    name        = string
    kind        = string
    query       = string
    group_by    = optional(string, "group")
    value_field = optional(string, "ratio")
    floor       = optional(number, 0.01)
    multiplier  = optional(number, 3)
    top         = optional(number, 25)
  }))
  default = []

  validation {
    condition     = alltrue([for s in var.report_queries : contains(["promql", "dataprime"], s.kind)])
    error_message = "report_queries kind must be \"promql\" or \"dataprime\"."
  }
}

############################################
# Timing
############################################

variable "baseline_minutes" {
  description = "Minutes of pre-experiment data used as the baseline."
  type        = number
  default     = 15
}

variable "poll_interval_seconds" {
  description = "Seconds between guard checks while the experiment runs."
  type        = number
  default     = 30

  validation {
    condition     = var.poll_interval_seconds >= 10 && var.poll_interval_seconds <= 60
    error_message = "poll_interval_seconds must be 10-60 so the heartbeat alarm stays healthy."
  }
}

variable "check_window_seconds" {
  description = "Look-back window for each guard check."
  type        = number
  default     = 120
}

variable "max_experiment_seconds" {
  description = "Hard cap: the guard stops any experiment still running after this long, in either mode."
  type        = number
  default     = 3600
}

variable "heartbeat_missing_minutes" {
  description = "Production only: minutes without a guard heartbeat before the heartbeat alarm stops the experiment."
  type        = number
  default     = 3

  validation {
    condition     = var.heartbeat_missing_minutes >= 2
    error_message = "heartbeat_missing_minutes must be at least 2 so the arm step can clear the alarm before the start."
  }
}

############################################
# Reporting and notifications
############################################

variable "report_bucket_name" {
  description = "Existing S3 bucket for reports. If null, the module creates one."
  type        = string
  default     = null
}

variable "report_prefix" {
  description = "Key prefix for reports in the bucket."
  type        = string
  default     = "chaos-reports/"
}

variable "full_report_in_production" {
  description = "Include the endpoint/RUM breakdowns in production reports too (otherwise summary + stop reason)."
  type        = bool
  default     = false
}

variable "slack_webhook_secret_arn" {
  description = "Optional Secrets Manager secret holding a Slack incoming-webhook URL (plain string)."
  type        = string
  default     = null
}

variable "breach_alarm_actions" {
  description = "Optional SNS topic ARNs notified when the breach alarm fires (production only)."
  type        = list(string)
  default     = []
}

variable "log_retention_days" {
  description = "Retention for Lambda, Step Functions and FIS log groups."
  type        = number
  default     = 30
}
