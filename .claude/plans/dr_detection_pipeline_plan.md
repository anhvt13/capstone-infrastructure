# Implementation plan: GitHub Actions workflow for dr-detection

| | |
|---|---|
| Status | **Approved 2026-12-30.** Step 1: committed (`3167046`), waiting for review and merge. Step 2: done. Step 3: code written, not committed. Step 4: committed (`47ec6c4`). Step 5: started; the first review run failed for lack of API credit, so the credential changed (spec D7). Steps 6 and 7 not started |
| Date | 2026-12-30 |
| Implements | `.claude/specs/dr_detection_pipeline_spec.md`, v1.2 |

## 1. Goal

One workflow that reviews and plans `dr-detection/` on a pull request, and applies it from GitHub only after your approval. It also starts and ends drills.

```
Pull request ─┬─► claude-review   (comments only, no AWS access)
              └─► plan            (nothing is uploaded or applied)

Manual run ─────► plan ──► your approval (prod) ──► apply
                  operation: monitor | drill | off
```

## 2. Found while planning

| # | Finding | What the plan does |
|---|---|---|
| F1 | The review plugin checks only `CLAUDE.md`. It never mentions `REVIEW.md`, and its reviewers must quote a rule from `CLAUDE.md` | `CLAUDE.md` states that the `REVIEW.md` rules are part of it (step 1) |
| F2 | The action uses the `CLAUDE.md` from the **base branch**, not from the pull request | Step 1 is merged to `main` **before** the workflow's own pull request |
| F3 | With `github_token` set, the action does not request an OIDC token | `id-token: write` is not needed. Confirmed in the action's source |
| F4 | The plugin stops if Claude has already commented on the pull request | Expect **one review per pull request**. Later pushes may not be reviewed |
| F5 | A manual run is only possible once the workflow file is on `main` | Pull request tests come first, then the merge, then the manual tests |
| F6 | Deleting the SNS topic would lose your email subscription and break the runbook's approval emails | The role does not get `sns:DeleteTopic` |

## 3. Who does what

| | Claude | You |
|---|---|---|
| Write code, run unit tests, `fmt`, `validate` | ✅ | |
| Check AWS with the `readonly` profile | ✅ | |
| Every `terraform apply` | Blocked | ✅ |
| Commit, push, open and merge pull requests | Only when you ask. Never merges | ✅ |
| Create the GitHub secret, run the workflow, approve `prod` | | ✅ |

## 4. Prerequisites

| # | Check | Needed from |
|---|---|---|
| P1 | The primary infrastructure is deployed. It was not on 2026-12-28 | Step 3 |
| P2 | `prod` requires a reviewer | ✅ Checked 2026-12-30 |
| P3 | `dr-promotion/` is applied in `dry_run` (test plan, Stage 2 steps 3 and 4) | Before the first `monitor` or `drill` in step 6 |
| P4 | A Claude Pro subscription, and a token from `claude setup-token` | Step 5 |

Steps 1, 2 and 4 do not need P1, so they can start now.

## 5. Steps

### Step 1: put the review rules on main

| Repository | Change |
|---|---|
| `capstone-infrastructure` | `CLAUDE.md`: the "Code review" section says that every rule in `REVIEW.md` counts as a `CLAUDE.md` rule |
| | Commit `CLAUDE.md`, `REVIEW.md`, and this spec and plan |

You merge it to `main`. These files are outside `aws-infrastructure/`, so the merge deploys nothing.

**Done when:** `main` contains `REVIEW.md` and the new `CLAUDE.md` text.

### Step 2: IAM permissions

**2a. `github-bootstrap-role`:** add `policy/github-actions-capstone-dr-detection-policy` to the `ManageRolePolicy` resources in `github-actions-bootstrap-role.tf`. You apply it locally, from the folder that holds its state.

**2b. `github-actions-infrastructure`:** add `modules/infras-role/github-actions-dr-detection-policy.tf` and attach the policy in `github-actions-infras-deployment-role.tf`.

