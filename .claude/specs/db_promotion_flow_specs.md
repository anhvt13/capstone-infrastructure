# Spec: DR database promotion flow (Phase 2 of the DR database promotion)

| | |
|---|---|
| Status | **v4, approved 2026-12-25.** Plan: `.claude/plans/db_promotion_plan.md` |
| Date | 2026-12-24 |
| Scope | Phase 2, **promote**: from the CONFIRMED event to a writable Aurora cluster in Tokyo, with a human approval in between |
| Engine | One **SSM Automation runbook**, `capstone-dr-promote-database` |
| Region | **ap-northeast-1 (Tokyo) only.** Singapore is read for evidence, and the flow still works when it cannot be read |
| Delivery | A new Terraform root project, `dr-promotion/`, with its own state, downstream of `dr-detection/` |
| Effect on Phase 1 | **One agreed change:** the SNS topic is renamed so both phases share it. Nothing else is changed or removed (§3) |
| Upstream spec | `.claude/specs/db_outage_detection_flow_specs.md` (v10), hand-off contract in its §7 |

**Change log**
- **v4:** `aws:approve` rejected the multi-line evidence summary. A new `sendEvidence` step emails the full report, and the approval message is a single line (reviewer decision, 2026-12-25). V8 added.
- **v3:** D2 and D8 decided: the approver is the IAM role `architecting-role`, and the scripts are Python in `aws:executeScript`. V7 added.
- **v2:** One shared SNS topic, `Automation-capstone-dr-alerts`, for detection alerts, approval requests and outcomes (reviewer decision, 2026-12-24). The Phase 1 topic is renamed, and the separate approval topic and its email variable are removed.
- **v1:** First draft.

---

## 1. Purpose

When Phase 1 raises CONFIRMED, Phase 2 collects evidence, asks a person to decide, and, if approved, promotes `capstone-dr-cluster` (Tokyo) to be the writer of `capstone-global-cluster`. It then checks the result and reports it.

### 1.1 In scope
- Start the runbook from the CONFIRMED event, or by hand.
- Evidence for the approver: is Aurora itself down, or only the application in front of it?
- Mandatory approval by a named IAM user or role.
- The failover, the check that Tokyo is the writer, and a notification for every outcome.
- A dry-run mode that exercises everything except the failover.

### 1.2 Out of scope
- **Deploying or scaling the Tokyo application, and moving user traffic.** After promotion the database is writable, but users are not served until the Tokyo stack is deployed with GitHub Actions (§9).
- Automated failback. The manual steps are in §9.3, because the real test needs them.
- Any change to `dr-detection/` beyond the topic rename, or to `aws-infrastructure/`, `legacy-network/` or `secrets-infrastructure/`.

---

## 2. Facts that shape this design

| Fact | Source | Consequence |
|---|---|---|
| CONFIRMED means "the database **path** is down", not "Aurora is down" | Phase 1 spec §3.2 | Approval is mandatory, and the approver sees evidence that separates the two |
| Without `AllowDataLoss=true`, `FailoverGlobalCluster` performs a **switchover**, which is meant for healthy clusters | RDS API reference | The runbook always passes `AllowDataLoss=true` and the Tokyo cluster **ARN** |
| A managed failover keeps the topology. When Singapore recovers, Aurora adds it back as a secondary **on a new storage volume**, after *trying* to snapshot the old one (`rds:unplanned-global-failover-…`) | Aurora user guide | Writes that had not replicated are lost from the live database. The snapshot is the only way to recover them |
| Blocking writes in the old primary is **best effort** | Aurora user guide | Split-brain is possible, so the Singapore application must be kept from writing (§9) |
| `aws:approve` requires an SNS topic whose name **starts with `Automation`** | SSM user guide | The Phase 1 topic is renamed to `Automation-capstone-dr-alerts`, and both phases use it |
| `aws:approve` takes up to 10 approvers and a 4,096-character message. It times out after 7 days unless set | SSM user guide | The timeout is set explicitly, and the evidence summary is kept short |
| The `aws:approve` message must match `.{1,4096}`, so it cannot contain line breaks | Error from a run, 2026-12-25 | The approval message is one line, and `sendEvidence` publishes the full report first |
| `aws:executeScript` runs for at most 10 minutes | SSM quotas | The wait for the failover is split into several attempts |
| Automation history is kept for 30 days | SSM quotas | A separate audit log keeps 90 days, as in Phase 1 |
| EventBridge delivers at least once | Phase 1 spec §7 | The runbook detects duplicates itself (§5.2) |
| The shared topic accepts CloudWatch alarms named `capstone-dr-*` | `dr-detection/notifications.tf` | A new alarm with that prefix can notify through it with no policy change |
| The Tokyo RDS Proxy targets the Tokyo cluster, and the Singapore proxy targets the Singapore cluster | `aws-infrastructure/modules/db-proxy` | After promotion the Singapore application has no writable database. **Approving on a false alarm therefore causes a real outage** |
| Merging changes under `aws-infrastructure/` to `main` applies the primary stack automatically | `infrastructure-deployment.yml` | The pipeline must be frozen after a promotion (§9) |

