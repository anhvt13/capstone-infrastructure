# Implementation plan: DR database promotion (Phase 2)

| | |
|---|---|
| Status | Approved. Steps 1 to 4 written, nothing applied |
| Date | 2026-12-24 |
| Implements | `.claude/specs/db_promotion_flow_specs.md`, v4 (approved 2026-12-25) |
| Carried out with | The `provision-infras` skill |
| Depends on | Phase 1 (`dr-detection/`), applied and tested |

## 1. Goal

When Phase 1 raises CONFIRMED, an SSM Automation runbook in Tokyo collects evidence, asks `architecting-role` to approve, promotes `capstone-dr-cluster` to writer, checks the result and reports it.

```
CONFIRMED event → EventBridge rule → runbook capstone-dr-promote-database
   assess → approve → recheck → failover → wait for writer → notify
```

**Decisions this plan follows**

| Topic | Decision |
|---|---|
| Location | New project `dr-promotion/`, state key `dr-promotion/terraform.tfstate`, everything in ap-northeast-1 |
| Scripts | Python 3.12 in `aws:executeScript`, using the runbook role. No Lambda |
| Approver | `arn:aws:iam::249899229305:role/architecting-role`, one approval, 4-hour timeout |
| Notifications | The shared Phase 1 topic, `Automation-capstone-dr-alerts` |
| Mode | `dry_run` until the tests pass, then `failover` |
| Phase 1 | Not modified. The topic rename is already in the `dr-detection/` code |

**Stop rules.** The run ends without a failover if any of these is true. They are checked before the approval (`assess`) and again after it (`recheck`), by `runbook/assess.py` (spec §5.2).

| # | Stop when | Read from (Tokyo) | Why |
|---|---|---|---|
| 1 | Tokyo is already the writer | `DescribeGlobalClusters`, `IsWriter` | Already promoted |
| 2 | A failover or switchover is in progress | `DescribeGlobalClusters`, `FailoverState` | Someone else has started one |
| 3 | An older run of the runbook is still active | `DescribeAutomationExecutions` | Duplicate event. The oldest run continues; equal start times are decided by execution ID |
| 4 | The CONFIRMED alarm is not in ALARM, or cannot be read | `DescribeAlarms` | The primary recovered, or that cannot be ruled out. Skipped with `AlarmCheck=skip` |
| 5 | The global cluster cannot be read, or Tokyo is not a member | `DescribeGlobalClusters` | There is nothing safe to promote |

Rule 5 is checked first, because rules 1 and 2 need what it reads. Then 1, 2, 3 and 4, and the first match is reported. Nothing else stops a run: Singapore status, replication lag and Tokyo instance health are evidence for the approver.

**Not included:** Tokyo application automation, automated failback, a CI workflow, and any change to the other four Terraform projects.

## 2. Who does what

| | Claude | You |
|---|---|---|
| Write code, run unit tests, `fmt`, `validate`, `plan` | ✅ | |
| Every `terraform apply` and `destroy` | Blocked by the hook | ✅ |
| Commands that change AWS: replay, start a run, failback, security group edits | Prepares them | ✅ Runs them |
| Approve or reject a run, as `architecting-role` | **Never** | ✅ |
| Read results | ✅ If the profile allows it | |

## 3. Prerequisites

None of these block steps 1 to 4. P1 to P4 are needed before step 5, and P5 and P6 before step 7.

| # | Check | Why |
|---|---|---|
| P1 | Phase 1 is applied **with the renamed topic**, its tests T0 to T6 pass, and the email subscription is confirmed | Phase 2 reads its outputs and uses its topic. **As far as we know it has not been applied yet** |
| P2 | A local AWS profile with administrator rights | `anh-lab-aws` cannot read the state, IAM roles or SNS |
| P3 | `aws sts get-caller-identity --profile architecting` works | Proves you can assume the approver role (V7) |
| P4 | The primary state has `dr_capstone_aurora_cluster_identifier` | Gives the failover target. The output already exists in the code |
| P5 | The primary `terraform plan` is clean, and the Singapore and Tokyo clusters are both `available` | Baseline for the real promotion and failback |
| P6 | A manual snapshot of `capstone-cluster` | Safety copy before the test that can lose data |

## 4. Steps

### Step 1: project skeleton

| File | Content |
|---|---|
| `version.tf`, `provider.tf`, `state.tf` | Same versions as `dr-detection/`. Tokyo provider only. New state key |
| `variables.tf` | Spec §8.4. Validation: mode is `dry_run` or `failover`, 1 to 10 approvers, approval timeout from 60 s to 30 days |
| `data.tf` | Remote states of `dr-detection` and the primary, and the account ID |
| `.gitignore` (repo root) | Add `dr-promotion/.terraform/` |

**Done when:** `init -backend=false`, `fmt -check -recursive` and `validate` pass.

### Step 2: Python scripts and unit tests (T0)

