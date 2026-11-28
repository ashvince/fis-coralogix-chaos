include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("root.hcl"))}/_envcommon/chaos-runner.hcl"
  expose         = true
  merge_strategy = "deep"
}

inputs = {
  coralogix_api_key_secret_arn = "arn:aws:secretsmanager:eu-west-2:111111111111:secret:coralogix/query-api-key-AbCdEf"
  slack_webhook_secret_arn     = "arn:aws:secretsmanager:eu-west-2:111111111111:secret:chaos/slack-webhook-AbCdEf"
}
