# Spec: GitHub Actions workflow for dr-promotion

| | |
|---|---|
| Status | **v2.1.** Decisions P1 to P4 made by the reviewer on 2027-01-01. v2.1: the review job uses the `dr-promotion/` rules in `REVIEW.md` (2.5). Plan: `.claude/plans/dr_promotion_pipeline_plan.md`. Nothing implemented |
| Date | 2027-01-01 |
| Scope | Review, test, plan and deploy `dr-promotion/` from GitHub |
| Workflow | `.github/workflows/dr-promotion-deployment.yml` (new) |
| Repositories changed | `capstone-infrastructure`, `github-actions-infrastructure`, `github-bootstrap-role` |
| Model | `.claude/specs/dr_detection_pipeline_spec.md` (v1.2). Its D4 gives `dr-promotion/` its own pipeline |
| Design of what is deployed | `.claude/specs/db_promotion_flow_specs.md` (v4) |

## 1. Goal and boundary

The workflow **deploys the promotion runbook. It never runs it.**

```
Pull request ─┬─► claude-review   (comments only, no AWS access)
              └─► plan            (tests and plan, nothing applied)

Manual run ─────► plan ──► your approval (prod) ──► apply
                  operation: dry_run | failover | off
```

The workflow must never:
- start, approve, reject or signal an automation run
- fail over or switch over the database
- replay events
- run on a push to `main`

It is not part of the recovery path. It needs the state bucket in Singapore, so the mode is set **before** an outage (promotion spec, section 7).

## 2. Workflow

### 2.1 Triggers

| Trigger | What happens |
|---|---|
| Pull request that changes `dr-promotion/**` or this workflow | Claude review, tests and plan. Nothing is applied |
| Manual run (`workflow_dispatch`) | Plan, approval, then apply |
| Push to `main` | **Nothing** |

### 2.2 Inputs

| `operation` | `promotion_mode` | `promotion_enabled` | Meaning |
|---|---|---|---|
| `dry_run` (default) | `dry_run` | `true` | Safe: the runbook role cannot fail over |
| `failover` | `failover` | `true` | Armed: an approved run moves the database |
| `off` | `dry_run` | `false` | The CONFIRMED event starts nothing. Manual starts still work |

A second input, `confirm`, must be the word `FAILOVER` when `operation` is `failover`. Otherwise the run stops in `plan`.

Both variables are always passed to Terraform. A pull request plans with the `dry_run` values.

**Deploying a code change after arming:** choose `failover` again. The default would disarm the runbook, so the job summary shows the mode **before and after**, and warns when a run goes from `failover` to `dry_run`.

`approval_timeout_seconds` is not an input. Test T4b stays a local command.

### 2.3 Jobs

**`claude-review`** (pull requests only): reviews against the `dr-promotion/` rules in `REVIEW.md`. See 2.5.

**`plan`** (every trigger)
1. Install Terraform, then run the unit tests with Python 3.12: `python -B -m unittest discover -s tests -t .` in `dr-promotion/runbook/`. A **skipped** test fails the job: without Terraform, the tests that protect the approval are skipped silently.
2. `terraform fmt -check`, `init`, `validate`.
3. Check that the primary and `dr-detection` states have the outputs that `data.tf` reads. Stop with a clear message if not.
4. `terraform plan -out=tfplan`. Pull requests use `-lock=false`.
5. Job summary: operation, current and new mode, add, change and destroy counts, and whether the failover permission is added or removed.
6. Manual runs: upload `tfplan`, kept for 1 day.

**`apply`** (manual runs, `refs/heads/main` only, `prod` environment)
1. **Stop if a run of the runbook is active or waiting for approval.** Applying would change the runbook or its permissions under that run. Finish or cancel it first.
2. Apply the saved plan.
3. Job summary, read from AWS: the mode, whether the start rule is enabled, and the runbook's default version. Armed is marked clearly.

