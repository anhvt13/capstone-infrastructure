"""Fake AWS clients. They imitate only what the scripts call."""

from datetime import datetime, timedelta, timezone

NOW = datetime(2027, 1, 1, 10, 10, tzinfo=timezone.utc)
ACCOUNT = "123456789012"
TOKYO_ARN = "arn:aws:rds:ap-northeast-1:%s:cluster:capstone-dr-cluster" % ACCOUNT
SINGAPORE_ARN = "arn:aws:rds:ap-southeast-1:%s:cluster:capstone-cluster" % ACCOUNT
DOCUMENT = "capstone-dr-promote-database"

CONFIG = dict(
    Region="ap-northeast-1",
    PrimaryRegion="ap-southeast-1",
    DocumentName=DOCUMENT,
    GlobalClusterId="capstone-global-cluster",
    TargetClusterArn=TOKYO_ARN,
    TargetClusterId="capstone-dr-cluster",
    PrimaryClusterId="capstone-cluster",
    ConfirmedAlarmName="capstone-dr-primary-db-outage-confirmed",
    HealthAlarmName="capstone-dr-system-health-check",
    HealthCheckFunctionName="capstone-dr-primary-health-check",
    EcsCluster="capstone-ecs-cluster",
    EcsServices=["driver-service", "bff-client"],
)


def run(execution_id, minutes_ago=0, status="InProgress"):
    return dict(
        AutomationExecutionId=execution_id,
        DocumentName=DOCUMENT,
        AutomationExecutionStatus=status,
        ExecutionStartTime=NOW - timedelta(minutes=minutes_ago),
    )


class World:
    """One healthy-to-promote situation. Tests change the attributes they care about."""

    def __init__(self):
        self.tokyo_is_writer = False
        self.tokyo_member = True
        self.failover_state = None
        self.global_error = None
        self.alarm_state = "ALARM"
        self.alarm_error = None
        self.runs = [run("me")]
        self.force_fail = "false"
        self.lambda_error = None
        self.singapore_error = None
        self.singapore_status = "available"
        self.lag_values = [850.0]
        self.cluster_status = "available"
        self.instance_status = "available"
        self.page_size = 50

    def client(self, service, region, short_timeout=False):
        if region == "ap-southeast-1":
            # Every Singapore call must use the short timeout.
            assert short_timeout
        return Fake(self, region)


class Fake:
    def __init__(self, world, region):
        self.w, self.region = world, region

    def describe_global_clusters(self, GlobalClusterIdentifier):
        if self.w.global_error:
            raise self.w.global_error
        members = [dict(DBClusterArn=SINGAPORE_ARN, IsWriter=not self.w.tokyo_is_writer)]
        if self.w.tokyo_member:
            members.append(dict(DBClusterArn=TOKYO_ARN, IsWriter=self.w.tokyo_is_writer))
        cluster = dict(Status="available", GlobalClusterMembers=members)
        if self.w.failover_state:
            cluster["FailoverState"] = self.w.failover_state
        return dict(GlobalClusters=[cluster])

    def describe_db_clusters(self, DBClusterIdentifier):
        if self.region == "ap-southeast-1":
            if self.w.singapore_error:
                raise self.w.singapore_error
            return dict(DBClusters=[dict(Status=self.w.singapore_status)])
        members = [
            dict(DBInstanceIdentifier="dr-capstone-primary-instance", IsClusterWriter=True),
            dict(DBInstanceIdentifier="dr-capstone-replica-instance", IsClusterWriter=False),
        ]
        return dict(DBClusters=[dict(Status=self.w.cluster_status, DBClusterMembers=members)])

    def describe_db_instances(self, DBInstanceIdentifier):
        return dict(DBInstances=[dict(DBInstanceStatus=self.w.instance_status)])

    def describe_alarms(self, AlarmNames, AlarmTypes=("MetricAlarm",)):
        if self.w.alarm_error:
            raise self.w.alarm_error
        out = dict(CompositeAlarms=[], MetricAlarms=[])
        # Like CloudWatch, composite alarms are returned only when asked for.
        for kind, name in (("CompositeAlarm", CONFIG["ConfirmedAlarmName"]), ("MetricAlarm", CONFIG["HealthAlarmName"])):
            if kind in AlarmTypes and name in AlarmNames:
                out[kind + "s"].append(dict(AlarmName=name, StateValue=self.w.alarm_state, StateUpdatedTimestamp=NOW))
        return out

    def get_metric_data(self, MetricDataQueries, StartTime, EndTime, ScanBy):
        times = [NOW for _ in self.w.lag_values]
        return dict(
            MetricDataResults=[dict(Id=q["Id"], Values=self.w.lag_values, Timestamps=times) for q in MetricDataQueries]
        )

    def get_function_configuration(self, FunctionName):
        if self.w.lambda_error:
            raise self.w.lambda_error
        return dict(Environment=dict(Variables=dict(FORCE_FAIL=self.w.force_fail)))

    def describe_automation_executions(self, Filters, NextToken="0"):
        start = int(NextToken)
        page = dict(AutomationExecutionMetadataList=self.w.runs[start:start + self.w.page_size])
        if start + self.w.page_size < len(self.w.runs):
            page["NextToken"] = str(start + self.w.page_size)
        return page

    def describe_services(self, cluster, services):
        if self.w.singapore_error:
            raise self.w.singapore_error
        return dict(services=[dict(serviceName=s, runningCount=1, desiredCount=2) for s in services])
