# Test report: DR database promotion

| | |
|---|---|
| Report date | 2026-12-28 |
| Covers | `dr-promotion/` (Phase 2), and the parts of `dr-detection/` (Phase 1) that start it |
| Test plan | `.claude/plans/db_promotion_test_plan.md` |
| Times | UTC. Local time is UTC+7 |

## 1. Summary

**The main path works. Most of the safety tests have not been run, so the feature is not ready to accept.**

- On 2026-12-25 a real CONFIRMED event started the runbook, `architecting-role` approved it, and Tokyo became the writer. The failover step and the wait took **68 seconds**.
- All local checks pass.
- Rejection, duplicate, recovery, drill and failback are **not proven**.
- The AWS tests cannot continue now: the Aurora clusters no longer exist.

| Result | Tests |
|---|---|
| Passed | T0 |
| Partly proven | T7, T8 |
| Not run | T2, T3, T4, T5, T6, T9, T10 |
| Blocked | T1 |

**Who did what.** Claude ran the local checks and read AWS with the `readonly` profile. The runs on 2026-12-25 happened before this report. Claude did not start or approve them, and analysed them from the AWS records.

## 2. Local checks (run 2026-12-28)

| Check | Result |
|---|---|
| Runbook unit and structural tests (T0) | 43 of 43 passed |
| Health-check function unit tests | 7 of 7 passed |
| Claude hook, sample commands | 33 of 33 as expected |
| `terraform fmt` and `validate`, both projects | Passed |
| `terraform plan`, both projects | **Could not run.** The primary state has no outputs, because the primary infrastructure is not deployed |
| Mocked `terraform test` (plan step 4) | **Not written** |

## 3. Runs in AWS on 2026-12-25

| CONFIRMED | Run | Mode | Result |
|---|---|---|---|
| 04:26 | none | | **Runbook did not start.** The `start-failed` alarm fired |
| 05:45 | `3214bef8` | `dry_run` | Failed: `aws:approve` rejected a message with line breaks |
| 06:26 | `471c5249` | `failover` | Failed: same cause. No failover |
| 06:44 | `de454337` | `failover` | **Promoted** |

### Timeline of the successful run

| Time | Event | Since the first failed check |
|---|---|---|
| 06:39:41 | First failed health check | 0 |
| 06:44:09 | CONFIRMED, runbook starts | 4 min 28 s |
| 06:48:21 | Approved | 8 min 40 s |
| 06:48:35 | Failover requested | 8 min 54 s |
| 06:49:23 | Aurora reports the global failover complete | 9 min 42 s |
| 06:49:43 | Runbook confirms the Tokyo writer is available | **10 min 2 s** |
| 07:02:11 | Singapore finishes resynchronising as a secondary | 22 min 30 s |

This is one measurement of a **simulated** outage: Aurora in Singapore was healthy, and `driver-service` had 0 desired tasks. It is not a recovery time guarantee, and it says nothing about data loss in a real regional failure.

## 4. Status of each test

| Test | Status | Evidence or gap |
|---|---|---|
| T0 Unit tests | **Passed** | Section 2 |
| T1 Phase 1 untouched | **Blocked** | Needs a plan of `dr-detection/`, which needs the primary state |
| T2 Event replay | **Not run** | No replay exists. Live events did start the runbook |
| T3 Drill, approved | **Not run** | No health check was marked as a drill |
| T4 Rejected and timed out | **Not run** | No run was rejected or timed out. A *failed* approval step did reach `notifyNotApproved` twice |
| T5 Duplicate | **Not run** | No overlapping runs |
| T6 Recovery before approval | **Not run** | |
| T7 Start failure | **Partly proven** | The alarm fired at 04:26 on a real start failure. The planned test was not done, and email delivery was not checked |
| T8 Real promotion | **Partly proven** | Trigger, evidence, approval, recheck, failover and wait all worked. No evidence of a test write in Tokyo |
| T9 Already promoted | **Not run** | No later run |
| T10 Failback | **Not run** | RDS shows no switch back to Singapore on 25 December. Both clusters were deleted while Tokyo was the writer |

"Not run" means that AWS holds no record of it.

### Verification items (spec §15)

| Item | Status |
|---|---|
| V2 EventBridge starts the runbook | Settled by the live events |
| V3 New document version becomes the default | Settled: the 06:44 run used version 2 |
| V6 Failover works with this engine and instance type | Settled by the 06:44 run |
| V7 Assumed `architecting-role` is accepted as approver | Settled |
| V8 Multi-line evidence report is accepted | Settled: `sendEvidence` succeeded |
| V1 A rejection or timeout follows `onFailure` | Open. Seen only for a failed step |
| V4 Terraform drift after failover, V5 lag during a real outage | Open |

## 5. Findings

| # | Finding | Severity | Status |
|---|---|---|---|
| F1 | The approval message contained line breaks, so nobody could approve | High | **Fixed** (spec v4) and proven by the 06:44 run |
| F2 | The deployed runbook is still in `failover` mode. The `dry_run` default exists only in local code | High before the next test | Open. No database exists today |
| F3 | The first CONFIRMED event did not start the runbook | High | Later starts worked. **The cause is not recorded** in what was read |
| F4 | Every failed health check on that day was **HTTP 401**, not a 5xx or a timeout. An authentication fault would look the same as a database outage | Medium | Open. Find out why the BFF answers 401 when the driver is down |
| F5 | CONFIRMED returned to OK at 07:12 **without a healthy check**. The last check, at 07:05, still failed, and then the checks stopped. "OK" can mean silence, not recovery | Medium | Known design limit (Phase 1 spec §16.2). Stop rule 4 would read it as recovery |

## 6. Current AWS state (2026-12-28)

| Item | State |
|---|---|
| Aurora clusters in both regions | None |
| Phase 1 | Deployed. Health check schedule **disabled**, alarms OK |
| Phase 2 | Deployed. Start rule enabled, `failover` mode |

## 7. Next steps

1. Write the mocked `terraform test`. It needs no AWS resources.
2. Redeploy the primary, with detection still off.
3. Plan and apply `dr-promotion/` in `dry_run`. Run T1.
4. Turn detection on and run T2 to T7. Look into F4 at the same time.
5. With a new go-ahead, repeat T8 with a test write, then run T9 and T10.

## 8. Evidence

- Runs: `aws ssm get-automation-execution`, IDs `3214bef8-4fb8-485a-8bff-d9a64741ede9`, `471c5249-ef33-4754-8f09-7da0c25acf99`, `de454337-b42c-45c9-b2de-d6d88df6d839`. SSM keeps them for 30 days.
- Failover, resynchronisation and deletion: `aws rds describe-events` in both regions. RDS keeps events for 14 days.
- Health checks: `/aws/lambda/capstone-dr-primary-health-check`, 04:15 to 07:05.
- Alarm changes: `aws cloudwatch describe-alarm-history`.
