"""assess and recheck steps of capstone-dr-promote-database.

Reads only. Applies the five stop rules (spec 5.2), works out the effective mode and builds the
evidence summary for the approver. A failed evidence read is shown as unknown and never stops the run.

SSM substitutes double curly braces anywhere in the document, so this file must not contain any.
"""

import time
from datetime import datetime, timedelta, timezone

ACTIVE_STATUSES = ("Pending", "InProgress", "Waiting")
SUMMARY_LIMIT = 4096
NO_ANSWER = "no answer"


def aws_client(service, region, short_timeout=False):
    import boto3
    from botocore.config import Config

    config = None
    if short_timeout:
        # Singapore may be down: give up quickly instead of holding up the run.
        config = Config(connect_timeout=5, read_timeout=5, retries=dict(total_max_attempts=1))
    return boto3.client(service, region_name=region, config=config)


def handler(events, context, client=aws_client, sleep=time.sleep, now=None):
    now = now or datetime.now(timezone.utc)
    cfg = events["Config"]
    region = cfg["Region"]

    mode = "failover" if events.get("Mode") == "failover" else "dry_run"
    drill = read_drill(client, cfg)
    if drill is True:
        mode = "dry_run"

    rds = client("rds", region)
    cluster, members, read_error = read_global_cluster(rds, cfg)
    target = next((m for m in members if m.get("DBClusterArn") == cfg["TargetClusterArn"]), None)
    alarms = read_alarms(client("cloudwatch", region), cfg)

    stop_reason = stop_rule(events, cfg, client, sleep, cluster, target, read_error, alarms)

    lag = read_lag(client("cloudwatch", region), cfg, now)
    singapore = read_singapore(client, cfg)

    summary = build_summary(
        mode=mode,
        drill=drill,
        incident_time=events.get("IncidentTime") or "",
        alarm_check=events.get("AlarmCheck"),
        alarms=alarms,
        cfg=cfg,
        cluster=cluster,
        members=members,
        tokyo=tokyo_status(rds, cfg),
        lag=lag,
        singapore=singapore,
    )
    return dict(
        Decision="stop" if stop_reason else "proceed",
        StopReason=stop_reason or "none",
        EffectiveMode=mode,
        Summary=summary,
        ApprovalMessage=build_approval_message(mode, members, lag, singapore, events.get("ExecutionId")),
    )


# ---------------------------------------------------------------- stop rules


def stop_rule(events, cfg, client, sleep, cluster, target, read_error, alarms):
    """Returns why the run must end without a failover, or None."""
    # Rule 5 comes first, because rules 1 and 2 need what it reads.
    if cluster is None:
        return "Rule 5: the global cluster cannot be read from Tokyo (%s)" % read_error
    if target is None:
        return "Rule 5: the Tokyo cluster is not a member of the global cluster"
    if target.get("IsWriter"):
        return "Rule 1: Tokyo is already the writer"
    if cluster.get("FailoverState"):
        status = cluster["FailoverState"].get("Status", "unknown")
        return "Rule 2: a failover or switchover is already in progress (%s)" % status

    older = older_run(client("ssm", cfg["Region"]), cfg["DocumentName"], events["ExecutionId"], sleep)
    if older:
        return "Rule 3: an older run is still active (%s)" % older

    # Only the exact word "skip" turns rule 4 off.
    if events.get("AlarmCheck") != "skip":
        state = alarms.get(cfg["ConfirmedAlarmName"])
        if state is None:
            return "Rule 4: the CONFIRMED alarm cannot be read, so it is not known to be in ALARM"
        if state[0] != "ALARM":
            return "Rule 4: the CONFIRMED alarm is %s, not ALARM" % state[0]
    return None


def older_run(ssm, document_name, execution_id, sleep):
    """ID of an active run that started before this one, or None. Errors are not caught."""
    for attempt in range(3):
        runs = list_runs(ssm, document_name)
        own = next((r for r in runs if r["AutomationExecutionId"] == execution_id), None)
        if own:
            break
        sleep(5)

    others = [
        r for r in runs
        if r["AutomationExecutionId"] != execution_id and r["AutomationExecutionStatus"] in ACTIVE_STATUSES
    ]
    if own:
        # Equal start times are decided by execution ID, so exactly one run continues.
        mine = (own["ExecutionStartTime"], execution_id)
        others = [r for r in others if (r["ExecutionStartTime"], r["AutomationExecutionId"]) < mine]
    # If this run is not listed, any other active run counts as older.
    return min(r["AutomationExecutionId"] for r in others) if others else None


