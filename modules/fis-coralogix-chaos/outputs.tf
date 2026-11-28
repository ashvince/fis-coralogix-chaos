output "state_machine_arn" {
  description = "Start a run with input {\"experiment\": \"<key>\"} (add \"dry_run\": true to skip all FIS actions)."
  value       = aws_sfn_state_machine.runner.arn
}

output "mode" {
  description = "\"production\" (guarded, stops on breach) or \"observe\" (runs to completion, full failure report)."
  value       = local.mode
}

output "experiment_template_ids" {
  description = "FIS experiment template IDs by experiment key."
  value       = { for k, t in aws_fis_experiment_template.this : k => t.id }
}

output "fis_role_arn" {
  description = "FIS execution role. Bind it in-cluster for aws:eks:pod-* actions."
  value       = aws_iam_role.fis.arn
}

output "guard_function_name" {
  value = aws_lambda_function.guard.function_name
}

output "guard_alarm_arns" {
  description = "FIS stop-condition alarms (empty in observe mode)."
  value       = local.stop_alarm_arns
}

output "report_location" {
  value = "s3://${local.report_bucket}/${var.report_prefix}"
}

output "start_command" {
  description = "Example CLI command to start a run of the first experiment."
  value       = "aws stepfunctions start-execution --state-machine-arn ${aws_sfn_state_machine.runner.arn} --input '{\"experiment\":\"${keys(var.experiments)[0]}\"}'"
}
