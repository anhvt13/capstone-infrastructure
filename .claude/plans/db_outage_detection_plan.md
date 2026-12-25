# Implementation plan: primary database outage detection (Phase 1)

| | |
|---|---|
| Status | Steps 1 to 3 written. Nothing is applied |
| Date | 2026-12-23 |
| Implements | `.claude/specs/db_outage_detection_flow_specs.md`, draft v10 |
| Replaces | The 2026-12-22 version of this plan (draft v7, "probe" names, V1 open) |

## 1. Goal

A Lambda in Tokyo calls `GET http://<singapore-alb>/driver/health` every minute. HTTP 200 with `{"status":"UP"}` means the database cluster is healthy (spec §1.4). After 5 failed minutes in a row, send one email and publish one event that Phase 2 can listen for.

```
Scheduler (1 min) → health-check function → metric PrimaryDeepHealthy
   → metric alarm system-health-check (5 of 5) → composite alarm primary-db-outage-confirmed
        ├─► SNS email
        └─► default event bus → archive, audit log, (Phase 2 rule, later)
```

**Decisions this plan follows**

| Topic | Decision |
|---|---|
| Detection | System health check only. The replication lag check is a future improvement (spec §16.1) |
| Composite alarm | Kept, with one child, so more checks can be added later |
| Event bus | The default bus, with the archive and audit log as in the spec |
| Region and state | Everything in ap-northeast-1. State in the existing bucket, key `dr-detection/terraform.tfstate` |
| Upstream dependency | The primary infrastructure. The ALB DNS name is its output `capstone_alb_dns`, read from remote state |

**Not included:** Phase 2, a CI workflow, the silent-check alarm (spec §16.2), and any change to `legacy-network/`, `secrets-infrastructure/` or `aws-infrastructure/` (other than the `capstone_alb_dns` output).

## 2. Who does what

| | Claude | You |
|---|---|---|
| Write code, run unit tests, `fmt`, `validate`, `plan` | ✅ | |
| `terraform apply` and `terraform destroy` | Blocked by `.claude/hooks/block-execute.sh` | ✅ In your own terminal |
| Confirm the SNS email | | ✅ |
| Outage tests T4 and T5 | Prepares commands, reads the results | ✅ Runs them, or approves each one |

## 3. Prerequisites

None of these block steps 1 to 3. All are needed before step 4.

| #  | Check | Why |
|----|---|---|
| P1 | The primary stack is running, and its own `terraform plan` shows no unexpected changes | It is the upstream dependency, and T5 is restored by re-applying it |
| P1a | The primary has been applied **since `capstone_alb_dns` was added** to `aws-infrastructure/outputs.tf` | Without the output in the primary state, the `dr-detection` plan fails |
| P2 | `curl -i http://<alb-dns>/driver/health` returns 200, and the body contains exactly `"status":"UP"` with no spaces | The function matches these exact characters |
| P3 | A local AWS profile with administrator rights | The GitHub deployment role has no permissions for this project (V5) |
| P4 | `dr-detection/terraform.tfvars` with `alert_email_endpoints` | `*.tfvars` is gitignored. Never commit the address |


## 4. Steps

### Step 1: project skeleton

| File | Content |
|---|---|
| `version.tf` | Terraform >= 1.10, aws ~> 6.0, archive ~> 2.0 |
| `provider.tf` | Default = ap-northeast-1. Alias `primary` = ap-southeast-1, declared but unused |
| `state.tf` | Existing bucket, key `dr-detection/terraform.tfstate`, `use_lockfile = true` |
| `variables.tf` | Spec §8.4. `drill_level` accepts only `none` or `confirmed` |
| `.gitignore` (repo root) | Add `dr-detection/.terraform/` and `dr-detection/.build/` |

**Done when:** `terraform init -backend=false`, `fmt -check -recursive` and `validate` pass.

### Step 2: health-check function and unit test (T0)

- `function/primary-health-check/index.mjs`, from spec §5.1. No dependencies. Records 1 or 0, and never throws.
- `function/primary-health-check/index.test.mjs`, run with `node --test` against a local HTTP server. The function reads its settings when it loads, so each test sets the environment first and then imports it fresh.

| Case | Expected `PrimaryDeepHealthy` |
|---|---|
| 200, `{"status":"UP"}` | 1 |
| 200, `{"status":"DOWN"}` | 0 |
| 503 and 500 | 0 |
| No answer before the timeout | 0 |
| Connection refused | 0 |
| `FORCE_FAIL=true` with a healthy server | 0, and no request is sent |

Every case also checks that the log line is valid EMF: namespace, `Target` dimension and both metrics.

**Done when:** all cases pass.

### Step 3: AWS resources

