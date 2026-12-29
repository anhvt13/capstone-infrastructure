# Test plan: DR database promotion

**Goal:** prove that the runbook stops when it should, and only then that it can move the database to Tokyo and back.

**How to use it:** start at Stage 1 and go down, one step at a time. Do not skip ahead. "You" is the user. Claude never changes AWS and never approves a run.

| Stage | What we do | Tests | Is the app affected? |
|---|---|---|---|
| **1. Local** | Test the code on the laptop | T0 | No |
| **2. Set up** | Deploy in safe mode (`dry_run`) | T1 | No |
| **3. Safe stops** | Check that the runbook stops when it should | T2 to T7 | No |
| **4. Real failover** | Move to Tokyo, then back to Singapore | T8 to T10 | **Yes, it is down for a few hours** |

**For every test,** say "start T2" (or the test you are on) **before** you run its first command. Claude then watches AWS and checks the result. See "How Claude watches and records" below.

**Stop everything if:**
- the writer changes during Stage 3
- a Terraform plan wants to **replace or destroy** a database cluster

---

## How Claude watches and records

Claude cannot see your terminal. It watches AWS for the effect of what you did.

| Step | Who | Do |
|---|---|---|
| 1 | You | Say "start T2" |
| 2 | Claude | Records the **before** state: writer, alarms, active runs, and whether the role has the failover permission |
| 3 | Claude | Starts a background watcher and says "ready" |
| 4 | You | Run the command |
| 5 | Claude | Is woken by the change, compares it with "Expect", and says pass or fail |
| 6 | Claude | Writes the result in the test log, and tells you the next step |

**What the watcher looks for**

| You do | Claude waits for | Read with |
|---|---|---|
| Deploy the primary | Both clusters and their instances are `available` | `rds describe-db-clusters`, `describe-db-instances` |
| Apply `dr-promotion/` | The failover permission appears or disappears, or the runbook has a new version | `iam get-role-policy`, `ssm describe-document` |
| Apply `dr-detection/` | The schedule or the drill setting changes | `scheduler get-schedule`, `lambda get-function-configuration` |
| Start or replay a run | A new run appears, then waits or ends | `ssm describe-automation-executions` |
| Approve or reject | The run leaves the approval step | `ssm get-automation-execution` |
| Turn the drill on or off, or cut the connection | CONFIRMED changes | `cloudwatch describe-alarms` |
| Remove the start permission, then replay | The start-failed alarm goes to ALARM | `cloudwatch describe-alarms` |
| Fail over or switch back | The writer changes | `rds describe-global-clusters` |

**Watcher rules**
- It uses the `readonly` profile, so it cannot change anything.
- It checks about every 20 seconds and reports only changes. A failed read is reported too, never treated as "no change".
- It has a time limit: 15 minutes for most steps, 60 minutes for deployments and failback. If nothing happens, Claude says so.
- During Stage 3, it also reports at once if the writer changes.
- It works only while the Claude session is open and the Mac is awake. If it stops, say "T2 done", and Claude checks the AWS history instead.

**What you must tell Claude,** because AWS does not show it: whether an email arrived, the result of a primary plan, and whether the test row is there.

**The test log:** `.claude/reports/db_promotion_test_log.md`. Claude creates it at the first test and adds one row after each test, without changing earlier rows. A repeated test gets a new row.

| Time (UTC) | Test | Before | What changed | Run ID | Result | Notes |
|---|---|---|---|---|---|---|
| *example* | T2 | Writer Singapore, CONFIRMED OK | New run, stopped with "Rule 4" | `abc123…` | Pass | No approval request |

At the end of a test round, Claude summarises the log in a report in the same folder.

---

## Stage 1: Local

### T0. The code is correct

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | Claude | Runs the unit tests | All pass |

✅ **Go to Stage 2 when** all tests pass.

---

## Stage 2: Set up in safe mode

Open a terminal in the repo root and keep it open for all stages:

```sh
export AWS_PROFILE=<the profile you deploy with>
export AWS_REGION=ap-northeast-1
```

**Keep this order.** The health check stays off until the runbook is in safe mode.

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Deploy the primary infrastructure in Singapore | Both database clusters are `available` |
| 2 | Claude | Plans `dr-promotion/` | The failover permission is **removed** |
| 3 | You | `terraform -chdir=dr-promotion apply` | The runbook is in `dry_run` |
| 4 | Claude | Checks the runbook role in AWS | It has **no** failover permission |
| 5 | You | `terraform -chdir=dr-detection apply` | The health check is on |
| 6 | Claude | Watches the health check | It succeeds, and the CONFIRMED alarm is OK |
| 7 | You | Check that `architecting-role` has the policy `capstone-dr-promotion-approver` | You are able to approve |

### T1. Phase 1 did not change

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | Claude | Plans `dr-detection/` | No changes |

✅ **Go to Stage 3 when** the runbook role has no failover permission, the health check succeeds and T1 passes.

---

## Stage 3: Safe stops

The runbook cannot move the database in this stage, because its role has no permission to do so.

### T2. An old event does not cause a promotion