def list_runs(ssm, document_name):
    runs, token = [], None
    while True:
        args = dict(Filters=[dict(Key="DocumentNamePrefix", Values=[document_name])])
        if token:
            args["NextToken"] = token
        page = ssm.describe_automation_executions(**args)
        runs += page.get("AutomationExecutionMetadataList", [])
        token = page.get("NextToken")
        if not token:
            return [r for r in runs if r.get("DocumentName") == document_name]


# ---------------------------------------------------------------- reads


def error_text(err):
    return ("%s: %s" % (type(err).__name__, err))[:200]


def read_drill(client, cfg):
    """True or False, or None when the health-check function cannot be read."""
    try:
        conf = client("lambda", cfg["Region"]).get_function_configuration(
            FunctionName=cfg["HealthCheckFunctionName"]
        )
        return conf["Environment"]["Variables"]["FORCE_FAIL"] == "true"
    except Exception:
        return None


def read_global_cluster(rds, cfg):
    try:
        clusters = rds.describe_global_clusters(GlobalClusterIdentifier=cfg["GlobalClusterId"])
        cluster = clusters["GlobalClusters"][0]
        return cluster, cluster.get("GlobalClusterMembers", []), None
    except Exception as err:
        return None, [], error_text(err)


def read_alarms(cloudwatch, cfg):
    """Alarm name -> (state, since)."""
    try:
        page = cloudwatch.describe_alarms(
            AlarmNames=[cfg["ConfirmedAlarmName"], cfg["HealthAlarmName"]],
            # Without this, composite alarms are left out.
            AlarmTypes=["CompositeAlarm", "MetricAlarm"],
        )
        found = page.get("CompositeAlarms", []) + page.get("MetricAlarms", [])
        return dict((a["AlarmName"], (a["StateValue"], a.get("StateUpdatedTimestamp"))) for a in found)
    except Exception:
        return dict()


def tokyo_status(rds, cfg):
    try:
        cluster = rds.describe_db_clusters(DBClusterIdentifier=cfg["TargetClusterId"])["DBClusters"][0]
        instances = [
            rds.describe_db_instances(DBInstanceIdentifier=m["DBInstanceIdentifier"])["DBInstances"][0]
            for m in cluster.get("DBClusterMembers", [])
        ]
        available = sum(1 for i in instances if i["DBInstanceStatus"] == "available")
        text = "cluster %s, %d of %d instances available" % (cluster["Status"], available, len(instances))
        if cluster["Status"] != "available" or not instances or available < len(instances):
            text = "WARNING: " + text
        return text
    except Exception:
        return "unknown (read failed)"


def read_lag(cloudwatch, cfg, now):
    """Metric name -> (last value, its time), None for no data."""
    names = ("AuroraGlobalDBRPOLag", "AuroraGlobalDBReplicationLag")
    queries = [
        dict(
            Id="m%d" % i,
            MetricStat=dict(
                Metric=dict(
                    Namespace="AWS/RDS",
                    MetricName=name,
                    Dimensions=[dict(Name="DBClusterIdentifier", Value=cfg["TargetClusterId"])],
                ),
                Period=60,
                Stat="Maximum",
            ),
        )
        for i, name in enumerate(names)
    ]
    try:
        results = cloudwatch.get_metric_data(
            MetricDataQueries=queries,
            StartTime=now - timedelta(minutes=30),
            EndTime=now,
            ScanBy="TimestampDescending",
        )["MetricDataResults"]
    except Exception:
        return dict((name, "unknown (read failed)") for name in names)
    values = dict((r["Id"], r) for r in results)
    lag = dict()
    for i, name in enumerate(names):
        result = values.get("m%d" % i, dict())
        if result.get("Values"):
            lag[name] = "%d ms, last reported %s" % (result["Values"][0], clock(result["Timestamps"][0]))
        else:
            lag[name] = "no data in the last 30 minutes"
    return lag


