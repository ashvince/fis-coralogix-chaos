data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id       = data.aws_caller_identity.current.account_id
  partition        = data.aws_partition.current.partition
  metric_namespace = "ChaosGuard"
  mode             = var.production ? "production" : "observe"

  tags = merge(var.tags, {
    "chaos:runner" = var.name
    "chaos:mode"   = local.mode
  })

  report_bucket = var.report_bucket_name != null ? var.report_bucket_name : aws_s3_bucket.reports[0].id

  # Everything the guard Lambda needs, shipped inside its zip as config.json
  # (Lambda environment variables are capped at 4 KB, which queries would exceed).
  guard_config = {
    name                      = var.name
    production                = var.production
    metric_namespace          = local.metric_namespace
    templates                 = { for k, t in aws_fis_experiment_template.this : k => t.id }
    alarm_names               = [for a in concat(aws_cloudwatch_metric_alarm.breach, aws_cloudwatch_metric_alarm.heartbeat) : a.alarm_name]
    baseline_minutes          = var.baseline_minutes
    check_window_seconds      = var.check_window_seconds
    max_experiment_seconds    = var.max_experiment_seconds
    report_bucket             = local.report_bucket
    report_prefix             = var.report_prefix
    full_report_in_production = var.full_report_in_production
    slack_webhook_secret_arn  = var.slack_webhook_secret_arn
    coralogix = {
      domain              = var.coralogix_domain
      api_key_secret_arn  = var.coralogix_api_key_secret_arn
      tier                = var.coralogix_query_tier
    }
    signals        = var.signals
    report_queries = var.report_queries
  }
}

############################################
# Report bucket (optional)
############################################

resource "aws_s3_bucket" "reports" {
  count  = var.report_bucket_name == null ? 1 : 0
  bucket = "${var.name}-chaos-reports-${local.account_id}"
  tags   = local.tags
}

resource "aws_s3_bucket_public_access_block" "reports" {
  count                   = var.report_bucket_name == null ? 1 : 0
  bucket                  = aws_s3_bucket.reports[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "reports" {
  count  = var.report_bucket_name == null ? 1 : 0
  bucket = aws_s3_bucket.reports[0].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

############################################
# Run lock: one experiment at a time per runner
############################################

resource "aws_dynamodb_table" "lock" {
  name         = "${var.name}-chaos-lock"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"

  attribute {
    name = "pk"
    type = "S"
  }

  tags = local.tags
}