| File | Resources | Watch for |
|---|---|---|
| `data.tf` | Primary remote state, function zip | Zip only `index.mjs`, not the test |
| `health_check.tf` | Log group (14 days), Lambda, schedule, two IAM roles | The Lambda role can write only to its own log group. The scheduler role can invoke only this function |
| `alarms.tf` | `capstone-dr-system-health-check`, `capstone-dr-primary-db-outage-confirmed` | Missing data = `notBreaching`. Only the composite has actions |
| `notifications.tf` | SNS topic `Automation-capstone-dr-alerts`, policy, email subscriptions | The policy lets CloudWatch publish, for this account only. No AWS-managed encryption key |
| `events.tf` | Archive, audit log group and its policy, rule, target (90 days) | Match only alarm names that start with `capstone-dr-` |
| `outputs.tf` | Spec §8.5 | |

**Done when:** `fmt -check -recursive` and `validate` pass.

### Step 4: first apply and baseline (T1)

1. Claude runs `terraform init` and `terraform plan`. Expected: about 17 resources plus one per email address, all in ap-northeast-1, with 0 to change and 0 to destroy.
2. You review the plan, then run `terraform apply` in `dr-detection/`.
3. You confirm the subscription email.
4. Wait one hour, then check the metric.

**Done when:** there are 60 datapoints in the hour, one per minute and all equal to 1, and both alarms are OK. This also settles V3, V4 and V6.

### Step 5: tests, from safest to most disruptive

| Order | Test | Action | Expected |
|---|---|---|---|
| 1 | **T2** drill | Apply with `drill_level = "confirmed"` | One email and exactly one composite ALARM event, in about 6 minutes |
| 2 | **T3** recovery | Apply with `drill_level = "none"` | One OK email and one OK event |
| 3 | **T6** silent check | Apply with `detection_enabled = false`, wait 10 minutes, then turn it back on | No datapoints, no alarm, no email |
| 4 | **T4** application tier down | Scale `driver-service` to 0, then back to its previous count | CONFIRMED fires, then recovers |
| 5 | **T5, run 1** driver cut off from RDS Proxy | Remove the port 5432 inbound rule on the RDS Proxy security group that allows the private security group | CONFIRMED fires |
| 6 | **T5, run 2** RDS Proxy cut off from Aurora | Restore run 1 first. Then remove the port 5432 inbound rule on the DB security group that allows the RDS Proxy security group | CONFIRMED fires |
| 7 | **T7** planned destroy | `detection_enabled = false`, then the primary clean-up workflow | No email, no event. Run it the next time you destroy the primary anyway |

- T4 and each T5 run take the Singapore application down for about 10 minutes.
- Restore T5 by re-applying the primary stack, which recreates the rule. After T4 and after each T5 run, a primary `terraform plan` must show no changes.
- T8 (replay an archived event) is run with Phase 2.

**If T5 run 2 does not fire:** RDS Proxy is hiding the loss of Aurora. Stop, and add a health indicator to `capstone-driver-service` that runs a real query (`SELECT 1`). Then repeat the run. No other check would catch this.

### Step 6: documentation

- `CLAUDE.md`: add `dr-detection/` as the fourth Terraform project, with its commands. Mark Phase 1 as built.
- `README.md`: add it to the onboarding order, after the primary stack.
- Spec: record the test results, and close V3, V4 and V6.

## 5. Order and stopping points

```
Steps 1, 2, 3      no AWS changes
      │
      ▼
[you review the code]
      │
      ▼
Step 4             you apply, then a one-hour baseline
      │
      ▼
T2, T3, T6         safe: the primary is not touched
      │
      ▼
[your go-ahead]
      │
      ▼
T4, T5             the primary application goes down
      │
      ▼
Step 6             documentation
```

## 6. Risks

| Risk | Handling |
|---|---|
| CONFIRMED fires while Aurora is healthy (BFF, driver, Valkey, Cognito, bad deployment) | Accepted (spec §3.2). Phase 2 requires human approval |
| The health-check function stops and nobody notices | Accepted (spec §16.2) |
| Rebuilding the primary changes the ALB address | Re-apply `dr-detection/` after each rebuild |
| Destroying the primary raises a false outage | Set `detection_enabled = false` first |
| Re-applying the primary during T5 also ships unrelated changes | P1: the primary plan must be clean before testing |

## 7. Rollback

You run `terraform destroy` in `dr-detection/`. Nothing depends on it until Phase 2 exists. It does not touch the primary or DR stacks.

## 8. Finished when

- T0 to T6 pass, including both T5 runs. T7 passes at the next planned destroy.
- Every created resource is in ap-northeast-1.
- The only change to the three existing Terraform projects is the `capstone_alb_dns` output.
- Cost is about 2 USD a month.

## 9. Later, as separate work

1. Add the permissions in spec §12 to the `github-actions-infrastructure` repo.
2. Add `dr-detection-deployment.yml` and `dr-detection-clean-up.yml`.
3. Write the Phase 2 spec.