| File | Content |
|---|---|
| `runbook/assess.py` | Stop rules, drill detection, evidence, summary. Returns `Decision`, `StopReason`, `EffectiveMode`, `Summary`, `ApprovalMessage` |
| `runbook/wait_for_writer.py` | Polls every 15 s for up to 9 min. Raises an error if Tokyo is not ready, so SSM starts the next attempt |
| `runbook/tests/` | `python3.12 -m unittest`, with fake AWS clients. No boto3 install is needed, because the scripts import it only when they create a real client |

| Case | Expected |
|---|---|
| Healthy target, alarm in ALARM | Proceed |
| Each of the five stop rules | Stop, with the right reason |
| `AlarmCheck=skip` with the alarm OK | Proceed. The other four rules still apply |
| Two runs active: older, newer, and equal start times | Only one continues |
| `FORCE_FAIL=true` with mode `failover` | Effective mode is `dry_run` |
| Drill setting unreadable | Proceed, with "drill status unknown" |
| Singapore times out or returns an error | Proceed, with "no answer" |
| No lag data | Proceed, with "no data" |
| Longest possible evidence | Summary under 4,096 characters |
| Approval message | One line, also when a value holds a line break |
| Wait: ready at once, ready later, never ready, writer flag set but instance not available | Success, success, error, keeps waiting |

**Watch for:** SSM replaces anything inside double curly braces, even in a script. The Python code must not contain `{{`, and one test checks this.

**Done when:** all cases pass.

### Step 3: runbook

`runbook/promote-database.yaml.tftpl`, filled in by `templatefile` in `runbook.tf`. Steps as in spec §5.2.

| Detail | Why |
|---|---|
| Failover step: `maxAttempts: 1`, `AllowDataLoss: true`, Tokyo cluster ARN | Never requested twice, and never becomes a switchover |
| `notifyStopped` is written as two steps, one for before and one for after approval | Each can only quote the check that has run: `assess` or `recheck` |
| `notifyFailed` uses only fixed text and the execution ID | It must work whichever step failed |
| `sendEvidence` runs before `requestApproval`, which gets only the one-line `ApprovalMessage` | `aws:approve` rejects line breaks |
| Every step has an explicit next step or end | A finished branch must not run on into the next notify step |

**Done when:** a rendered copy parses as YAML, every step reference exists, no path reaches `failover` without passing `requestApproval` and `recheck`, and the document is under the 64 KB limit. A small test checks these.

### Step 4: remaining AWS resources

| File | Resources | Watch for |
|---|---|---|
| `runbook.tf` | Document, runbook role and policy | `rds:FailoverGlobalCluster` is granted only when the mode is `failover`, and only on the two clusters |
| `trigger.tf` | Rule, target, trigger role and policy, start-failed alarm | `iam:PassRole` for the runbook role only. ALARM events only |
| `audit.tf` | Log group (90 days), resource policy, rule, target | Only this runbook's events |
| `approver.tf` | Approver policy | Not attached |
| `outputs.tf` | Runbook name, rule ARN, approver policy ARN | The rule ARN is needed for replays |

**Done when:** `fmt` and `validate` pass, and a mocked `terraform test` shows 13 resources in both modes, with the failover permission present only in `failover` mode.

**Stop here: you review the code.**

### Step 5: first apply, in `dry_run`

1. Claude runs `init` and `plan`. Expected: **13 to create, 0 to change, 0 to destroy**, all in ap-northeast-1 except IAM.
2. You review and apply.
3. You attach `capstone-dr-promotion-approver` to `architecting-role`, if the role does not already have the permissions.
4. **T1:** Claude runs `terraform plan` in `dr-detection/`. It must show **no changes**.

### Step 6: safe tests, in `dry_run`

The role has no permission to fail over in this mode, so none of these can move the database.

| Order | Test | Action | Expected |
|---|---|---|---|
| 1 | **T2** replay | Replay a CONFIRMED event from the Phase 1 archive, filtered to the new rule only | The run stops under rule 4. Settles V2 and Phase 1 T8 |
| 2 | **T4** rejected | Start by hand with `AlarmCheck=skip`, then reject | `notifyNotApproved`. Settles V1 |
| 3 | **T4** timed out | Apply with `approval_timeout_seconds=60`, start by hand, wait. Then re-apply the default | `notifyNotApproved`. Also settles V3: the new document version is the one that runs |
| 4 | **T3** drill | Phase 1 `drill_level = "confirmed"`. Leave the approval waiting | The evidence report, marked as a drill, and one approval request. Settles V8 |
| 5 | **T5** duplicate | While that run waits, start a second one | The second stops under rule 3 |
| 6 | **T3** finish | Approve the first run as `architecting-role` | Dry-run message. The writer is unchanged. Settles V7 |
| 7 | **T6** recovery | Start a run while still in ALARM, end the drill, wait for OK, then approve | Stops under rule 4 after approval |
| 8 | **T7** start failure | Remove the trigger role's inline policy, replay the event, then re-apply | `capstone-dr-promotion-start-failed` notifies |

