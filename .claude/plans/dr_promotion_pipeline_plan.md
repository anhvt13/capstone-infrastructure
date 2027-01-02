# Implementation plan: GitHub Actions workflow for dr-promotion

| | |
|---|---|
| Status | **Approved 2027-01-01.** Step 1: done. Steps 2 and 3: code written, not committed or applied. Steps 4 to 6 not started |
| Date | 2027-01-01 |
| Implements | `.claude/specs/dr_promotion_pipeline_spec.md`, v2.1 |

## 1. Goal

One workflow that reviews, tests and plans `dr-promotion/` on a pull request, and deploys it from GitHub only after your approval. It never runs the runbook.

```
Pull request ─┬─► claude-review   (dr-promotion rules, comments only)
              └─► plan            (tests and plan, nothing applied)

Manual run ─────► plan ──► your approval (prod) ──► check for active runs ──► apply
                  operation: dry_run | failover | off
```

## 2. Found while planning

Checked on 2027-01-01, in the code and in AWS with the `readonly` profile.

| # | Finding | What the plan does |
|---|---|---|
| F1 | The runbook tests need the `terraform` command. Without it they are **skipped, and the test run still passes**. They include "no path reaches failover without approval" | Installs Terraform **before** the tests, and fails if any test is skipped |
| F2 | Nothing is deployed: the primary, `dr-detection` and `dr-promotion` states hold no resources | Steps 2 and 3 can start now. A full pull request plan and the manual runs wait for step 5 |
| F3 | The `dr-promotion/` review rules are already on `main` | Step 1 is done |
| F4 | The first run creates everything, so there is no "mode before" | The summary says "not deployed". Any other read error stops the run |
| F5 | The runbook scripts are embedded in the plan | The artifact is only `tfplan`, with no zip |
| F6 | Changing the mode changes the runbook role and the start settings, not the document | The new-version check (B10) uses test T4b, which does change the document |

## 3. Who does what

| | Claude | You |
|---|---|---|
| Write code, run tests, `fmt`, `validate` | ✅ | |
| Check AWS with the `readonly` profile | ✅ | |
| Every `terraform apply` | Blocked | ✅ |
| Commit, push, open pull requests | Only when you ask | ✅ |
| Merge pull requests | Never | ✅ |
| Run the workflow, approve `prod`, start or answer a runbook run | Never | ✅ |

## 4. Prerequisites

| # | Check | Needed from |
|---|---|---|
| R1 | Review rules on `main` | ✅ Done |
| R2 | `prod` requires a reviewer, and the secret `CLAUDE_CODE_OAUTH_TOKEN` exists. Both are shared with the detection workflow | Step 4 |
| R3 | The primary infrastructure is deployed | Step 5 |
| R4 | `dr-detection/` is deployed | Step 5 |

## 5. Steps

### Step 1: review rules on main ✅

Done. Nothing to do.

### Step 2: IAM permissions

**2a. `github-bootstrap-role`:** add `policy/github-actions-capstone-dr-promotion-policy` to `ManageRolePolicy` in `github-actions-bootstrap-role.tf`. You apply it locally, from the folder that holds its state.

**2b. `github-actions-infrastructure`:** add `modules/infras-role/github-actions-dr-promotion-policy.tf`, and attach it in `github-actions-infras-deployment-role.tf`.