---

## 3. Keeping Phase 1 stable

This is a hard requirement from the reviewer. The only agreed exception is the topic name, changed in `dr-detection/` itself (Phase 1 spec v10), not by this project.

| Phase 1 resource | How Phase 2 uses it | Change |
|---|---|---|
| Composite alarm `capstone-dr-primary-db-outage-confirmed` | Its event starts the runbook. The runbook also reads its current state | None |
| Default event bus | A **second**, independent rule is added beside the audit rule | None |
| SNS topic `Automation-capstone-dr-alerts` | The runbook publishes approval requests and outcomes to it, using its own role. In the same account that needs no topic policy change | **Renamed** from `capstone-dr-alerts`. Its policy and subscriptions are otherwise the same |
| Archive `capstone-dr-detection-archive` | Used for replay in tests | None |
| Lambda `capstone-dr-primary-health-check` | The runbook reads its `FORCE_FAIL` setting, to recognise a drill | None |
| Outputs of `dr-detection/` | Read through remote state | None. The existing outputs are enough |

**Proof:** after Phase 2 is applied, `terraform plan` in `dr-detection/` must show no changes. This is an acceptance criterion.

Removing Phase 2 leaves Phase 1 working exactly as it does without it.

---

## 4. Design principles

1. **A person decides, always.** There is no auto-approve setting.
2. **Evidence informs; it does not block.** During an outage some reads will fail. A failed read is shown as "unknown" and never stops the flow. Only the five stop rules in §5.2 do.
3. **Check again after approval.** The approver may answer hours later, so the runbook re-reads the state just before the failover.
4. **Safe by default.** The default mode is `dry_run`, and in that mode the role has **no permission** to fail over.
5. **Nothing essential in Singapore.** Every required call goes to a Tokyo endpoint.
6. **Every ending is reported**: promoted, dry run, stopped, not approved or failed.
7. **The failover is requested once.** It is never retried automatically, because a timed-out call may already have been accepted.

---

## 5. Architecture and workflow

### 5.1 Diagram

