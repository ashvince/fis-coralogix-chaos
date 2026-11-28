# Guard alarms exist only in production mode, where they are the FIS stop conditions.

# Fires as soon as the guard reports a breach (it also calls StopExperiment directly;
# this alarm is the second, independent path).
resource "aws_cloudwatch_metric_alarm" "breach" {
  count = var.production ? 1 : 0

  alarm_name          = "${var.name}-chaos-error-breach"
  alarm_description   = "Coralogix error rate breached during a chaos experiment (${var.name}). FIS stop condition."
  namespace           = local.metric_namespace
  metric_name         = "ErrorBreach"
  dimensions          = { Runner = var.name }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = var.breach_alarm_actions
  tags                = local.tags
}

# Fail-safe: if the guard stops reporting (Lambda failing, Coralogix API down), stop the experiment.
# Idle between runs this alarm sits in ALARM; the state machine re-arms it before each start.
resource "aws_cloudwatch_metric_alarm" "heartbeat" {
  count = var.production ? 1 : 0

  alarm_name          = "${var.name}-chaos-guard-heartbeat"
  alarm_description   = "Chaos guard stopped reporting (${var.name}). FIS stop condition; ALARM while idle is expected."
  namespace           = local.metric_namespace
  metric_name         = "Heartbeat"
  dimensions          = { Runner = var.name }
  statistic           = "SampleCount"
  period              = 60
  evaluation_periods  = var.heartbeat_missing_minutes
  datapoints_to_alarm = var.heartbeat_missing_minutes
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  tags                = local.tags
}
