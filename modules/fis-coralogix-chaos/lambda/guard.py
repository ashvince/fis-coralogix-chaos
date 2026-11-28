"""Chaos guard: bridges Coralogix error signals to AWS FIS.

Invoked by the chaos-runner state machine as {"action": <name>, "state": {...}}; every action
returns the updated state, which Step Functions passes to the next step.

Actions:
  baseline   resolve the template, measure pre-experiment error ratios, decide if healthy
  arm        publish a heartbeat and ErrorBreach=0 so the guard alarms leave ALARM
  alarms_ok  production only: confirm no guard alarm is in ALARM before starting
  start      start the FIS experiment (dry_run -> actionsMode=skip-all)
  check      query Coralogix, track breaches, publish metrics, stop FIS on breach (production),
             poll FIS status, set done
  report     write JSON + Markdown report to S3, optionally post to Slack
  abort      error path: stop FIS (production), best-effort report
"""

import datetime as dt
import json
import logging
import os
import time
import urllib.parse
import urllib.request
import uuid

import boto3

log = logging.getLogger()
log.setLevel(logging.INFO)

with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "config.json")) as _f:
    CFG = json.load(_f)

BASE_URL = f"https://api.{CFG['coralogix']['domain']}"
PRODUCTION = bool(CFG["production"])
RUNNING = {"pending", "initiating", "running", "stopping"}
TERMINAL = {"completed", "stopped", "failed", "cancelled"}

fis = boto3.client("fis")
cw = boto3.client("cloudwatch")
s3 = boto3.client("s3")
secrets = boto3.client("secretsmanager")
_secret_cache = {}


# --------------------------------------------------------------------------- helpers

def _secret(arn):
    if arn not in _secret_cache:
        _secret_cache[arn] = secrets.get_secret_value(SecretId=arn)["SecretString"].strip()
    return _secret_cache[arn]


def _iso(ts):
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _http(method, url, headers, body=None, timeout=60):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode()


def _cx_headers():
    key = _secret(CFG["coralogix"]["api_key_secret_arn"])
    return {"Authorization": f"Bearer {key}", "Content-Type": "application/json"}


def _dig(obj, path):
    """Read a dotted path ("a.b.c") from nested dicts; also accepts a literal dotted key."""
    if path in obj:
        return obj[path]
    cur = obj
    for part in path.split("."):
        if not isinstance(cur, dict) or part not in cur:
            return None
        cur = cur[part]
    return cur


def _to_float(v):
    try:
        f = float(v)
    except (TypeError, ValueError):
        return None
    return None if f != f else f  # drop NaN


def _promql(q, start, end):
    window = f"{max(int(end - start), 60)}s"
    expr = q["query"].replace("$__range", window)
    url = f"{BASE_URL}/metrics/api/v1/query?" + urllib.parse.urlencode({"query": expr, "time": f"{end:.0f}"})
    resp = json.loads(_http("GET", url, _cx_headers()))
    if resp.get("status") != "success":
        raise RuntimeError(f"PromQL query {q['name']!r} failed: {resp.get('error') or resp}")
    out = {}
    for series in resp.get("data", {}).get("result", []):
        value = _to_float(series.get("value", [None, None])[1])
        if value is not None:
            out[str(series.get("metric", {}).get(q["group_by"], "all"))] = value
    return out


def _dataprime(q, start, end):
    body = {
        "query": q["query"],
        "metadata": {
            "syntax": "QUERY_SYNTAX_DATAPRIME",
            "tier": CFG["coralogix"]["tier"],
            "startDate": _iso(start),
            "endDate": _iso(end),
            "limit": 5000,
        },
    }
    raw = _http("POST", f"{BASE_URL}/api/v1/dataprime/query", _cx_headers(), body, timeout=120)
    out = {}
    # The response is newline-delimited JSON: a queryId message, then result batches.
    for line in raw.splitlines():
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        if msg.get("error"):
            raise RuntimeError(f"DataPrime query {q['name']!r} failed: {msg['error']}")
        for row in (msg.get("result") or {}).get("results", []):
            data = row.get("userData")
            data = json.loads(data) if isinstance(data, str) else (data or {})
            value = _to_float(_dig(data, q["value_field"]))
            if value is None:
                continue
            group = _dig(data, q["group_by"])
            out[str(group if group is not None else "all")] = value
    return out


def _run(q, start, end):
    return (_promql if q["kind"] == "promql" else _dataprime)(q, start, end)


def _threshold(q, baseline_value):
    return max(q["floor"], (baseline_value or 0.0) * q["multiplier"])