```
┌─ ap-northeast-1 (Tokyo) ───────────────────────────────────────────────────────────────────┐
│ PHASE 1 (existing, unchanged)                                                              │
│ ┌──────────────────────────┐        ┌───────────────────────┐                              │
│ │ Composite alarm          │ event  │ EventBridge           │                              │
│ │ ...-outage-confirmed     ├───────►│ default bus           │                              │
│ └──────────────────────────┘        └───────────┬───────────┘                              │
│ ════════════════════════════════════════════════│═════════════════════════════════════════ │
│ PHASE 2 (new)                                   │ (1) state = ALARM only                   │
│                                                 ▼                                          │
│                                     ┌───────────────────────┐   ┌───────────────────────┐  │
│                                     │ Rule capstone-dr-     │   │ Operator              │  │
│                                     │ start-promotion       │   │ manual start          │  │
│                                     └───────────┬───────────┘   └───────────┬───────────┘  │
│                                                 │ (2) StartAutomationExecution             │
│                                                 ▼                           ▼              │
│ ┌─ SSM Automation runbook: capstone-dr-promote-database ─────────────────────────────────┐ │
│ │                                                                                        │ │
│ │  (3) assess ──► (4) decide ──── stop rule matched ─────────► notifyStopped             │ │
│ │                    │ proceed                                                           │ │
│ │                    ▼                                                                   │ │
│ │  (5) sendEvidence ─────────── full report by email                                     │ │
│ │                    ▼                                                                   │ │
│ │  (6) requestApproval ───────── rejected or timed out ──────► notifyNotApproved         │ │
│ │                    │ approved                                                          │ │
│ │                    ▼                                                                   │ │
│ │  (7) recheck ─► (8) decide ─── stop rule matched ──────────► notifyStopped             │ │
│ │                    │      └─── dry run ────────────────────► notifyDryRun              │ │
│ │                    │ failover                                                          │ │
│ │                    ▼                                                                   │ │
│ │  (9) failover ─► (10) waitForWriter ─► (11) notifyPromoted                             │ │
│ │        └──────────────────┴── error or timeout ────────────► notifyFailed              │ │
│ └──────┬──────────────────────────────────────────────────────────────┬──────────────────┘ │
│        │ approval request and outcome                                 │ status events      │
│        ▼                                                              ▼                    │
│ ┌──────────────────────────────────────────────────┐  ┌────────────────────────────────┐   │
│ │ SNS (Phase 1, shared)                            │  │ Audit log (new), 90 days       │   │
│ │ Automation-capstone-dr-alerts                    │  │ /aws/events/capstone-dr-       │   │
│ │ email to the operator and approvers              │  │ promotion                      │   │
│ └──────────────────────────────────────────────────┘  └────────────────────────────────┘   │
│                                                                                            │
│ (9) FailoverGlobalCluster ──► capstone-dr-cluster becomes the writer                       │
└───────────────┬────────────────────────────────────────────────────────────────────────────┘
                │ (3) and (7): evidence only, 5 s limit, may fail
                ▼
┌─ ap-southeast-1 (Singapore) ───────────────────────────────────────────────────────────────┐
│ Aurora capstone-cluster status, and running tasks of driver-service and bff-client         │
└────────────────────────────────────────────────────────────────────────────────────────────┘
```

### 5.2 Runbook steps

| Step | Action type | What it does | On failure |
|---|---|---|---|
| **assess** | `aws:executeScript` (Python 3.12) | Applies the stop rules, works out the effective mode, and builds the evidence summary | `notifyFailed` |
| **decide** | `aws:branch` | Proceed, or go to `notifyStopped` | |
| **sendEvidence** | `aws:executeAwsApi`, `sns:Publish` | Emails the full evidence report with the run ID. If it fails, nobody is asked to approve | `notifyFailed` |
| **requestApproval** | `aws:approve`, 1 approval, timeout 4 h (D3) | Sends a one-line request and waits | `notifyNotApproved` |
| **recheck** | same script as assess | Reads everything again and applies the same rules | `notifyFailed` |
| **decideAgain** | `aws:branch` | `notifyStopped`, `notifyDryRun`, or continue to failover | |
| **failover** | `aws:executeAwsApi`, `maxAttempts: 1` | `rds:FailoverGlobalCluster` with the Tokyo cluster ARN and `AllowDataLoss: true` | `notifyFailed` |
| **waitForWriter** | `aws:executeScript`, up to 9 min × 3 attempts | Polls until Tokyo is the writer (below) | `notifyFailed` |
| **notify…** | `aws:executeAwsApi`, `sns:Publish` | One message per outcome, then ends the run | |

**Stop rules.** The run ends without a failover if any of these is true:

