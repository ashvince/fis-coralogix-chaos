############################################
# State machine: lock -> baseline -> arm -> start -> watch loop -> report -> unlock
# Start with input: {"experiment": "<key in var.experiments>", "dry_run": false}
############################################

locals {
  lock_key = { pk = { S = "lock" } }

  # Every Lambda step passes the whole state in and replaces it with what the Lambda returns.
  lambda_retry = [{
    ErrorEquals     = ["Lambda.ServiceException", "Lambda.AWSLambdaException", "Lambda.SdkClientException", "Lambda.TooManyRequestsException"]
    IntervalSeconds = 2
    MaxAttempts     = 3
    BackoffRate     = 2
  }]

  lambda_catch = [{
    ErrorEquals = ["States.ALL"]
    ResultPath  = "$.error"
    Next        = "Abort"
  }]

  lambda_step = {
    for action, next in {
      baseline   = "BaselineHealthy"
      arm        = "WaitForAlarms"
      alarms_ok  = "AlarmsReady"
      start      = "Watch"
      check      = "Finished"
      report     = "ReleaseLock"
    } : action => {
      Type       = "Task"
      Resource   = "arn:${local.partition}:states:::lambda:invoke"
      Parameters = { FunctionName = aws_lambda_function.guard.arn, Payload = { action = action, "state.$" = "$" } }
      OutputPath = "$.Payload"
      Retry      = local.lambda_retry
      Catch      = local.lambda_catch
      Next       = next
    }
  }

  release_lock = {
    Type       = "Task"
    Resource   = "arn:${local.partition}:states:::dynamodb:deleteItem"
    Parameters = { TableName = aws_dynamodb_table.lock.name, Key = local.lock_key }
    ResultPath = null
  }

  definition = {
    Comment = "Chaos runner ${var.name} (${local.mode} mode)"
    StartAt = "AcquireLock"
    States = {
      AcquireLock = {
        Type     = "Task"
        Resource = "arn:${local.partition}:states:::dynamodb:putItem"
        Parameters = {
          TableName           = aws_dynamodb_table.lock.name
          Item                = merge(local.lock_key, { execution = { "S.$" = "$$.Execution.Id" } })
          ConditionExpression = "attribute_not_exists(pk)"
        }
        ResultPath = null
        Catch      = [{ ErrorEquals = ["DynamoDB.ConditionalCheckFailedException"], Next = "LockHeld" }]
        Next       = "Baseline"
      }
      LockHeld = { Type = "Fail", Error = "LockHeld", Cause = "Another chaos run holds the lock. If none is running, delete pk=lock from ${aws_dynamodb_table.lock.name}." }

      Baseline = local.lambda_step["baseline"]
      BaselineHealthy = {
        Type    = "Choice"
        Choices = [{ Variable = "$.healthy", BooleanEquals = true, Next = "Arm" }]
        Default = "ReleaseLockUnhealthy"
      }
      ReleaseLockUnhealthy = merge(local.release_lock, { Next = "BaselineUnhealthy" })
      BaselineUnhealthy    = { Type = "Fail", Error = "BaselineUnhealthy", Cause = "Error rates were already above max_baseline_ratio; not starting." }

      Arm = local.lambda_step["arm"]
      # Production: give CloudWatch time to see the heartbeat and move the guard alarms out of ALARM.
      WaitForAlarms = { Type = "Wait", Seconds = var.production ? 75 : 1, Next = "AlarmsOk" }
      AlarmsOk      = local.lambda_step["alarms_ok"]
      AlarmsReady = {
        Type    = "Choice"
        Choices = [{ Variable = "$.alarms_ok", BooleanEquals = true, Next = "Start" }]
        Default = "ReleaseLockAlarms"
      }
      ReleaseLockAlarms = merge(local.release_lock, { Next = "AlarmsNotReady" })
      AlarmsNotReady    = { Type = "Fail", Error = "AlarmsNotReady", Cause = "Guard alarms still in ALARM after arming; not starting." }

      Start = local.lambda_step["start"]
      Watch = { Type = "Wait", Seconds = var.poll_interval_seconds, Next = "Check" }
      Check = local.lambda_step["check"]
      Finished = {
        Type    = "Choice"
        Choices = [{ Variable = "$.done", BooleanEquals = true, Next = "Report" }]
        Default = "Watch"
      }

      Report      = local.lambda_step["report"]
      ReleaseLock = merge(local.release_lock, { Next = "Succeeded" })
      Succeeded   = { Type = "Succeed" }

      # Any Lambda failure lands here: stop the experiment in production, write what we have, unlock.
      Abort = {
        Type       = "Task"
        Resource   = "arn:${local.partition}:states:::lambda:invoke"
        Parameters = { FunctionName = aws_lambda_function.guard.arn, Payload = { action = "abort", "state.$" = "$" } }
        OutputPath = "$.Payload"
        Retry      = local.lambda_retry
        Catch      = [{ ErrorEquals = ["States.ALL"], ResultPath = "$.abort_error", Next = "ReleaseLockOnError" }]
        Next       = "ReleaseLockOnError"
      }
      ReleaseLockOnError = merge(local.release_lock, { Next = "Failed" })
      Failed             = { Type = "Fail", Error = "ChaosRunFailed", Cause = "See the Abort step input and the guard Lambda logs." }
    }
  }
}

data "aws_iam_policy_document" "sfn_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "sfn" {
  name               = "${var.name}-chaos-runner"
  assume_role_policy = data.aws_iam_policy_document.sfn_assume.json
  tags               = local.tags
}

data "aws_iam_policy_document" "sfn" {
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.guard.arn, "${aws_lambda_function.guard.arn}:*"]
  }

  statement {
    actions   = ["dynamodb:PutItem", "dynamodb:DeleteItem"]
    resources = [aws_dynamodb_table.lock.arn]
  }

  statement {
    actions = [
      "logs:CreateLogDelivery",
      "logs:GetLogDelivery",
      "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "sfn" {
  name   = "chaos-runner"
  role   = aws_iam_role.sfn.id
  policy = data.aws_iam_policy_document.sfn.json
}

resource "aws_cloudwatch_log_group" "sfn" {
  name              = "/aws/vendedlogs/states/${var.name}-chaos-runner"
  retention_in_days = var.log_retention_days
  tags              = local.tags
}

resource "aws_sfn_state_machine" "runner" {
  name       = "${var.name}-chaos-runner"
  role_arn   = aws_iam_role.sfn.arn
  type       = "STANDARD"
  definition = jsonencode(local.definition)

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
    include_execution_data = true
    level                  = "ERROR"
  }

  tags = local.tags

  depends_on = [aws_iam_role_policy.sfn]
}
