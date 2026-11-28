############################################
# FIS execution role
############################################

data "aws_iam_policy_document" "fis_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["fis.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "fis" {
  name               = "${var.name}-chaos-fis"
  assume_role_policy = data.aws_iam_policy_document.fis_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "fis_managed" {
  for_each   = toset(var.fis_managed_policy_arns)
  role       = aws_iam_role.fis.name
  policy_arn = each.value
}

# FIS delivers experiment logs to CloudWatch Logs through log delivery.
data "aws_iam_policy_document" "fis_logs" {
  statement {
    actions = [
      "logs:CreateLogDelivery",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "fis_logs" {
  name   = "fis-log-delivery"
  role   = aws_iam_role.fis.id
  policy = data.aws_iam_policy_document.fis_logs.json
}

resource "aws_cloudwatch_log_group" "fis" {
  name              = "/aws/fis/${var.name}"
  retention_in_days = var.log_retention_days
  tags              = local.tags
}

resource "aws_eks_access_entry" "fis" {
  for_each      = var.eks_access_entries
  cluster_name  = each.value.cluster_name
  principal_arn = aws_iam_role.fis.arn
  user_name     = each.value.kubernetes_username
  type          = "STANDARD"
  tags          = local.tags
}

############################################
# Experiment templates
############################################

locals {
  # Production: both guard alarms stop the experiment. Observe mode: no stop condition.
  stop_alarm_arns = [for a in concat(aws_cloudwatch_metric_alarm.breach, aws_cloudwatch_metric_alarm.heartbeat) : a.arn]
}

resource "aws_fis_experiment_template" "this" {
  for_each = var.experiments

  description = "${each.value.description} [${local.mode}]"
  role_arn    = aws_iam_role.fis.arn

  dynamic "stop_condition" {
    for_each = var.production ? local.stop_alarm_arns : []
    content {
      source = "aws:cloudwatch:alarm"
      value  = stop_condition.value
    }
  }

  dynamic "stop_condition" {
    for_each = var.production ? [] : [1]
    content {
      source = "none"
    }
  }

  dynamic "action" {
    for_each = each.value.actions
    content {
      name        = action.key
      action_id   = action.value.action_id
      description = action.value.description
      start_after = action.value.start_after

      dynamic "parameter" {
        for_each = action.value.parameters
        content {
          key   = parameter.key
          value = parameter.value
        }
      }

      dynamic "target" {
        for_each = action.value.targets
        content {
          key   = target.key
          value = target.value
        }
      }
    }
  }

  dynamic "target" {
    for_each = each.value.targets
    content {
      name           = target.key
      resource_type  = target.value.resource_type
      selection_mode = target.value.selection_mode
      resource_arns  = target.value.resource_arns
      parameters     = target.value.parameters

      dynamic "resource_tag" {
        for_each = coalesce(target.value.resource_tags, {})
        content {
          key   = resource_tag.key
          value = resource_tag.value
        }
      }

      dynamic "filter" {
        for_each = target.value.filters
        content {
          path   = filter.value.path
          values = filter.value.values
        }
      }
    }
  }

  experiment_options {
    account_targeting            = "single-account"
    empty_target_resolution_mode = "fail"
  }

  log_configuration {
    log_schema_version = 2

    cloudwatch_logs_configuration {
      log_group_arn = "${aws_cloudwatch_log_group.fis.arn}:*"
    }
  }

  tags = merge(local.tags, {
    Name               = "${var.name}-${each.key}"
    "chaos:experiment" = each.key
  })

  depends_on = [aws_iam_role_policy.fis_logs]
}
