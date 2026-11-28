include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("root.hcl"))}/_envcommon/chaos-runner.hcl"
  expose         = true
  merge_strategy = "deep"
}

inputs = {
  coralogix_api_key_secret_arn = "arn:aws:secretsmanager:eu-west-2:222222222222:secret:coralogix/query-api-key-AbCdEf"
  slack_webhook_secret_arn     = "arn:aws:secretsmanager:eu-west-2:222222222222:secret:chaos/slack-webhook-AbCdEf"
  breach_alarm_actions         = ["arn:aws:sns:eu-west-2:222222222222:oncall-chaos"]

  # Production: shorter runs and a faster dead-guard stop.
  max_experiment_seconds    = 1800
  heartbeat_missing_minutes = 2
}