| # | Condition | Why |
|---|---|---|
| 1 | Tokyo is already the writer | Already promoted. A second failover has no purpose |
| 2 | `FailoverState` shows a failover or switchover in progress | Someone else has started one |
| 3 | An older run of this runbook is still active | Duplicate event. The oldest run continues; equal start times are decided by execution ID |
| 4 | The CONFIRMED alarm is no longer in ALARM | The primary recovered. Skipped when a manual start sets `AlarmCheck=skip` |
| 5 | The global cluster cannot be read from Tokyo, or Tokyo is not one of its members | There is nothing safe to promote |

**Success** means all of the following, read in Tokyo:
- `IsWriter` is true for the Tokyo cluster in `DescribeGlobalClusters`
- `capstone-dr-cluster` is `available`
- one of its instances is the cluster writer and is `available`

The runbook does **not** wait for the global cluster to finish the whole operation. That includes rebuilding Singapore, which may not be possible until the region is back. `aws:waitForAwsResourceProperty` checks a single property, so a short script is used instead.

### 5.3 Start contract

The rule matches exactly the pattern promised in the Phase 1 spec §7: source `aws.cloudwatch`, alarm name `capstone-dr-primary-db-outage-confirmed`, state `ALARM`. Recovery (`OK`) events do not start anything. Stop rule 4 handles recovery.

| Runbook parameter | From the event | Manual start |
|---|---|---|
| `Mode`: `dry_run` or `failover` | Terraform variable `promotion_mode` | Chosen by the operator. Default `dry_run` |
| `AlarmCheck`: `required` or `skip` | `required` | `skip` allows a promotion when detection itself is broken |
| `IncidentTime` | Alarm state timestamp | Optional |

Cluster names, topic ARNs and approvers are fixed in the runbook by Terraform. They are not parameters, so the person starting a run cannot choose the approver or the target.

---

## 6. Evidence and approval

### 6.1 What the approver sees

| Evidence | Read from | Required |
|---|---|---|
| CONFIRMED and system-health-check alarm states, and since when | CloudWatch, Tokyo | Yes (rule 4) |
| Global cluster status, current writer, `FailoverState` | RDS, Tokyo | Yes (rules 1, 2, 5) |
| Tokyo cluster and instance status | RDS, Tokyo | Shown as a warning if not `available` |
| `AuroraGlobalDBRPOLag` and `AuroraGlobalDBReplicationLag`: last value **and its time**, over 30 minutes | CloudWatch, Tokyo | No |
| Singapore Aurora cluster status | RDS, Singapore, 5 s limit | No |
| Running and desired tasks of `driver-service` and `bff-client` | ECS, Singapore, 5 s limit | No |

The time of the last lag value matters. We do not know whether the metric climbs, freezes or stops when the primary is lost (Phase 1 spec §16.1). An old value is a hint about data loss, not a measurement of it.

The approver gets two emails: the report below from `sendEvidence`, then the approval request. The request is one line with the mode, writer, Singapore Aurora status, RPO lag, the run ID and the data loss warning. The order of arrival is not guaranteed, so both carry the run ID.

Example report:

```
[FAILOVER] Capstone DR: approve promotion of the Tokyo database?

Health check: failing since 10:01 UTC (CONFIRMED at 10:06)
Writer now:   capstone-cluster (Singapore). No failover in progress
Tokyo:        cluster available, 2 of 2 instances available
RPO lag:      850 ms, last reported 10:00 UTC
Singapore:    Aurora: no answer in 5 s | driver-service: no answer | bff-client: no answer

If you approve: Tokyo becomes the writer. Writes not yet replicated are lost.
Singapore loses its writable database, even if its application is healthy.
Reject if Aurora is available in Singapore and only the application is failing.
```

### 6.2 How to read it

| Singapore Aurora | Singapore tasks | Likely cause | Suggested decision |
|---|---|---|---|
| available | fewer than desired | Application failure | **Reject.** Fix the application |
| available | as desired | Valkey, Cognito, RDS Proxy, a bad deployment, or a Tokyo–Singapore network problem | **Reject**, then check these |
| not available | any | Database outage | Check the RDS events and AWS Health Dashboard, then approve if it will not recover soon |
| no answer | no answer | Region outage or network partition | Confirm from outside Tokyo (your own browser, AWS Health Dashboard), then approve |

