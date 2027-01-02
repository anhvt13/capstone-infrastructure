# Final test report: DR database promotion

| | |
|---|---|
| Report date | 2027-01-02 |
| Covers | The whole round, Stages 1 to 4 of `.claude/plans/db_promotion_test_plan.md` |
| Code | Commit `414b00b`, no local changes in `dr-promotion/` or `dr-detection/` at T0 |
| Times | UTC. Local time is UTC+7 |

## 1. Summary

**The runbook stopped every time it should have, and it moved the database to Tokyo, which was then switched back to Singapore. The round is not fully complete: T8 is partial.**

- Outage to confirmed Tokyo writer: **10 min 10 s**, including the approval.
- **Not shown:** that an application in Tokyo can run against, or write to, the promoted database.
- The plan's "Finished when" (T0 to T10 all pass) is **not fully met**.

**Who did what.** The user ran every command that changed AWS and gave every approval and rejection. Claude ran local tests, previewed plans, read AWS with the `readonly` profile and, at the user's request, edited the test plan.

## 2. Results

| Test | What it shows | Result |
|---|---|---|
| T0 | The code is correct (runbook 43 of 43, health check 7 of 7) | Pass |
| T1 | Phase 1 did not change | Pass |
| T2 | An old event causes no promotion | Pass |
| T4b | No answer is not "yes" (60 s timeout) | Pass |
| T3 | An approved drill leaves the database alone | Pass |
| T5 | A second run is refused while one is active | Pass |
| T6 | Approval after recovery does nothing | Pass |
| T7 | A failed start raises an alarm, and the repair works | Pass |
| T8 | A real promotion to Tokyo | **Partial:** steps 1 to 6 pass. The Tokyo app and test write were removed and not run |
| T9 | A second promotion is refused ("Rule 1") | Pass |
| T10 | The database moves back to Singapore | Pass, with deviation |

T4a (you reject) was removed from the plan. T2's rejected drill run covers it.

## 3. Findings

| # | Finding | Status |
|---|---|---|
| F1 | Removing the database rule did not cut the app off while health was watched. Open RDS Proxy connections are the likely reason (inference) | Method dropped from the plan |
| F2 | The HTTP 503 outage after that attempt | Cause not established |
| F3 | With `driver-service` at 0, the health check got HTTP 401, not a server error. A login fault may look like an outage (N1) | Open |

## 4. Changes to the test plan during the round

All were made at the user's request, and logged. They are not committed.

1. Removed T4a.
2. T8 step 3 stops `driver-service` instead of removing the database rule. T8 step 2, the step 4 note, T10's primary plan check and the watcher table were updated to match.
3. Removed T8 steps 7 and 8, and the T10 steps that depended on them. This was done after T8 was closed as partial.

The drill step in T2 had also been added by the user before this report's tests.


## 5. Not proven

- An application in Tokyo using or writing to the promoted database.
- Data loss. No test row was written or checked. RPO lag read 0 ms at approval, which is not proof.
- Rules 2 and 5 in AWS (unit tests only).
- The default 4-hour approval timeout.
- Whether a stopped health check reads as recovery (N2).
- Behaviour in a real Singapore regional outage.

## 6. Final state

- Singapore is the writer, Tokyo a connected secondary (08:47).
- All alarms OK, both Singapore services 1 of 1 tasks.
- Runbook in `dry_run`, with no failover permission.
- `dr-detection/` and `dr-promotion/` plans: no changes. Primary plan: no changes (reported by the user).
- The user was told the freeze can end.

## 7. Recommended next steps

1. Decide whether to run the dropped part of T8 (Tokyo app and test write) in a later round. It needs the plan changed back first.
2. Look into N1 and N2 before relying on the runbook in a real outage.
3. Find out about the deleted replica (F5).
4. Delete the snapshot `before-dr-test` when no longer needed.
5. Commit the updated test plan if the changes should stay.
6. `CLAUDE.md` says `dr-promotion` should default to `failover` once the tests pass. With T8 partial, decide that deliberately.
