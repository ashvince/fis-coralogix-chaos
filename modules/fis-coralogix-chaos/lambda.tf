############################################
# Guard Lambda: queries Coralogix, publishes guard metrics, starts/stops FIS, writes reports
############################################

data "archive_file" "guard" {
  type        = "zip"
  output_path = "${path.module}/.build/${var.name}-chaos-guard.zip"

  source {
    filename = "guard.py"
    content  = file("${path.module}/lambda/guard.py")
  }

  source {
    filename = "config.json"
    content  = jsonencode(local.guard_config)
  }
}

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "guard" {
  name               = "${var.name}-chaos-guard"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "guard_basic" {
  role       = aws_iam_role.guard.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

data "aws_iam_policy_document" "guard" {
  statement {
    sid     = "StartOwnTemplates"
    actions = ["fis:StartExperiment"]
    resources = concat(
      [for t in aws_fis_experiment_template.this : "arn:${local.partition}:fis:*:${local.account_id}:experiment-template/${t.id}"],
      ["arn:${local.partition}:fis:*:${local.account_id}:experiment/*"],
    )
  }

  statement {
    sid       = "ManageExperiments"
    actions   = ["fis:GetExperiment", "fis:StopExperiment", "fis:TagResource"]
    resources = ["arn:${local.partition}:fis:*:${local.account_id}:experiment/*"]
  }

  statement {
    sid       = "GuardMetrics"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = [local.metric_namespace]
    }
  }

  statement {
    sid       = "ReadAlarmState"
    actions   = ["cloudwatch:DescribeAlarms"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadSecrets"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = compact([var.coralogix_api_key_secret_arn, var.slack_webhook_secret_arn])
  }

  statement {
    sid       = "WriteReports"
    actions   = ["s3:PutObject"]
    resources = ["arn:${local.partition}:s3:::${local.report_bucket}/${var.report_prefix}*"]
  }
}

resource "aws_iam_role_policy" "guard" {
  name   = "chaos-guard"
  role   = aws_iam_role.guard.id
  policy = data.aws_iam_policy_document.guard.json
}

resource "aws_cloudwatch_log_group" "guard" {
  name              = "/aws/lambda/${var.name}-chaos-guard"
  retention_in_days = var.log_retention_days
  tags              = local.tags
}

resource "aws_lambda_function" "guard" {
  function_name    = "${var.name}-chaos-guard"
  description      = "Chaos guard for ${var.name} (${local.mode} mode)"
  role             = aws_iam_role.guard.arn
  runtime          = "python3.13"
  handler          = "guard.handler"
  filename         = data.archive_file.guard.output_path
  source_code_hash = data.archive_file.guard.output_base64sha256
  timeout          = 300
  memory_size      = 256

  tags = local.tags

  depends_on = [
    aws_cloudwatch_log_group.guard,
    aws_iam_role_policy_attachment.guard_basic,
  ]
}
