# fis-coralogix-chaos

A Terraform module that runs AWS FIS experiments (AZ connectivity loss, EKS pod/node faults,
anything FIS supports) while watching Coralogix for elevated error rates from EKS microservices
and Coralogix RUM. Terragrunt layout included.

```
modules/fis-coralogix-chaos/   the module
terragrunt/                    root.hcl, _envcommon/, nonprod/ (observe), prod/ (guarded)
```

## How it works

The full design is in [docs/architecture.md](docs/architecture.md), with a diagram and the
decisions made so far.

```
Step Functions "<name>-chaos-runner"   input: {"experiment": "<key>", "dry_run": false}

AcquireLock (DynamoDB) -> Baseline -> Arm -> AlarmsOk -> Start FIS -> [Wait -> Check]* -> Report -> ReleaseLock
                            |                                           |
                            | refuses to start if error                 | Coralogix query (PromQL / DataPrime)
                            | rates are already high                    | -> ChaosGuard/ErrorBreach + Heartbeat metrics
                                                                        | -> production: StopExperiment on breach
```

| | `production = true` | `production = false` (observe) |
|---|---|---|
| FIS stop conditions | breach alarm + heartbeat alarm | none |
| Signal breaches | guard calls `StopExperiment` immediately; the alarm is the backup path | recorded, experiment keeps running |
| Guard dies / Coralogix unreachable | no heartbeat for `heartbeat_missing_minutes`, so the alarm stops FIS | ignored |
| Report | summary: breaches + stop reason | full: every service + endpoint/RUM breakdowns, failed rows first |

A group breaches when its error ratio is above `max(floor, baseline x multiplier)` for
`consecutive` polls. The baseline is the `baseline_minutes` before the start. Every run is capped
by `max_experiment_seconds` in either mode.

Reports land in S3 as `.json` and `.md` (`<prefix><experiment>/<timestamp>-<experiment-id>`),
with an optional Slack summary. The guard also writes structured `chaos_*` log lines (start,
breach, stop, end); if your Lambda logs ship to Coralogix, these mark the fault window.

## Prerequisites

1. **Coralogix API key** with log and metric query permissions (the `DataQuerying` preset),
   stored as a plain-string Secrets Manager secret. Add a Slack webhook URL secret too if you
   want notifications.
2. **Subnet tags** for AZ experiments (`chaos:eligible = true` in the example) and node group
   tags for node-loss experiments.
3. **EKS RBAC for pod actions.** The module creates an EKS access entry mapping the FIS role to
   the `fis-experiment` user. In each target namespace, apply something like the following
   (based on the AWS FIS EKS pod-action docs; check it against the current version):

   ```yaml
   apiVersion: v1
   kind: ServiceAccount
   metadata: { name: fis-experiment, namespace: checkout }
   ---
   apiVersion: rbac.authorization.k8s.io/v1
   kind: Role
   metadata: { name: fis-experiment, namespace: checkout }
   rules:
     - { apiGroups: [""], resources: ["serviceaccounts"], verbs: ["get"] }
     - { apiGroups: [""], resources: ["pods"], verbs: ["create", "get", "list", "delete", "deletecollection"] }
     - { apiGroups: [""], resources: ["pods/ephemeralcontainers"], verbs: ["update"] }
     - { apiGroups: [""], resources: ["pods/exec"], verbs: ["create"] }
     - { apiGroups: ["apps"], resources: ["deployments"], verbs: ["get"] }
   ---
   apiVersion: rbac.authorization.k8s.io/v1
   kind: RoleBinding
   metadata: { name: fis-experiment, namespace: checkout }
   subjects:
     - { kind: ServiceAccount, name: fis-experiment, namespace: checkout }
     - { apiGroup: rbac.authorization.k8s.io, kind: User, name: fis-experiment }
   roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: fis-experiment }
   ```
4. **Endpoint data in Coralogix.** The endpoint breakdown needs a route field on request logs
   (`$d.http.route` / `$d.http.status_code` in the example) or route labels on request metrics.

## Signal queries

- **PromQL** (`kind = "promql"`): an instant query evaluated at "now". Write `$__range` for the
  window, for example `rate(x[$__range])`. `group_by` is the label to group on. Endpoint:
  `https://api.<domain>/metrics/api/v1/query`.
- **DataPrime** (`kind = "dataprime"`): runs over the window. The query must output a ratio column
  (`value_field`, default `ratio`) and a group column (`group_by`, default `group`). Alias
  columns with `as`. Endpoint: `https://api.<domain>/api/v1/dataprime/query`.

The field names in `_envcommon/chaos-runner.hcl` (`$l.subsystemname`, `$d.http.*`,
`$d.cx_rum.*`) are examples. Run each query in Coralogix Explore first and adjust it to your
schema; a query that returns nothing never breaches.

## Running

```bash
cd terragrunt/nonprod/eu-west-2/chaos-runner && terragrunt apply

# dry run: the whole pipeline runs, but FIS skips every action
aws stepfunctions start-execution --state-machine-arn <state_machine_arn> \
  --input '{"experiment":"az-a-connectivity","dry_run":true}'

# real run
aws stepfunctions start-execution --state-machine-arn <state_machine_arn> \
  --input '{"experiment":"eks-checkout-pod-delete"}'
```

Only one run per runner can be active at a time (DynamoDB lock). If a run is killed hard and
leaves the lock behind, delete item `pk = lock` from `<name>-chaos-lock`.

## Notes

- **Production flag:** it comes from `account.hcl`, so it is tied to the AWS account and not to
  a runtime input. For a hard guarantee, add an SCP in the production account that denies
  `fis:CreateExperimentTemplate` / `fis:UpdateExperimentTemplate` without stop conditions, or
  that limits `fis:StartExperiment` to the runner's Lambda role.
- **Heartbeat alarm:** it sits in ALARM between runs (no data). The Arm step publishes a
  heartbeat and waits 75 s, and the run refuses to start unless both guard alarms are out of
  ALARM.
- **Observe mode:** if the orchestration itself fails mid-run, the experiment is left to finish
  on its own (it is bounded by the FIS action durations), and a partial report is written.
- **Template changes:** changing `production` replaces the stop conditions in place on every
  template.
- **Tests:** the guard Lambda has been exercised offline with stubbed AWS and Coralogix responses
  (production and observe runs, the abort path). The Terraform has not been run through
  `terraform validate` here, so run `terragrunt validate` / `plan` first.