def read_singapore(client, cfg):
    region = cfg["PrimaryRegion"]
    out = dict()
    try:
        rds = client("rds", region, short_timeout=True)
        cluster = rds.describe_db_clusters(DBClusterIdentifier=cfg["PrimaryClusterId"])["DBClusters"][0]
        out["aurora"] = cluster["Status"]
    except Exception:
        out["aurora"] = NO_ANSWER

    names = cfg["EcsServices"]
    try:
        ecs = client("ecs", region, short_timeout=True)
        found = ecs.describe_services(cluster=cfg["EcsCluster"], services=names)["services"]
        counts = dict(
            (s["serviceName"], "%d of %d tasks running" % (s["runningCount"], s["desiredCount"])) for s in found
        )
        for name in names:
            out[name] = counts.get(name, "not found")
    except Exception:
        for name in names:
            out[name] = NO_ANSWER
    return out


# ---------------------------------------------------------------- summary


def clock(value):
    return value.astimezone(timezone.utc).strftime("%H:%M UTC") if value else "unknown time"


def short_name(arn):
    return arn.split(":")[-1]


def build_approval_message(mode, members, lag, singapore, execution_id):
    """The aws:approve message. SSM rejects line breaks in it, so the full report is sent separately."""
    writers = [short_name(m["DBClusterArn"]) for m in members if m.get("IsWriter")]
    text = (
        "[%s] Capstone DR: approve promotion of the Tokyo database? Writer: %s. Singapore Aurora: %s. RPO lag: %s. "
        "Read the email 'Capstone DR: evidence for approval' for run %s before deciding. "
        "Approving loses writes not yet replicated, and Singapore loses its writable database."
        % (
            mode.upper(),
            ", ".join(writers) or "unknown",
            singapore["aurora"],
            lag["AuroraGlobalDBRPOLag"],
            execution_id,
        )
    )
    return " ".join(text.split())[:SUMMARY_LIMIT]


def build_summary(mode, drill, incident_time, alarm_check, alarms, cfg, cluster, members, tokyo, lag, singapore):
    lines = ["[%s] Capstone DR: approve promotion of the Tokyo database?" % mode.upper(), ""]
    if drill is True:
        lines.append("DRILL: the health check is forced to fail. This run is a dry run.")
    elif drill is None:
        lines.append("Drill status unknown: the health-check function could not be read.")

    for label, name in (("CONFIRMED", "ConfirmedAlarmName"), ("Health check", "HealthAlarmName")):
        state = alarms.get(cfg[name])
        lines.append("%s: %s" % (label, "%s since %s" % (state[0], clock(state[1])) if state else "unknown"))
    if incident_time:
        lines.append("Incident time: %s" % incident_time[:40])
    if alarm_check == "skip":
        lines.append("Alarm check SKIPPED by the person who started this run.")

    writers = [short_name(m["DBClusterArn"]) for m in members if m.get("IsWriter")]
    lines.append(
        "Global cluster: %s, writer: %s, failover in progress: %s"
        % (
            cluster.get("Status", "unknown") if cluster else "unknown",
            ", ".join(writers) or "unknown",
            ("yes" if cluster.get("FailoverState") else "no") if cluster else "unknown",
        )
    )
    lines.append("Tokyo: %s" % tokyo)
    lines.append("RPO lag: %s" % lag["AuroraGlobalDBRPOLag"])
    lines.append("Replication lag: %s" % lag["AuroraGlobalDBReplicationLag"])
    lines.append("Singapore Aurora: %s" % singapore["aurora"])
    for name in cfg["EcsServices"]:
        lines.append("Singapore %s: %s" % (name, singapore[name]))

    lines += [
        "",
        "If you approve: Tokyo becomes the writer. Writes not yet replicated are lost.",
        "Singapore loses its writable database, even if its application is healthy.",
        "",
        "How to read it (Singapore):",
        "- Aurora available, tasks missing: application failure. Reject and fix the application.",
        "- Aurora available, tasks complete: check Valkey, Cognito, RDS Proxy, deployments, network. Reject.",
        "- Aurora not available: check RDS events and AWS Health. Approve if it will not recover soon.",
        "- No answer: confirm the outage from outside Tokyo first, then approve.",
    ]
    return "\n".join(lines)[:SUMMARY_LIMIT]
