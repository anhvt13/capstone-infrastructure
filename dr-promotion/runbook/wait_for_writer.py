"""waitForWriter step of capstone-dr-promote-database.

Polls until Tokyo is the writer and usable. Raises after 9 minutes, so SSM starts the next attempt.

SSM substitutes double curly braces anywhere in the document, so this file must not contain any.
"""

import time

POLL_SECONDS = 15
# aws:executeScript stops at 10 minutes.
ATTEMPT_SECONDS = 540


def aws_client(service, region):
    import boto3

    return boto3.client(service, region_name=region)


def handler(events, context, client=aws_client, sleep=time.sleep, monotonic=time.monotonic):
    rds = client("rds", events["Region"])
    deadline = monotonic() + ATTEMPT_SECONDS
    while True:
        try:
            ready, state = check(rds, events)
        except Exception as err:
            # Reads can fail while the cluster changes role. Keep polling.
            ready, state = False, "%s: %s" % (type(err).__name__, err)
        if ready:
            return dict(Writer=events["TargetClusterArn"], State=state)
        if monotonic() + POLL_SECONDS > deadline:
            raise RuntimeError("Tokyo is not ready yet: %s" % state)
        sleep(POLL_SECONDS)


def check(rds, events):
    members = rds.describe_global_clusters(GlobalClusterIdentifier=events["GlobalClusterId"])
    members = members["GlobalClusters"][0]["GlobalClusterMembers"]
    if not any(m["DBClusterArn"] == events["TargetClusterArn"] and m.get("IsWriter") for m in members):
        return False, "not the global writer yet"

    cluster = rds.describe_db_clusters(DBClusterIdentifier=events["TargetClusterId"])["DBClusters"][0]
    if cluster["Status"] != "available":
        return False, "cluster is %s" % cluster["Status"]

    writers = [m["DBInstanceIdentifier"] for m in cluster["DBClusterMembers"] if m.get("IsClusterWriter")]
    if not writers:
        return False, "no writer instance yet"
    instance = rds.describe_db_instances(DBInstanceIdentifier=writers[0])["DBInstances"][0]
    if instance["DBInstanceStatus"] != "available":
        return False, "writer instance is %s" % instance["DBInstanceStatus"]
    return True, "writer instance %s is available" % writers[0]