| Statement | Actions | Resource |
|---|---|---|
| State | `s3:GetObject`, `PutObject` | `dr-detection/terraform.tfstate` |
| Lock | `s3:GetObject`, `PutObject`, `DeleteObject` | `dr-detection/terraform.tfstate.tflock` |
| Lambda | `CreateFunction`, `GetFunction`, `GetFunctionConfiguration`, `GetFunctionCodeSigningConfig`, `ListVersionsByFunction`, `UpdateFunctionCode`, `UpdateFunctionConfiguration`, `DeleteFunction`, `ListTags`, `TagResource`, `UntagResource` | Function `capstone-dr-primary-health-check` |
| Roles | `CreateRole`, `GetRole`, `UpdateRole`, `UpdateAssumeRolePolicy`, `DeleteRole`, `PutRolePolicy`, `GetRolePolicy`, `DeleteRolePolicy`, `ListRolePolicies`, `ListAttachedRolePolicies`, `ListInstanceProfilesForRole`, `TagRole`, `UntagRole` | The two `capstone-dr-health-check-*` roles, by full name |
| Pass role | `iam:PassRole`, only to `lambda.amazonaws.com` and `scheduler.amazonaws.com` | The same two roles |
| Scheduler | `CreateSchedule`, `GetSchedule`, `UpdateSchedule`, `DeleteSchedule` | `schedule/default/capstone-dr-primary-health-check` |
| Alarms | `PutMetricAlarm`, `DeleteAlarms`, `ListTagsForResource`, `TagResource`, `UntagResource` | `alarm:capstone-dr-*` |
| Composite alarm | `PutCompositeAlarm` | `*`, because AWS allows no narrower scope. The role can therefore create or overwrite any composite alarm in the account |
| Alarm reads | `DescribeAlarms` | `*`, because composite alarms need it |
| Event rule | `PutRule`, `DescribeRule`, `DeleteRule`, `PutTargets`, `RemoveTargets`, `ListTargetsByRule`, `ListTagsForResource`, `TagResource`, `UntagResource` | `rule/capstone-dr-detection-audit` |
| Archive and bus | `CreateArchive`, `DescribeArchive`, `UpdateArchive`, `DeleteArchive`, `DescribeEventBus` | `archive/capstone-dr-detection-archive`, `event-bus/default` |
| Log groups | `CreateLogGroup`, `DeleteLogGroup`, `PutRetentionPolicy`, `DeleteRetentionPolicy`, `ListTagsForResource`, `TagResource`, `UntagResource` | The two log groups |
| Log policy | `PutResourcePolicy`, `DescribeResourcePolicies`, `DeleteResourcePolicy` | `*`, because it is an account-level setting |
| SNS | `CreateTopic`, `GetTopicAttributes`, `SetTopicAttributes`, `ListTagsForResource`, `TagResource`, `UntagResource` | `Automation-capstone-dr-alerts` |

All regional resources are in `ap-northeast-1`. This list comes from reading the code. If a run is denied an action, we add only that action.

**Found in a run, 2026-12-30:** `PutCompositeAlarm` was denied while limited to the alarm ARNs. The run had already deleted the CONFIRMED alarm, so it was missing until a run could create it again. The action now has its own statement on `*`.

You merge 2b, then run the "Infrastructure Deployment Role Initialize" workflow. **It applies right after its `prod` approval, without waiting for you to read the plan,** so review the code before you approve.

**Done when:** the role has 8 attached policies, and Claude has compared the live policy with the code.

### Step 3: move the email subscription out of Terraform

| File | Change |
|---|---|
| `dr-detection/notifications.tf` | Remove the subscription and its local. Add the `removed` block with `destroy = false` |
| `dr-detection/variables.tf` | Remove `alert_email_endpoints` |

**Checked 2026-12-30: this apply is not needed.** The state has no subscription resource, and the subscription is confirmed in AWS. The `removed` block is kept in case another copy of the state still has it. If a plan ever lists the subscription, run this **locally, before any workflow run**:

```sh
terraform -chdir=dr-detection plan  -var="detection_enabled=false" -out=email.tfplan
terraform -chdir=dr-detection apply email.tfplan
rm dr-detection/email.tfplan
```

**Stop if** the plan says the subscription will be **destroyed**. It must say that it will no longer be managed by Terraform.

Do not share or commit `email.tfplan`: this one still contains your address.

**Done when:** the subscription is confirmed in AWS and the state does not list it. ✅ Both hold.