def _publish(breach=None, heartbeat=True):
    dims = [{"Name": "Runner", "Value": CFG["name"]}]
    data = []
    if breach is not None:
        data.append({"MetricName": "ErrorBreach", "Dimensions": dims, "Value": float(breach), "Unit": "Count"})
    if heartbeat:
        data.append({"MetricName": "Heartbeat", "Dimensions": dims, "Value": 1.0, "Unit": "Count"})
    if data:
        cw.put_metric_data(Namespace=CFG["metric_namespace"], MetricData=data)


def _event(name, state, **extra):
    """Structured log line. If Lambda logs are shipped to Coralogix, these mark the fault window."""
    log.info(json.dumps({
        "chaos_event": name,
        "runner": CFG["name"],
        "mode": "production" if PRODUCTION else "observe",
        "experiment": state.get("experiment"),
        "experiment_id": state.get("experiment_id"),
        **extra,
    }, default=str))


def _stop(state, reason):
    if state.get("stop_requested") or not state.get("experiment_id"):
        return
    try:
        fis.stop_experiment(id=state["experiment_id"])
    except fis.exceptions.ConflictException:
        pass  # already finishing
    state["stop_requested"] = True
    state["stop_reason"] = reason
    _event("chaos_stop_requested", state, reason=reason)


# --------------------------------------------------------------------------- actions

def baseline(state):
    exp = state.get("experiment")
    template_id = CFG["templates"].get(exp)
    if not template_id:
        raise ValueError(f"Unknown experiment {exp!r}. Known: {sorted(CFG['templates'])}")

    end = time.time()
    start = end - CFG["baseline_minutes"] * 60
    base, unhealthy = {}, []
    for sig in CFG["signals"]:
        values = _run(sig, start, end)
        base[sig["name"]] = values
        for group, ratio in values.items():
            if ratio > sig["max_baseline_ratio"]:
                unhealthy.append({"signal": sig["name"], "group": group, "ratio": ratio, "max": sig["max_baseline_ratio"]})

    state.update({
        "template_id": template_id,
        "production": PRODUCTION,
        "baseline": base,
        "baseline_window": [start, end],
        "healthy": not unhealthy,
        "unhealthy": unhealthy,
        "breach_counts": {},
        "peaks": {},
        "breaching": [],
        "breaches": [],
        "poll_errors": 0,
        "recent_errors": [],
    })
    _event("chaos_baseline", state, healthy=not unhealthy, unhealthy=unhealthy[:10])
    return state


def arm(state):
    _publish(breach=0, heartbeat=True)
    return state


def alarms_ok(state):
    _publish(breach=0, heartbeat=True)
    if not PRODUCTION or not CFG["alarm_names"]:
        state["alarms_ok"] = True
        return state
    resp = cw.describe_alarms(AlarmNames=CFG["alarm_names"])
    states = {a["AlarmName"]: a["StateValue"] for a in resp.get("MetricAlarms", [])}
    state["alarm_states"] = states
    state["alarms_ok"] = all(states.get(n) not in (None, "ALARM") for n in CFG["alarm_names"])
    return state


def start(state):
    kwargs = {
        "clientToken": str(uuid.uuid4()),
        "experimentTemplateId": state["template_id"],
        "tags": {
            "chaos:runner": CFG["name"],
            "chaos:mode": "production" if PRODUCTION else "observe",
            "chaos:experiment": state["experiment"],
        },
    }
    if state.get("dry_run"):
        kwargs["experimentOptions"] = {"actionsMode": "skip-all"}
    resp = fis.start_experiment(**kwargs)
    state["experiment_id"] = resp["experiment"]["id"]
    state["start_time"] = time.time()
    state["done"] = False
    _event("chaos_start", state, template_id=state["template_id"], dry_run=bool(state.get("dry_run")))
    return state


def _evaluate(state, start, end):
    counts = state["breach_counts"]
    peaks = state["peaks"]
    breaching = []
    for sig in CFG["signals"]:
        current = _run(sig, start, end)
        base = state["baseline"].get(sig["name"], {})
        for group, ratio in current.items():
            key = f"{sig['name']}|{group}"
            thr = _threshold(sig, base.get(group))
            peaks[key] = max(peaks.get(key, 0.0), ratio)
            counts[key] = counts.get(key, 0) + 1 if ratio > thr else 0
            if counts[key] >= sig["consecutive"]:
                hit = {"signal": sig["name"], "group": group, "ratio": round(ratio, 5),
                       "threshold": round(thr, 5), "baseline": base.get(group)}
                breaching.append(hit)
                if not any(b["signal"] == hit["signal"] and b["group"] == group for b in state["breaches"]):
                    state["breaches"].append({**hit, "first_seen": _iso(end)})
    state["breaching"] = breaching
    return breaching