**Why:** if there is no outage now, the runbook must stop by itself.

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Replay an old outage event (command below) | A run starts |
| 2 | Claude | Checks the run | It stopped with **"Rule 4"**, and nobody was asked to approve |

```sh
aws events start-replay --replay-name dr-test-t2 \
  --event-source-arn arn:aws:events:ap-northeast-1:249899229305:archive/capstone-dr-detection-archive \
  --event-start-time 2026-12-25T06:44:00Z --event-end-time 2026-12-25T06:45:00Z \
  --destination '{"Arn":"arn:aws:events:ap-northeast-1:249899229305:event-bus/default","FilterArns":["arn:aws:events:ap-northeast-1:249899229305:rule/capstone-dr-start-promotion"]}'
```

### T4a. You reject

**Why:** "no" must mean no.

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Start a run (first command) | It prints a run ID, and the approval email arrives |
| 2 | You | Reject it (second command) | You get a "not approved" email |
| 3 | Claude | Checks the run | The failover step never ran |

```sh
aws ssm start-automation-execution --document-name capstone-dr-promote-database \
  --parameters "Mode=dry_run,AlarmCheck=skip"

aws ssm send-automation-signal --profile architecting \
  --automation-execution-id <run-id> --signal-type Reject
```

### T4b. Nobody answers

**Why:** no answer must never count as "yes".

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Shorten the waiting time to 60 seconds (first command) | Applied |
| 2 | You | Start a run (second command) and **do not answer** | After about a minute, you get a "not approved" email |
| 3 | Claude | Checks the run | The failover step never ran |
| 4 | You | **Restore the normal waiting time** (third command) | Applied |

```sh
terraform -chdir=dr-promotion apply -var="approval_timeout_seconds=60"

aws ssm start-automation-execution --document-name capstone-dr-promote-database \
  --parameters "Mode=dry_run,AlarmCheck=skip"

terraform -chdir=dr-promotion apply
```

### T3, T5 and T6. The drill

**Why:** these three tests need a fake outage, so we do them together. Do all the steps in one session.

**Part 1: start the fake outage (T3)**

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Turn the drill on (command A) | After 5 to 6 minutes, CONFIRMED goes to ALARM |
| 2 | You | Read the emails. **Do not answer yet** | The evidence email says **DRILL** |
| 3 | Claude | Gives you the ID of this run: **run 1** | Run 1 is waiting for approval |

**Part 2: start a second run (T5)**

| Step | Who | Do | Expect |
|---|---|---|---|
| 4 | You | Start another run (command B) | It stops by itself |
| 5 | Claude | Checks both runs | The new run stopped with **"Rule 3"**. Run 1 is still waiting |

**Part 3: approve the drill (T3)**

| Step | Who | Do | Expect |
|---|---|---|---|
| 6 | You | Approve run 1 (command C) | You get a "dry run finished" email |
| 7 | Claude | Checks the database | Singapore is still the writer |

**Part 4: the outage ends before you approve (T6)**

| Step | Who | Do | Expect |
|---|---|---|---|
| 8 | You | Start another run (command B): **run 2**. **Do not answer yet** | Run 2 is waiting for approval |
| 9 | You | Turn the drill off (command D) | |
| 10 | Claude | Watches the health check and the alarm | A check **succeeds**, then CONFIRMED goes to OK |
| 11 | You | Approve run 2 (command C) | You get a "stopped after approval" email |
| 12 | Claude | Checks the run | It stopped with **"Rule 4"** |

```sh
# A: drill on
terraform -chdir=dr-detection apply -var="drill_level=confirmed"

# B: start a run
aws ssm start-automation-execution --document-name capstone-dr-promote-database \
  --parameters "Mode=dry_run,AlarmCheck=required"

# C: approve a run
aws ssm send-automation-signal --profile architecting \
  --automation-execution-id <run-id> --signal-type Approve

# D: drill off
terraform -chdir=dr-detection apply
```

### T7. The runbook cannot start

**Why:** if the runbook cannot start, it cannot email you. A separate alarm must tell you.

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Remove the start permission (command A), then wait a minute | The runbook can no longer be started by an event |
| 2 | You | Replay the T2 event with the new name `dr-test-t7` | No run starts |
| 3 | You | Check your email | An email about `capstone-dr-promotion-start-failed` arrives |
| 4 | You | **Restore the permission** (command B) | Applied |
| 5 | You | Replay the T2 event again, named `dr-test-t7-check` | A run starts and stops with "Rule 4" |
| 6 | Claude | Checks the alarm and the runs | All as expected |

```sh
# A: remove the permission
aws iam delete-role-policy --role-name capstone-dr-promotion-trigger \
  --policy-name capstone-dr-promotion-trigger

# B: restore it
terraform -chdir=dr-promotion apply
```

✅ **Go to Stage 4 when** T2 to T7 pass, Claude's plans of `dr-promotion/` and `dr-detection/` show no changes, **and you decide to go ahead**.

---

## Stage 4: Real failover