The message gives facts and this guidance. The runbook does not recommend a decision itself.

### 6.3 Who approves, and how

- The approver is the IAM role `arn:aws:iam::249899229305:role/architecting-role` (D2), set in the variable `approver_arns`. One approval is enough.
- Approvers must **assume that role first**, in the console or the CLI. A person signed in as their own IAM user is not an approver. **Anyone who can assume the role can approve**, so its trust policy decides who that is.
- The role is not managed by this repository. This project only refers to its ARN.
- The approver opens the run in the Systems Manager console and signs in, or uses the CLI:
  ```sh
  aws ssm send-automation-signal --region ap-northeast-1 \
    --automation-execution-id <id> --signal-type Approve   # or Reject
  ```
- The link in the email opens the console and does not approve by itself, so an email scanner that follows links cannot approve.
- The role needs `ssm:SendAutomationSignal`. Phase 2 creates a managed policy, `capstone-dr-promotion-approver`, for this. The user attaches it to the role, unless the role already has the permission.
- No Cognito and no Singapore service is involved.

---

## 7. Dry run and drills

| `promotion_mode` | Behaviour | Can the role fail over? |
|---|---|---|
| `dry_run` (default) | Everything runs, including the approval. Then `notifyDryRun` reports what would have been done | **No.** The permission is not granted |
| `failover` | The full flow | Yes, for these clusters only |

**Drill protection.** Phase 1's `drill_level = "confirmed"` raises a real CONFIRMED event, so it also starts this runbook. If the health-check function has `FORCE_FAIL=true`, the runbook forces `dry_run` whatever its mode, and says so in the message. If that setting cannot be read, the message says "drill status unknown".

**The mode must be set before an outage.** Changing it needs `terraform apply`, which needs the state bucket in Singapore. So `dry_run` is for the build and test period, and `failover` is the normal setting once the tests pass (D4).

---

## 8. Terraform resources

### 8.1 Layout

```
dr-promotion/
├── version.tf        # same versions as dr-detection
├── provider.tf       # default aws = ap-northeast-1
├── state.tf          # existing bucket, key "dr-promotion/terraform.tfstate", use_lockfile
├── data.tf           # remote states: dr-detection and primary infrastructure
├── variables.tf
├── runbook.tf        # the SSM document and its role
├── trigger.tf        # EventBridge rule, target, role, start-failed alarm
├── approver.tf       # approver policy
├── audit.tf          # audit log group, resource policy, rule, target
├── outputs.tf
└── runbook/
    ├── promote-database.yaml.tftpl
    ├── assess.py             # used by assess and recheck
    ├── wait_for_writer.py
    └── tests/
```

Apply order: `legacy-network` → `secrets-infrastructure` → `aws-infrastructure` (primary) → `dr-detection` → **`dr-promotion`**.

Why a separate project: a mistake here cannot plan a change to detection, and either one can be removed alone. The alternative is to add files to `dr-detection/` (D1).

### 8.2 Inventory (all new, all in ap-northeast-1; IAM is global)

| # | Resource | Name | Notes |
|---|---|---|---|
| 1 | `aws_ssm_document` | `capstone-dr-promote-database` | Type `Automation`, YAML, schema 0.3 |
| 2 | `aws_iam_role` + policy | `capstone-dr-promotion-runbook` | §8.3 |
| 3 | `aws_cloudwatch_event_rule` + target | `capstone-dr-start-promotion` | Target is the runbook. An input transformer sets the parameters. Maximum event age 5 min |
| 4 | `aws_iam_role` + policy | `capstone-dr-promotion-trigger` | Lets EventBridge start this runbook only |
| 5 | `aws_cloudwatch_metric_alarm` | `capstone-dr-promotion-start-failed` | `AWS/Events` `FailedInvocations` for rule 3, above 0. Notifies `Automation-capstone-dr-alerts` |
| 6 | `aws_cloudwatch_log_group` + resource policy | `/aws/events/capstone-dr-promotion` | 90 days |
| 7 | `aws_cloudwatch_event_rule` + target | `capstone-dr-promotion-audit` | Records run and step status changes of this runbook |
| 8 | `aws_iam_policy` | `capstone-dr-promotion-approver` | View, approve and reject runs. Not attached by Terraform |