### 2.4 Rules
- One manual run at a time, with `cancel-in-progress: false`. Pull requests use their own group.
- Inputs reach scripts through `env:`, never directly inside a script.
- Same Terraform version as the detection workflow, in both jobs.
- AWS access uses OIDC. No stored AWS secret.

### 2.5 Claude code review

The same job as in the detection workflow (detection spec, 2.5): same action, plugin, credential and permissions. It skips drafts and forks. Only the instruction differs:

```yaml
claude_args: >-
  --allowedTools "mcp__github_inline_comment__create_inline_comment"
  --append-system-prompt "Also check every change against REVIEW.md. Check the Block rules under 'dr-promotion/ and its workflow' first, then the general Block rules, then the Warn rules. Quote the rule that is broken and label each finding Block or Warn."
```

**Which rules apply**

| Rules in `REVIEW.md` | Used for |
|---|---|
| Block, `dr-promotion/` and its workflow | Checked first |
| Block, general | The `dry_run` default, the human approval and recheck, no new dependency on Singapore, no secrets |
| Warn, general and `dr-promotion/` | Checked last |

`REVIEW.md` is the only place that defines the rules. This spec and the workflow refer to them and do not copy them.

**Limits**
- **Open findings block the merge (reviewer, 2027-01-02).** `main` requires resolved conversations, so every inline finding must be resolved first: you confirm the fix or accept the risk. It does not stop the plan. A failed review leaves no findings, so check that it ran.
- **It sees only this repository.** The explicit deny in 3.2 lives in `github-actions-infrastructure`, so check that by hand.
- **Expect one review per pull request.** The plugin stops if Claude has already commented, so later pushes may not be reviewed.
- **A pull request that changes both projects starts both workflows.** Two jobs started together may both comment.
- **A pull request that edits `REVIEW.md` may be reviewed against its own version** (V4). Read such a change yourself.

## 3. IAM (decision P1)

Reuse `github-actions-infrastructure-deployment-role` and add the missing permissions.

### 3.1 What the role can do today

Read from the code in `github-actions-infrastructure` on 2027-01-01, not from AWS.

| Area | Today |
|---|---|
| Primary and `dr-detection` states | Can read both |
| `dr-promotion` state and resources | No access |
| Fail over or switch over the database, start or signal a run, replay events | Not granted |
| `rds:RemoveFromGlobalCluster` | **Granted.** The primary clean-up needs it |

### 3.2 New policy: `github-actions-capstone-dr-promotion-policy`

In `github-actions-infrastructure/modules/infras-role/`. It becomes the 9th attached policy (the default limit is 10).

| Area | Access needed | Limit to |
|---|---|---|
| State | Get and put the state; get, put and delete the lock | `dr-promotion/terraform.tfstate` and `.tflock` |
| SSM document | Create, read, update, set default version, delete, tag | `capstone-dr-promote-database` |
| SSM runs | `ssm:DescribeAutomationExecutions`, for the check before `apply` | `*`: AWS allows no narrower scope |
| IAM roles | Manage roles and inline policies | `capstone-dr-promotion-runbook`, `capstone-dr-promotion-trigger` |
| Pass role | `iam:PassRole` to `events.amazonaws.com` | `capstone-dr-promotion-trigger` |
| IAM policy | Create, read, version, delete, tag | `capstone-dr-promotion-approver` |
| EventBridge | Rules, targets, tags | `capstone-dr-start-promotion`, `capstone-dr-promotion-audit` |
| CloudWatch | Put, delete and tag the alarm | `capstone-dr-promotion-start-failed` |
| Logs | Log group, retention, tags | `/aws/events/capstone-dr-promotion` |

Describing alarms and managing log resource policies are already granted on `*` by the detection policy.

**Explicit deny, in the same policy:** `rds:FailoverGlobalCluster`, `rds:SwitchoverGlobalCluster`, `ssm:StartAutomationExecution`, `ssm:SendAutomationSignal`, `events:StartReplay`. None is granted today, so no existing workflow loses anything. `rds:RemoveFromGlobalCluster` is **not** denied, because that would break the primary clean-up.

### 3.3 Bootstrap role

