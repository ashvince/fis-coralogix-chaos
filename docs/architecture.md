# Architecture: FIS chaos runner with Coralogix guard

**Coralogix detects, a CloudWatch alarm stops FIS.**

This page is a written copy of the
[design whiteboard](https://claude.ai/artifact/QvkBcr2PLd7bxG8EQJ1iXG). GitHub renders the
diagram below; if the two drift apart, this file follows the code.

```mermaid
flowchart LR
    subgraph SFN["Step Functions: chaos-runner (input: experiment, dry_run)"]
        direction LR
        P["1 Preflight<br/>run lock free?<br/>baseline healthy?"]
        B["2 Baseline<br/>15 min of error ratios<br/>per service + RUM"]
        S["3 Start FIS<br/>template variant for<br/>the production flag"]
        W["4 Watch loop<br/>invoke guard every 30-60 s<br/>until FIS ends"]
        R["5 Report<br/>prod: summary + stop reason<br/>non-prod: what failed"]
        P --> B --> S --> W --> R
    end

    FIS["FIS experiment<br/>AZ connectivity disrupt, AZ power,<br/>or EKS pod/node faults"]
    ALARM["CloudWatch alarm<br/>ErrorBreach >= 1<br/>missing heartbeat = breach (prod)"]
    GUARD["Guard Lambda<br/>ratio vs baseline, N polls in a row<br/>prod: also StopExperiment"]
    CX[("Coralogix<br/>EKS service errors<br/>Cx RUM errors")]
    REPORT["Non-prod failure report<br/>services, endpoints, RUM pages/API calls,<br/>recovery time - S3 + Slack"]

    S -- StartExperiment --> FIS
    W -- invoke --> GUARD
    GUARD -- "DataPrime / PromQL" --> CX
    GUARD -- "breach + heartbeat metrics" --> ALARM
    ALARM -. "stop (prod only)" .-> FIS
    R -- non-prod --> REPORT
    CX -. "query by service, route" .-> REPORT

    classDef step fill:#dbe8ff,stroke:#4a6fa5
    classDef alarm fill:#ffd9e1,stroke:#b0475e
    class P,B,S,W,R step
    class ALARM alarm
```

## Stages

| # | Stage | What happens | Code |
|---|---|---|---|
| 1 | Preflight | DynamoDB lock (one run per runner); refuse to start if any baseline ratio is above `max_baseline_ratio` | `AcquireLock`, `BaselineHealthy` |
| 2 | Baseline | Error ratio per group over the last `baseline_minutes` | `guard.baseline` |
| 3 | Start FIS | Arm the guard alarms (production), then `StartExperiment`; `dry_run` sets `actionsMode=skip-all` | `guard.arm`, `guard.alarms_ok`, `guard.start` |
| 4 | Watch loop | Every `poll_interval_seconds`: query Coralogix, publish `ErrorBreach` + `Heartbeat`, stop on breach in production, poll FIS status | `guard.check` |
| 5 | Report | JSON + Markdown to S3, optional Slack summary | `guard.report` |

On any failure the runner goes through `Abort`: it stops FIS (production only), writes a
partial report and releases the lock.

## Production flag

| | `production = true` | `production = false` |
|---|---|---|
| FIS stop condition | Guard alarms (breach + heartbeat) | None |
| On breach | Stop immediately | Record, keep running |
| Guard down / no data | Treated as breach | Ignored |
| Report | Summary + stop reason | Failures by service and endpoint |

## Breach rule

- **EKS:** 5xx or error-severity ratio per service.
- **RUM:** frontend errors, with a longer window and a minimum session count.
- **Breach:** ratio > max(`floor`, baseline x `multiplier`) for `consecutive` polls in a row.
  The defaults are a 1% floor, 3x and 2 polls; each signal can override them.

## Decisions and open questions

- **Production flag: runtime input, or fixed per AWS account?** Decided: fixed per account.
  It is set in `terragrunt/<env>/account.hcl`, so it can't be passed wrongly at runtime.
- **Do EKS services already send request/error metrics to Coralogix?** Open. Both paths are
  supported: PromQL signals for request metrics, DataPrime signals for log-based error ratios.
  Endpoint-level reporting needs a route field on request logs, or route labels on metrics.