def check(state):
    now = time.time()
    try:
        breaching = _evaluate(state, now - CFG["check_window_seconds"], now)
        state["poll_errors"] = 0
        _publish(breach=1 if breaching else 0, heartbeat=True)
        if breaching:
            _event("chaos_breach", state, breaching=breaching[:10])
            if PRODUCTION:
                top = breaching[0]
                _stop(state, f"guard: {top['signal']}/{top['group']} at {top['ratio']:.2%} > {top['threshold']:.2%}")
    except Exception as exc:  # Coralogix unreachable, bad query, ...
        # No heartbeat this poll: in production the heartbeat alarm stops FIS if this persists.
        log.exception("Guard check failed")
        state["poll_errors"] = state.get("poll_errors", 0) + 1
        state["recent_errors"] = (state.get("recent_errors", []) + [f"{_iso(now)} {exc}"])[-5:]

    exp = fis.get_experiment(id=state["experiment_id"])["experiment"]
    status = exp["state"]["status"]
    state["fis_status"] = status
    state["fis_reason"] = exp["state"].get("reason")

    if status in RUNNING and now - state["start_time"] > CFG["max_experiment_seconds"]:
        _stop(state, f"max_experiment_seconds ({CFG['max_experiment_seconds']}) reached")

    state["done"] = status in TERMINAL
    if state["done"]:
        state["end_time"] = now
        _event("chaos_end", state, fis_status=status, fis_reason=state["fis_reason"])
    return state


def _compare(queries, baseline_by_name, b_window, e_window, peaks=None, top=None):
    """Run each query over the experiment window and compare with its baseline per group."""
    sections = []
    for q in queries:
        section = {"name": q["name"], "rows": [], "error": None}
        try:
            during = _run(q, *e_window)
            if baseline_by_name is not None and q["name"] in baseline_by_name:
                base = baseline_by_name[q["name"]]
            else:
                base = _run(q, *b_window) if b_window else {}
        except Exception as exc:
            section["error"] = str(exc)
            sections.append(section)
            continue
        for group in sorted(set(during) | set(base)):
            b, d = base.get(group), during.get(group, 0.0)
            thr = _threshold(q, b)
            row = {"group": group, "baseline": b, "during": d, "threshold": thr, "failed": d > thr}
            if peaks is not None:
                row["peak"] = peaks.get(f"{q['name']}|{group}")
                row["failed"] = row["failed"] or (row["peak"] or 0) > thr
            section["rows"].append(row)
        section["rows"].sort(key=lambda r: (not r["failed"], -(r.get("peak") or r["during"] or 0)))
        limit = top or q.get("top")
        if limit:
            section["rows"] = section["rows"][:limit]
        sections.append(section)
    return sections


def _pct(v):
    return "-" if v is None else f"{v:.2%}"


def _markdown(doc):
    lines = [
        f"# Chaos report: {doc['experiment']} ({doc['mode']})",
        "",
        f"- Experiment: `{doc['experiment_id']}` (template `{doc['template_id']}`)",
        f"- Window: {doc['start']} to {doc['end']}",
        f"- FIS status: **{doc['fis_status']}** {doc.get('fis_reason') or ''}".rstrip(),
        f"- Stopped by guard: {'yes - ' + doc['stop_reason'] if doc['stopped_by_guard'] else 'no'}",
        f"- Guard poll errors: {doc['poll_errors']}",
        "",
    ]
    if doc.get("aborted"):
        lines += ["> Run aborted by an orchestration error; data may be partial.", ""]

    lines += ["## Breaches during the run", ""]
    if doc["breaches"]:
        lines += ["| Signal | Group | Ratio | Threshold | First seen |", "|---|---|---|---|---|"]
        lines += [f"| {b['signal']} | {b['group']} | {_pct(b['ratio'])} | {_pct(b['threshold'])} | {b['first_seen']} |"
                  for b in doc["breaches"]]
    else:
        lines.append("None.")
    lines.append("")

    sections = doc["services"] + (doc.get("breakdowns") or [])
    for title, secs in (("Services", doc["services"]), ("Breakdowns", doc.get("breakdowns") or [])):
        for sec in secs:
            failed = [r for r in sec["rows"] if r["failed"]]
            if not doc["detail"] and not failed:
                continue
            lines += [f"## {title}: {sec['name']}", ""]
            if sec["error"]:
                lines += [f"Query failed: `{sec['error']}`", ""]
                continue
            rows = sec["rows"] if doc["detail"] else failed
            has_peak = any("peak" in r for r in rows)
            head = "| | Group | Baseline | During | " + ("Peak | " if has_peak else "") + "Threshold |"
            lines += [head, "|---|---|---|---|" + ("---|" if has_peak else "") + "---|"]
            for r in rows:
                mark = "FAILED" if r["failed"] else "ok"
                peak = f"{_pct(r.get('peak'))} | " if has_peak else ""
                lines.append(f"| {mark} | {r['group']} | {_pct(r['baseline'])} | {_pct(r['during'])} | {peak}{_pct(r['threshold'])} |")
            lines.append("")
    if not sections:
        lines.append("No services or breakdowns configured.")
    return "\n".join(lines) + "\n"