| Statement | Actions | Resource |
|---|---|---|
| State | `s3:GetObject`, `PutObject` | `dr-promotion/terraform.tfstate` |
| Lock | `s3:GetObject`, `PutObject`, `DeleteObject` | `dr-promotion/terraform.tfstate.tflock` |
| Document | `ssm:CreateDocument`, `GetDocument`, `DescribeDocument`, `DescribeDocumentPermission`, `ListDocumentVersions`, `UpdateDocument`, `UpdateDocumentDefaultVersion`, `DeleteDocument`, `ListTagsForResource`, `AddTagsToResource`, `RemoveTagsFromResource` | `document/capstone-dr-promote-database` |
| Active runs | `ssm:DescribeAutomationExecutions` | `*`, because AWS allows no narrower scope |
| Roles | The same role actions as the detection policy | `capstone-dr-promotion-runbook`, `capstone-dr-promotion-trigger` |
| Pass role | `iam:PassRole`, only to `events.amazonaws.com` | `capstone-dr-promotion-trigger` |
| Approver policy | `iam:CreatePolicy`, `GetPolicy`, `GetPolicyVersion`, `ListPolicyVersions`, `CreatePolicyVersion`, `DeletePolicyVersion`, `DeletePolicy`, `TagPolicy`, `UntagPolicy` | `policy/capstone-dr-promotion-approver` |
| Event rules | The same rule and target actions as the detection policy | `rule/capstone-dr-start-promotion`, `rule/capstone-dr-promotion-audit` |
| Alarm | `cloudwatch:PutMetricAlarm`, `DeleteAlarms`, `ListTagsForResource`, `TagResource`, `UntagResource` | `alarm:capstone-dr-promotion-start-failed` |
| Log group | The same log group actions as the detection policy | `/aws/events/capstone-dr-promotion` |
| **Explicit deny** | `rds:FailoverGlobalCluster`, `rds:SwitchoverGlobalCluster`, `ssm:StartAutomationExecution`, `ssm:SendAutomationSignal`, `events:StartReplay` | `*` |

Regional resources are in `ap-northeast-1`. This list comes from reading the code. If a run is denied an action, we add only that action.

You merge 2b, then run the "Infrastructure Deployment Role Initialize" workflow. **It applies right after its `prod` approval, without waiting for you to read the plan,** so review the code first.

**Done when:** the role has 9 attached policies and the live policy matches the code (V1). `readonly` cannot read this role, so you run these and share the output:

```sh
aws iam list-attached-role-policies --role-name github-actions-infrastructure-deployment-role
aws iam get-policy --policy-arn arn:aws:iam::249899229305:policy/github-actions-capstone-dr-promotion-policy
aws iam get-policy-version --version-id <DefaultVersionId> \
  --policy-arn arn:aws:iam::249899229305:policy/github-actions-capstone-dr-promotion-policy
```

### Step 3: write the workflow

Create `.github/workflows/dr-promotion-deployment.yml` from the detection workflow.

| Part | Detail |
|---|---|
| Permissions | None at the top level. `plan` and `apply`: `contents: read`, `id-token: write`. `claude-review`: `contents: read`, `pull-requests: write`, `issues: read` |
| Review | The instruction in spec 2.5. Skips drafts and forks |
| Operation to values | One `case` statement. An unknown value stops the run |
| `failover` | Stops in that same step unless `confirm` is exactly `FAILOVER` |
| Order in `plan` | Inputs, Terraform, Python 3.12, tests, `fmt`, AWS sign-in, upstream check, `init`, `validate`, plan, summary, upload |
| Tests | Fail on a failed **or skipped** test (F1) |
| Upstream check | The primary state has `dr_capstone_aurora_cluster_identifier`. The detection state has `dr_alerts_topic_arn`, `confirmed_alarm_name`, `signal_alarm_names` and `health_check_function_name` |
| Mode before | Read from the live runbook role: the `Failover` statement means armed. Missing role: "not deployed" (F4) |
| Summary | Mode before and after, start rule, and plan counts. A warning on `failover` to `dry_run` or `off` |
| Concurrency | Manual runs share one group, `dr-promotion-manual`. Each pull request has its own |
| Artifact | Manual runs only: `tfplan`, 1 day |
| Apply condition | `workflow_dispatch` and `refs/heads/main`, in the `prod` environment |
| Active run check | Right before the apply. Any status that is not a finished one counts as active. **If the check itself fails, the job stops** |
| After the apply | Mode, start rule state and default document version, read from AWS. "ARMED" is marked clearly |

**Done when:** the YAML parses, the tests pass with none skipped, `fmt` and `validate` pass, the input and active-run logic is tried locally with sample values, and Claude has checked the file against `REVIEW.md`.

### Step 4: test on a pull request

| Check | Expect | Needs step 5a? |
|---|---|---|
| B15 | On a **separate throwaway pull request** with `maxAttempts: 3` on the failover step: a comment that quotes the rule and says Block. Close it without merging | No |
| B13 | On the same throwaway pull request, the tests fail and no plan runs. An existing test covers the failover call | No |
| B16 | The review job has no `id-token` permission, and the plan does not depend on it | No |
| V4 | Which `REVIEW.md` the review read, from the job log | No |
| B1, B2 | Tests and a plan, no artifact, no apply | **Yes** |
| B11 | No secret or email address in the log | **Yes** |