> **The app is down from T8 until T10 ends. Recent writes may be lost.** Allow a few hours, and only start if you can finish.

### Before you start

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Plan the primary (`aws-infrastructure/`) and share the result | No changes |
| 2 | You | Take a snapshot (command below) | It is `available` |
| 3 | You | **Freeze:** no merges to `main` and no primary deployment until T10 ends | |

```sh
aws rds create-db-cluster-snapshot --region ap-southeast-1 \
  --db-cluster-identifier capstone-cluster --db-cluster-snapshot-identifier before-dr-test
```

### T8. Move to Tokyo

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Allow the failover (command A) | The plan changes only the role permission and the start settings |
| 2 | Claude | Finds the security group ID and rule ID for command B | |
| 3 | You | Cut the app off from the database (command B) | After about 6 minutes, CONFIRMED goes to ALARM |
| 4 | You | Read the evidence, then approve (command C) | See the note below |
| 5 | You | Wait for the email | "Tokyo database PROMOTED" |
| 6 | Claude | Checks the database and records the times | Tokyo is the writer |
| 7 | You | Deploy the Tokyo app: GitHub Actions, `infrastructure-deployment.yml`, region **ap-northeast-1** | Deployed |
| 8 | You | Through the Tokyo bastion, create the table `dr_test_t8` and add one row | The write works |

**Note on step 4:** the evidence will say that Aurora in Singapore is available. In a real incident that means **reject**. Here you approve, because we caused the problem ourselves.

```sh
# A: allow the failover
terraform -chdir=dr-promotion apply -var="promotion_mode=failover"

# B: cut the connection
aws ec2 revoke-security-group-ingress --region ap-southeast-1 \
  --group-id <sg-id> --security-group-rule-ids <rule-id>

# C: approve
aws ssm send-automation-signal --profile architecting \
  --automation-execution-id <run-id> --signal-type Approve
```

### T9. A second promotion is refused

**Why:** once Tokyo is the writer, another run must do nothing.

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Start a run (command below) | It stops by itself |
| 2 | Claude | Checks the run | It stopped with **"Rule 1"** |

```sh
aws ssm start-automation-execution --document-name capstone-dr-promote-database \
  --parameters "Mode=dry_run,AlarmCheck=skip"
```

### T10. Move back to Singapore

| Step | Who | Do | Expect |
|---|---|---|---|
| 1 | You | Plan the primary and share the result. **Do not apply it** | Claude records the differences |
| 2 | Claude | Watches Singapore | It is `available` as a secondary (about 13 minutes on 2026-12-25) |
| 3 | You | Switch back (command below) | Singapore is the writer |
| 4 | You | Look for the T8 row in Singapore | It is there |
| 5 | You | Plan the primary again and share the result | **Only** the rule from T8 step 3 is missing. Anything else: stop |
| 6 | You | Apply the primary | The app works, and CONFIRMED goes to OK |
| 7 | You | Remove the Tokyo app with the clean-up workflow, region **ap-northeast-1** | ⚠️ Choosing ap-southeast-1 **destroys both databases** |
| 8 | You | Delete the table `dr_test_t8` | |
| 9 | You | Apply `dr-promotion/` in the mode you want to keep, then end the freeze | Plans of all three projects show no changes |

```sh
aws rds switchover-global-cluster --region ap-northeast-1 \
  --global-cluster-identifier capstone-global-cluster \
  --target-db-cluster-identifier arn:aws:rds:ap-southeast-1:249899229305:cluster:capstone-cluster
```

---

## Finished when

- T0 to T10 all pass.
- Singapore is the writer again.
- Plans of the primary, `dr-detection/` and `dr-promotion/` show no changes.

---

## Reference (not needed to run the tests)

**The rules that stop a run**

| Rule | The runbook stops when | Tested by |
|---|---|---|
| 1 | Tokyo is already the writer | T0, T9 |
| 2 | A failover is already in progress | T0 only |
| 3 | An older run is still active | T0, T5 |
| 4 | The CONFIRMED alarm is not in ALARM | T0, T2, T6 |
| 5 | The database cannot be read | T0 only |

**Open items from the spec (§15):** V1 is settled by T4a and T4b, and V4 by T10. V5 is only partly answered by T8.

**What these tests cannot prove:** behaviour in a real Singapore outage, how much data one would lose, and a guaranteed recovery time.

**Skipped (decision 2026-12-28):** the mocked `terraform test`. Claude checks the failover permission by hand in Stage 2 instead.

**Proposed, not decided:**
- **N1:** find out why the health check gets HTTP 401 when the driver is down, and whether a login problem alone can raise CONFIRMED.
- **N2:** stop the health check while a run waits, then approve. The runbook may read the silence as recovery.

**Good to know**
- The T2 replay uses an event from 2026-12-25. The archive keeps it for 90 days. After that, use the times of a newer CONFIRMED event.
- Every replay needs a new name.
- Applying `dr-detection/` turns the health check on, unless you add `-var="detection_enabled=false"`.
- This is the only file that defines the Phase 2 tests. The design is in `.claude/specs/db_promotion_flow_specs.md`.