def report(state):
    end = state.get("end_time") or time.time()
    start_ts = state.get("start_time") or end
    b_window = tuple(state["baseline_window"]) if state.get("baseline_window") else None
    detail = (not PRODUCTION) or CFG["full_report_in_production"]

    started = bool(state.get("start_time")) and start_ts < end
    services = _compare(CFG["signals"], state.get("baseline", {}), b_window, (start_ts, end),
                        peaks=state.get("peaks", {})) if started else []
    breakdowns = _compare(CFG["report_queries"], None, b_window, (start_ts, end)) if detail and started else []

    exp_id = state.get("experiment_id") or "not-started"
    doc = {
        "runner": CFG["name"],
        "mode": "production" if PRODUCTION else "observe",
        "detail": detail,
        "experiment": state.get("experiment"),
        "experiment_id": exp_id,
        "template_id": state.get("template_id"),
        "dry_run": bool(state.get("dry_run")),
        "start": _iso(start_ts),
        "end": _iso(end),
        "fis_status": state.get("fis_status", "unknown"),
        "fis_reason": state.get("fis_reason"),
        "stopped_by_guard": bool(state.get("stop_requested")),
        "stop_reason": state.get("stop_reason"),
        "poll_errors": state.get("poll_errors", 0),
        "recent_errors": state.get("recent_errors", []),
        "aborted": bool(state.get("aborted")),
        "error": state.get("error"),
        "breaches": state.get("breaches", []),
        "services": services,
        "breakdowns": breakdowns,
    }

    stamp = dt.datetime.fromtimestamp(start_ts, dt.timezone.utc).strftime("%Y-%m-%dT%H%M%SZ")
    key = f"{CFG['report_prefix']}{state.get('experiment')}/{stamp}-{exp_id}"
    s3.put_object(Bucket=CFG["report_bucket"], Key=f"{key}.json", Body=json.dumps(doc, indent=2, default=str).encode(),
                  ContentType="application/json")
    s3.put_object(Bucket=CFG["report_bucket"], Key=f"{key}.md", Body=_markdown(doc).encode(), ContentType="text/markdown")
    state["report"] = f"s3://{CFG['report_bucket']}/{key}.md"

    if CFG.get("slack_webhook_secret_arn"):
        try:
            _http("POST", _secret(CFG["slack_webhook_secret_arn"]), {"Content-Type": "application/json"},
                  {"text": _slack_summary(doc, state["report"])}, timeout=10)
        except Exception:
            log.exception("Slack notification failed")

    # Keep the state small for Step Functions.
    for k in ("baseline", "peaks", "breach_counts"):
        state.pop(k, None)
    _event("chaos_report", state, report=state["report"])
    return state


def _slack_summary(doc, location):
    failed = [(s["name"], r) for s in doc["services"] + doc["breakdowns"] for r in s["rows"] if r["failed"]]
    head = (f"*Chaos {doc['mode']}*: `{doc['experiment']}` finished *{doc['fis_status']}*"
            + (f", stopped by guard ({doc['stop_reason']})" if doc["stopped_by_guard"] else ""))
    if not failed:
        return f"{head}\nNo failing services or endpoints.\nReport: {location}"
    body = "\n".join(f"- {name}: {r['group']} {_pct(r['baseline'])} -> {_pct(r.get('peak') or r['during'])}"
                     for name, r in failed[:15])
    more = f"\n...and {len(failed) - 15} more" if len(failed) > 15 else ""
    return f"{head}\n{len(failed)} failing:\n{body}{more}\nReport: {location}"


def abort(state):
    state["aborted"] = True
    _event("chaos_abort", state, error=state.get("error"))
    if PRODUCTION:
        try:
            _stop(state, "orchestration error")
        except Exception:
            log.exception("Could not stop experiment during abort")
    try:
        state = report(state)
    except Exception:
        log.exception("Best-effort report failed")
    return state


ACTIONS = {
    "baseline": baseline,
    "arm": arm,
    "alarms_ok": alarms_ok,
    "start": start,
    "check": check,
    "report": report,
    "abort": abort,
}


def handler(event, _context):
    action = event.get("action")
    if action not in ACTIONS:
        raise ValueError(f"Unknown action {action!r}")
    return ACTIONS[action](dict(event.get("state") or {}))