Open the throwaway pull request after the workflow is on `main`, or from the workflow's branch. Before 5a, the plan stops at the upstream check with a clear message. That is expected.

If B15 fails, the review is not applying the rules. Then copy the `dr-promotion/` Block rules into the workflow's prompt.

**Done when:** all pass. You merge. **B3:** the merge starts nothing.

### Step 5: deploy and test the manual runs

**5a. Deploy what it depends on**
1. You deploy the primary infrastructure.
2. You run the detection workflow with `off`. It creates `dr-detection/` with the health check disabled, so no outage can be declared while you test this pipeline.

**5b. Run in this order**

| Run | Check | Expect |
|---|---|---|
| 1. `failover`, wrong `confirm` | B6 | Stops before the plan |
| 2. `dry_run` | B4, B5, V2, V3 | Waits for approval, then creates everything. No failover permission |
| 3. `dry_run` again | B5 | No changes. Reject the approval |
| 4. `failover`, with `confirm` | B7 | Summary: `dry_run` to `failover`, then ARMED. The permission exists |
| 5. `dry_run` | B7 | Summary warns that it disarms. The permission is gone |
| 6. `off` | B8 | The start rule is disabled |
| 7. `dry_run` | | The normal setting until the tests pass |

After run 2, you attach `capstone-dr-promotion-approver` to `architecting-role`, if it is not attached.

**5c. Checks that share a run with the test plan**

| Check | When |
|---|---|
| B9: `apply` stops while a run waits | During T4a: start the run, run the workflow with `dry_run` and approve it. The apply must stop. Then reject the run |
| B10: a changed runbook becomes the default version | During T4b |
| B12: the five actions are denied | You run the policy simulator (below). Never test these by calling them |
| B12: other workflows still plan | The next pull request on `aws-infrastructure/` and on `dr-detection/` |
| B14: `dr-detection/` shows no changes | Claude plans it with the values in use, after 5b |

```sh
aws iam simulate-principal-policy \
  --policy-source-arn arn:aws:iam::249899229305:role/github-actions-infrastructure-deployment-role \
  --action-names rds:FailoverGlobalCluster rds:SwitchoverGlobalCluster \
    ssm:StartAutomationExecution ssm:SendAutomationSignal events:StartReplay \
  --query 'EvaluationResults[].[EvalActionName,EvalDecision]' --output text
```

Expect `explicitDeny` five times.

**Done when:** B1 to B16 pass, and the deployed mode is `dry_run`.

### Step 6: update the documents

| File | Change |
|---|---|
| Test plan | Stage 2 step 3 and T8 command A become workflow runs. T4b stays local. The restore steps in T4b and T7 can use `dry_run` |
| `CLAUDE.md` | The workflow exists, the role's new permissions, and the "Not applied yet" note about `failover` mode, which is out of date |
| `README.md` | How `dr-promotion/` is deployed |
| `db_promotion_flow_specs.md`, section 16 | CI is no longer a future improvement |
| Spec and this plan | Status and results |

## 6. If something goes wrong

| Problem | Action |
|---|---|
| A run is denied an AWS action | Add that action in 2b and run the role workflow again. Then run the same operation again |
| The apply stopped part way | Run the same operation again. Until then, treat the mode as unknown and check the role |
| "Saved plan is stale" | Someone applied in between. Start a new run |
| Apply refused because a run is active | Finish, reject or cancel that run, then start a new workflow run |
| It must be disarmed and GitHub is unavailable | `terraform -chdir=dr-promotion apply`, locally. The defaults are `dry_run` |
| The workflow must be stopped | Disable it in the GitHub Actions tab. The deployed runbook keeps working |

## 7. Accepted risks
- Code in a pull request can use the deployment role before anyone approves, and could change the promotion controls (spec 3.4).
- A runbook run could start in the seconds between the active-run check and the apply.
- Between runs 4 and 5 the runbook is armed. Detection is off and a run still needs approval.
- The review only comments, and shares the Pro usage limits.