Add the new policy's ARN to `ManageRolePolicy` in `github-bootstrap-role`, and apply it locally. Without this, the role workflow is denied.

**Order:** the `dr-promotion/` review rules on `main`, bootstrap role, deployment role, then the workflow.

### 3.4 Accepted risk (reviewer, 2027-01-01)

The role accepts pull request runs, and the `plan` job executes pull request content (unit tests, `terraform plan`). Code in a pull request can therefore rewrite the runbook, change the approvers, or grant the failover permission to the runbook role **before anyone approves**. The explicit deny stops the role from failing over directly, but not from changing the runbook that can.

- **What limits it:** forks are skipped, so only someone who can push to this repository can do it.
- **What would close it:** a separate plan role, and a deployment role that refuses pull request runs (section 6).

## 4. Prerequisites
- `REVIEW.md` with the `dr-promotion/` rules is merged to `main` **before** the workflow's own pull request.
- The primary infrastructure is deployed, and `dr-detection/` is applied.
- The first deployment uses `dry_run`.
- `failover` is used only for test T8, and as the normal setting after the tests pass (promotion spec, D4).
- Run `off` before planned maintenance only if detection stays on. Before a primary destroy, turn detection off as today.

## 5. Acceptance

| # | Check |
|---|---|
| B1 | A pull request shows test results and a plan, uploads nothing and changes nothing |
| B2 | A pull request never starts `apply`, even when its tests and plan pass |
| B3 | A push to `main` starts nothing |
| B4 | `apply` waits for a reviewer |
| B5 | After `dry_run`, the runbook role has no failover permission, and a second run plans no changes |
| B6 | `failover` without `confirm = FAILOVER` stops before the plan |
| B7 | After `failover`, the permission exists. After `dry_run` again, it is gone |
| B8 | `off` disables the start rule |
| B9 | `apply` stops while a run waits for approval |
| B10 | A changed runbook becomes the default document version |
| B11 | Logs and artifact hold no secret and no email address |
| B12 | The role is denied the five actions listed in 3.2, and the other workflows still plan without errors |
| B13 | A failing runbook unit test stops the plan |
| B14 | `terraform plan` in `dr-detection/` shows no changes afterwards |
| B15 | A throwaway pull request that breaks a `dr-promotion/` Block rule, such as `maxAttempts: 3` on the failover step, gets a comment that quotes the rule and says Block. Close it without merging |
| B16 | The review job has no `id-token` permission, and a failed review does not stop the plan |

B7 arms the runbook. Do it only when no outage drill is running, and end with `dry_run`.

## 6. Out of scope
- Starting or approving runs, failover and failback
- Deploying the Tokyo application after promotion
- A destroy workflow for `dr-promotion/`
- Changes to the detection workflow
- Separate roles for plan and deploy (3.4)

## 7. Decisions

| ID | Question | Decision (reviewer, 2027-01-01) |
|---|---|---|
| P1 | Which role? | Reuse `github-actions-infrastructure-deployment-role` and add the missing permissions |
| P2 | Can `failover` be set from GitHub? | Yes, with `confirm` and `prod` approval |
| P3 | Block `apply` while a run is active? | Yes |
| P4 | Review job in this workflow too? | Yes, as detection D6 |

## 8. To verify during implementation

| ID | Item |
|---|---|
| V1 | The role in AWS matches the code described in 3.1 |
| V2 | The exact actions, from access-denied errors. Each addition is checked against `REVIEW.md` |
| V3 | Whether creating or updating the document also needs `iam:PassRole` on the runbook role |
| V4 | Which version of `REVIEW.md` the review reads: `main` or the pull request. The action takes `CLAUDE.md` from the base branch |

## 9. Documents to update when implemented
- `.claude/plans/db_promotion_test_plan.md`: the apply commands in Stage 2 and T8
- `CLAUDE.md`: the workflow for `dr-promotion/`, and the role's new permissions
- `README.md`: how `dr-promotion/` is deployed
- `db_promotion_flow_specs.md`, section 16: the CI workflow is no longer a future improvement