One Phase 1 drill covers tests 4 to 7. Afterwards, plans in both projects must show no changes.

**Stop here: the next step takes the application down. It needs your go-ahead.**

### Step 7: real promotion and failback (T8 to T10)

Expect a few hours. The Singapore application is down from step 2 to step 9.

| # | Action | Check |
|---|---|---|
| 1 | Freeze changes to `aws-infrastructure/`. Take the snapshot (P6). Apply with `promotion_mode = "failover"` | The plan changes only the runbook role policy and the trigger parameters |
| 2 | Remove the port 5432 rule on the Singapore DB security group that allows RDS Proxy | CONFIRMED fires in about 6 minutes |
| 3 | Read the evidence and approve as `architecting-role` | It should show Aurora available in Singapore. In a real incident you would reject; here it is the test |
| 4 | **T8:** wait for `notifyPromoted` | Tokyo is the writer. Record the time from approval to promoted. Settles V6 |
| 5 | **T9:** start by hand with `AlarmCheck=skip` | Stops under rule 1 |
| 6 | Deploy the Tokyo stack with the existing workflow, then write a test row through its bastion | The write succeeds. This also rehearses spec §9.1 step 3 |
| 7 | Claude runs a primary `terraform plan`. **Plan only, never apply while Tokyo is the writer** | Record the drift (V4) and the lag metrics (V5) |
| 8 | **T10:** wait until Singapore is back as a secondary and `available`, then run the switchover from spec §9.3 | Singapore is the writer, and the test row is there |
| 9 | Primary `terraform plan`. It should show **only** the removed security group rule. You apply it | The application recovers, the alarms return to OK, and a second plan is clean |
| 10 | Remove the Tokyo stack with the clean-up workflow, region **ap-northeast-1** | Choosing ap-southeast-1 by mistake would destroy the primary and both clusters |

**Why the security group rule is restored only in step 9:** it normally comes back by applying the primary, and that must not happen while Tokyo is the writer.

**If the plan in step 9 shows anything else**, especially a replace or destroy of a cluster, stop. Do not apply. We look at the cause first.

### Step 8: normal mode and documentation

- `variables.tf`: change the default of `promotion_mode` to `failover` (D4), so a later apply cannot silently return to `dry_run`. You apply it. The plan should show no changes.
- `CLAUDE.md`: add `dr-promotion/`, its commands, and the freeze rule after a promotion.
- `README.md`: add it to the onboarding order, after `dr-detection/`.
- Specs: record the test results and close V1 to V7. Close T8 in the Phase 1 spec.

## 5. Order and stopping points

```
Steps 1 to 4       no AWS changes
      │
[you review the code]
      │
Step 5             you apply, in dry_run
      │
Step 6             safe tests
      │
[your go-ahead]
      │
Step 7             real promotion and failback: the application is down
      │
Step 8             normal mode, documentation
```

Steps 1 to 4 can start before Phase 1 is applied. Step 5 cannot.

## 6. Risks

| Risk | Handling |
|---|---|
| The primary is applied while Tokyo is the writer | Freeze first. Plan only until failback is done |
| Terraform wants to replace a cluster after failback | Stop and investigate. The snapshot from P6 is the last resort |
| Failover does not finish | `notifyFailed`. Check `describe-global-clusters` before doing anything else, and do not request it again |
| Singapore does not rejoin | Tokyo stays the writer. Failback waits, and the freeze stays |
| `architecting-role` cannot approve | P3 finds it early, and T3 proves it before the real test |
| A Phase 1 drill during `failover` mode | The runbook forces `dry_run` for drills |
| The Tokyo stack fails to deploy in step 7 | The promotion result still stands. The test write waits, or failback goes ahead without it, and we record it as not tested |

## 7. Rollback

- **Stop automatic starts:** apply `promotion_enabled = false`.
- **Remove Phase 2:** you detach the approver policy from `architecting-role`, then run `terraform destroy` in `dr-promotion/`. Phase 1 keeps working.
- **After a real promotion:** neither of these moves the database back. Use the failback in step 7.

## 8. Finished when

- T0 to T10 pass, and V1 to V7 are closed or recorded.
- Singapore is the writer again, and plans in the primary, `dr-detection/` and `dr-promotion/` are clean.
- Phase 1 has no change other than the topic name.
- `promotion_mode` is `failover`.
- Running cost is under 1 USD a month. Step 7 costs extra for a few hours of the Tokyo stack and for rebuilding Singapore storage (not estimated).

## 9. Later, as separate work

1. CI workflows and OIDC permissions for `dr-detection/` and `dr-promotion/`.
2. Remove the Singapore dependencies of the Tokyo application deployment.
3. The other items in spec §16.