### Step 4: write the workflow

Create `.github/workflows/dr-detection-deployment.yml`, as in spec section 2.

| Part | Detail |
|---|---|
| Permissions | None at the top level. `plan` and `apply`: `contents: read`, `id-token: write`. `claude-review`: `contents: read`, `pull-requests: write` |
| Operation to values | One `case` statement in `plan`. An unknown value stops the run |
| Pull request plan | Uses `-lock=false`, so an open pull request never blocks an apply |
| Missing primary | Checked before the plan, with a clear message |
| Concurrency | Manual runs share one group. Each pull request has its own, so it cannot hold up a drill |
| Artifact | Manual runs only. Contains `tfplan` and `.build/`, with `include-hidden-files: true` |
| Apply condition | `workflow_dispatch` and `refs/heads/main` |
| Input safety | Inputs reach the shell through `env:`, never directly inside a script |
| Review action | The `@v1` tag, so new releases are picked up automatically (changed 2026-12-31) |

**Done when:** the YAML parses, unit tests, `fmt` and `validate` pass, and Claude has checked the file against `REVIEW.md`.

### Step 5: test on a pull request

1. You run `claude setup-token` and add the result as the repository secret `CLAUDE_CODE_OAUTH_TOKEN`.
2. You open the pull request with steps 3 and 4.

| Check | Expect |
|---|---|
| A1 | A plan, no artifact, no apply |
| A9 | No email address in the log |
| A10 | On a **separate throwaway pull request** that sets `drill_level` to `confirmed` by default: a comment that names the rule. Close it without merging |
| A11 | The review job has no `id-token` permission, shown under "Set up job" in its log |
| A12 | The plan finishes even if the review fails |

If A10 fails, the plugin is not applying `REVIEW.md`. Then copy the Block rules into `CLAUDE.md`, or replace the plugin prompt with our own.

**Done when:** all five pass. You merge.

### Step 6: test the manual runs

Do them in this order. `off` goes first: the schedule is already disabled.

**Expect "add 1, destroy 1" when detection is switched on or off.** Changing `actions_enabled` replaces the CONFIRMED composite alarm, under the same name. This includes the first `off`, because the alarm's actions are still enabled today. A drill does not replace it.

| Run | Check | Expect |
|---|---|---|
| 1. `off` | A3, A7 | Waits for approval. The schedule stays disabled |
| 2. `monitor` (needs P3) | A4 | The schedule is enabled. A second `monitor` run plans no changes (reject its approval) |
| 3. `drill` | A5 | CONFIRMED after 5 to 6 minutes, and the runbook starts as a dry run |
| 4. `monitor` | A6, A8 | A check succeeds, CONFIRMED goes to OK, and you received the emails |

Runs 3 and 4 are the same drill as test T3, so do them together and record both.

### Step 7: update the documents

| File | Change |
|---|---|
| Test plan | Drill commands A and D become workflow runs. Stage 2 step 5 becomes `monitor` |
| `CLAUDE.md` | The workflow exists, and the role has permissions for `dr-detection/` |
| `README.md` | How `dr-detection/` is deployed, and how to subscribe the email |
| Spec and this plan | Status and results |

## 6. If something goes wrong

| Problem | Action |
|---|---|
| A drill cannot be ended from GitHub | `terraform -chdir=dr-detection apply`, locally. This turns detection on and the drill off |
| A run is denied an AWS action | Add that action in step 2b and run the role workflow again. If the apply stopped part way, run the same operation again |
| "Saved plan is stale" | Someone applied in between. Start a new run |
| The subscription was deleted | Subscribe again (spec section 4) and confirm the email |
| The workflow must be stopped | Disable it in the GitHub Actions tab. Detection keeps running |

## 7. Accepted risks
- Pull request runs can use the new permissions, because they share the role (spec 5.4).
- The `plan` job executes pull request content with `id-token: write`, so that code can use the deployment role without approval. Forks are skipped (spec 5.4).
- Plans in a public repository show resource names and the ALB address in the log.
- Pull requests that do not touch `dr-detection/` are not reviewed (D6).
- Reviews share the Pro usage limits, so heavy local use can make a review fail (D7).