That is 13 Terraform resources. There is no new topic or subscription: approvers receive the request through the Phase 1 subscriptions (`alert_email_endpoints`), so everyone who may approve must have their address there.

Alarm 5 starts with `capstone-dr-`, so Phase 1's archive and audit log also record it. Phase 1 CONFIRMED does not depend on it.

### 8.3 Permissions of the runbook role

Trusts `ssm.amazonaws.com`, limited by `aws:SourceAccount` and `aws:SourceArn`.

| Permission | Resource |
|---|---|
| `rds:FailoverGlobalCluster`, **only when `promotion_mode = "failover"`** | `capstone-global-cluster` and `capstone-dr-cluster` |
| `rds:DescribeGlobalClusters`, `rds:DescribeDBClusters`, `rds:DescribeDBInstances` | Capstone clusters and instances where the action allows it |
| `cloudwatch:DescribeAlarms`, `cloudwatch:GetMetricData`, `ssm:DescribeAutomationExecutions` | `*` where the action has no narrower resource |
| `lambda:GetFunctionConfiguration` | The health-check function |
| `ecs:DescribeServices` | The two services in Singapore |
| `sns:Publish` | `Automation-capstone-dr-alerts` |

The trigger role has `ssm:StartAutomationExecution` on this runbook, and `iam:PassRole` on the runbook role with `iam:PassedToService = ssm.amazonaws.com`.

Anyone with `ssm:StartAutomationExecution` on this runbook and `iam:PassRole` on its role can start a run, but not skip the approval. Anyone who can edit the document or call the RDS API directly can bypass it. That is limited to administrators.

### 8.4 Variables

| Variable | Default | Purpose |
|---|---|---|
| `promotion_mode` | `"dry_run"` | `dry_run` or `failover` (§7) |
| `promotion_enabled` | `true` | Enables or disables the start rule. Manual starts still work |
| `approver_arns` | `["arn:aws:iam::249899229305:role/architecting-role"]` | 1 to 10 IAM user or role ARNs |
| `approval_timeout_seconds` | `14400` | 4 hours |
| `global_cluster_identifier` | `"capstone-global-cluster"` | A variable, because the primary state has no output for it |
| `dr_region` / `primary_region` | `ap-northeast-1` / `ap-southeast-1` | |
| `tags` | `Project = capstone`, `Component = dr-promotion` | |

The Tokyo cluster identifier comes from the existing primary output `dr_capstone_aurora_cluster_identifier`. No new output is needed in any other project.

---

## 9. Operations

### 9.1 After a promotion (manual checklist, included in the `notifyPromoted` message)

1. **Freeze the primary pipeline.** Do not merge changes under `aws-infrastructure/`, and do not run the primary deployment or clean-up workflow. Terraform still describes Singapore as the writer, and the clean-up would destroy **both** clusters.
2. **Keep the Singapore application from writing.** When the region answers again, scale `driver-service` there to 0.
3. Deploy the Tokyo application stack with GitHub Actions (`aws_region = ap-northeast-1`). This still depends on Singapore for the state bucket, ECR images, secrets and Cognito. In a full region outage it may not work, although the database is promoted. **This is the largest remaining gap in the DR design.**
4. Watch capacity: the Tokyo cluster has a maximum of 1 ACU.
5. When Singapore is back, look for the snapshot `rds:unplanned-global-failover-…` and decide whether lost writes must be recovered.

### 9.2 When something goes wrong

| Situation | Action |
|---|---|
| CONFIRMED email, but no approval request within 5 minutes | Start the runbook by hand. The Phase 1 email does not depend on Phase 2, so it is the safety net |
| Approval timed out while the outage continues | Start by hand. The alarm does not send a second event while it stays in ALARM |
| `notifyFailed` from the failover or wait step | Check `describe-global-clusters` in Tokyo **before** anything else. The failover may still be running |
| The runbook cannot be used at all | Break-glass, run by an administrator: |

```sh
aws rds failover-global-cluster --region ap-northeast-1 \
  --global-cluster-identifier capstone-global-cluster \
  --target-db-cluster-identifier arn:aws:rds:ap-northeast-1:<account-id>:cluster:capstone-dr-cluster \
  --allow-data-loss
```

Before planned maintenance or a primary destroy, the Phase 1 switch `detection_enabled = false` is enough: with no event, the runbook does not start.

### 9.3 Failback (manual)

When Singapore is healthy and has caught up, switch back without data loss:

```sh
aws rds switchover-global-cluster --region ap-northeast-1 \
  --global-cluster-identifier capstone-global-cluster \
  --target-db-cluster-identifier arn:aws:rds:ap-southeast-1:<account-id>:cluster:capstone-cluster
```

Then run a plan in `aws-infrastructure/` for the primary. It must be clean before the pipeline is unfrozen.

---

## 10. Timing

| Step | Time |
|---|---|
| Outage to CONFIRMED (Phase 1) | about 5–6 min |
| Event to approval email | under 2 min |
| **Human decision** | not bounded by the design, up to the 4 h timeout |
| Recheck | under 1 min |
| Failover | "within a few minutes" according to AWS. Measured in T8 |

RPO is the replication lag at the moment of failure: typically seconds, according to AWS.

---

## 11. Tests and acceptance

Prerequisite: Phase 1 is applied and its tests T0 to T6 pass.

| # | Test | How | Expected |
|---|---|---|---|
| T0 | Unit tests of both scripts | Stubbed AWS clients | Every stop rule, drill detection, unreachable Singapore, a summary under 4,096 characters, and an approval message with no line breaks |
| T1 | Phase 1 is untouched | `terraform plan` in `dr-detection/` after the apply | **No changes** |
| T2 | Event replay (Phase 1 T8) | Replay a CONFIRMED event from the archive while the primary is healthy | The runbook starts, then stops under rule 4 |
| T3 | Drill, approved | `drill_level = "confirmed"`, then approve | One approval email. Dry-run result. The writer does not change |
| T4 | Not approved | One run rejected. One with a short timeout | `notifyNotApproved` both times |
| T5 | Duplicate | Start a second run while one waits | The second stops under rule 3. The first is unaffected |
| T6 | Recovery before approval | End the drill, wait for OK, then approve | `recheck` stops under rule 4 |
| T7 | Start failure | Point the rule at an unusable role, then restore it | `capstone-dr-promotion-start-failed` notifies |
| **T8** | **Real promotion** | `promotion_mode = "failover"`, with a real path failure as in Phase 1 T5 run 2. The user approves | Tokyo is the writer and accepts a test write. Record the duration |
| T9 | Already promoted | Start by hand after T8, with `AlarmCheck=skip` | Stops under rule 1 |
| T10 | Failback | §9.3 | Singapore is the writer. The primary plan is clean |

**T8 is disruptive.** The application is down from T8 until T10 finishes, Singapore storage is rebuilt, and recent writes may be lost. It needs its own go-ahead, and the user runs it. T3 cannot be used for it, because a drill always forces a dry run.

Accepted when:
- T0 to T10 pass
- resources exist only in ap-northeast-1 (IAM is global)
- no Phase 1 resource has changed, apart from the topic name
- `fmt` and `validate` pass

---

## 12. Risks

| Risk | Handling |
|---|---|
| Approval on a false alarm causes an outage and possible data loss | Evidence, reading guide, recheck, and the consequences written in the message |
| Split-brain after a failover | Best-effort write blocking by Aurora, plus §9.1 step 2 |
| The approver is asleep or away | Manual start after a timeout. More approvers or another channel: D2, D5 |
| The runbook role is broken, so failure notices cannot be sent either | The Phase 1 email still arrives, and §9.2 applies |
| Terraform drift after a promotion leads to a destructive plan | Pipeline freeze, and V4 |
| Dry run left on by mistake, so the real event does not promote | The mode is the first word of every message. The §9.2 break-glass still works |

---

## 13. Cost

| Item | Cost |
|---|---|
| Automation: 0.002 USD per step, about 10 steps | about 0.02 USD per run |
| One metric alarm | about 0.10 USD a month |
| Logs, SNS, EventBridge | close to 0 |
| **Total** | **well under 1 USD a month** |

T8 and T10 add the cost of rebuilding Singapore storage and extra cross-region replication. For a small database that should be small, but it has not been estimated.

---

## 14. Decisions for the reviewer

| ID | Decision | Default in this draft |
|---|---|---|
| **D1** | Where the code lives | A new project, `dr-promotion/`. The alternative is new files in `dr-detection/` |
| **D2** | Who approves, and how many | **Decided 2026-12-24:** the role `arn:aws:iam::249899229305:role/architecting-role`, one approval |
| D3 | Approval timeout | 4 hours |
| D4 | Mode once the tests pass | `failover`, because it cannot be changed reliably during an outage |
| D5 | Approval channel | Email |
| D6 | Run T8, a real promotion, in this phase | Yes. Without it the failover, the wait and Terraform's behaviour afterwards are unproven |
| D7 | Scope after promotion | Database only |
| D8 | How the assess and wait scripts run | **Decided 2026-12-24:** Python in `aws:executeScript`, using the runbook role. No Lambda function and no extra IAM role |

---

## 15. To verify during implementation

| ID | Item | How |
|---|---|---|
| V1 | Rejecting or timing out `aws:approve` follows `onFailure: step:…` | T4. The documentation shows this for timeouts in general, but not for a rejection |
| V2 | The EventBridge target accepts the runbook ARN with `$DEFAULT`, and the input transformer format | T2 |
| V3 | A new document version becomes the default when Terraform updates the runbook | Check after the first update |
| V4 | What a primary `terraform plan` shows after a failover and after failback, especially `global_cluster_identifier` and `replication_source_identifier` | T8 and T10, **plan only**. Do not apply while Tokyo is the writer |
| V5 | What the lag metrics do when the primary is lost | Observe in T8. This only simulates a path failure, so it does not fully answer the question |
| V6 | Failover works with engine version 18.6 and Serverless v2 instances | T8 |
| V7 | `architecting-role` exists, the right people can assume it, and an assumed session of it is accepted as the approver | Check the trust policy before the first apply, then T3 |
| V8 | The multi-line report is accepted by the `sns:Publish` step | T3 |

---

## 16. Future improvements

- Deploy the Tokyo application automatically after promotion.
- Remove the Singapore dependencies of that deployment: state bucket, ECR, secrets and Cognito.
- Automated failback.
- Approval through chat, and escalation to a second approver.
- CI workflow for this project. As with Phase 1, the GitHub OIDC role lacks the permissions, so the first apply is local.

---

## References

- [FailoverGlobalCluster API](https://docs.aws.amazon.com/AmazonRDS/latest/APIReference/API_FailoverGlobalCluster.html)
- [Aurora Global Database switchover and failover](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-disaster-recovery.html)
- [aws:approve](https://docs.aws.amazon.com/systems-manager/latest/userguide/automation-action-approve.html)
- [aws:executeScript](https://docs.aws.amazon.com/systems-manager/latest/userguide/automation-action-executeScript.html)
- [Run automations from EventBridge events](https://docs.aws.amazon.com/systems-manager/latest/userguide/running-automations-event-bridge.html)
- [Systems Manager quotas](https://docs.aws.amazon.com/general/latest/gr/ssm.html)
- [Systems Manager pricing](https://aws.amazon.com/systems-manager/pricing/)
