# Spec: GitHub Actions workflow for dr-detection

| | |
|---|---|
| Status | **v1.2.** The review credential changed (D7). Planning started 2026-12-30: `.claude/plans/dr_detection_pipeline_plan.md`. Implementation status is in the plan |
| Date | 2026-12-30 |
| Scope | Plan and apply `dr-detection/` from GitHub, including drills |
| Workflow | `.github/workflows/dr-detection-deployment.yml` |
| Repositories changed | `capstone-infrastructure`, `github-actions-infrastructure`, `github-bootstrap-role` |

## 1. Decisions

| # | Question | Decision (reviewer, 2026-12-30) |
|---|---|---|
| D1 | Which IAM role? | Reuse `github-actions-infrastructure-deployment-role` and add the missing permissions |
| D2 | How is the alert email kept private? | The email subscription is managed outside Terraform |
| D3 | Where do drills run? | From this workflow |
| D4 | Does `dr-promotion/` share the workflow? | No. It gets its own pipeline, with its own spec |
| D5 | Is there an automated code review? | Yes. Claude's `code-review` plugin reviews pull requests against the checklist that `CLAUDE.md` points to (`REVIEW.md`) |
| D6 | Where does the review live? | Inside this workflow, not in a separate one |
| D7 | Which Claude credential does the review use? | `CLAUDE_CODE_OAUTH_TOKEN`, from the reviewer's Claude Pro subscription. It replaces `ANTHROPIC_API_KEY` |

**Why D7:** the first review run failed because the API account had too little credit. A Pro subscription does not cover API calls.

**Why D2:** the repository is public. A saved plan holds sensitive values in readable form, and the plan is uploaded between jobs.

## 2. Workflow

### 2.1 Triggers

| Trigger | What happens |
|---|---|
| Pull request that changes `dr-detection/**` or this workflow | Claude review, checks and plan. Nothing is applied |
| Manual run (`workflow_dispatch`) | Plan, approval, then apply |
| Push to `main` | **Nothing.** A merge must not change detection |

### 2.2 Input

One required choice, `operation`. A single choice avoids contradictory combinations, such as a drill with detection off.

| `operation` | `detection_enabled` | `drill_level` | Applies? | Use |
|---|---|---|---|---|
| `monitor` (default) | `true` | `none` | Yes | Turn detection on, deploy a code change, or **end a drill** |
| `drill` | `true` | `confirmed` | Yes | Start a drill |
| `off` | `false` | `none` | Yes | Before maintenance or a primary destroy |

Both values are always passed to Terraform, so the defaults in `variables.tf` are never used by the workflow. A pull request plans with the `monitor` values and applies nothing, so it is the preview. A manual run has no plan-only choice: to preview one, read the plan summary and reject the approval.

### 2.3 Jobs

**`plan`** (every trigger)
1. Set up Node 22 and run `node --test` in `dr-detection/function/primary-health-check/`.
2. `terraform fmt -check`, `terraform init`, `terraform validate`.
3. `terraform plan -out=tfplan` with the two values from 2.2.
4. Write to the job summary: the operation, both values, and the plan's add, change and destroy counts.
5. If applying: upload `tfplan` and `dr-detection/.build/primary-health-check.zip`, kept for 1 day.

**`apply`** (manual run)
1. Runs only when the ref is `refs/heads/main`.
2. Uses the `prod` environment, which already requires a reviewer.
3. Downloads the artifact and applies the saved plan.
4. Writes to the job summary: the health check state (`ENABLED` or `DISABLED`) and the drill level. A drill is marked clearly, with how to end it.

### 2.4 Rules
- **The artifact must include the hidden folder.** `.build/` is skipped by `upload-artifact` unless `include-hidden-files: true` is set. A saved plan does not rebuild the zip.
- **One manual run at a time:** a `concurrency` group, with `cancel-in-progress: false`. Pull requests use their own group, so they cannot hold up a drill.
- **The `main` check is in the job** (`if:`). A `branches` line under `workflow_dispatch` does not restrict it.
- **AWS needs no stored secret,** because it uses OIDC. The review job needs one Claude credential (2.5).

### 2.5 Claude code review

A separate job, `claude-review`, on **pull requests only**. It runs beside `plan`.

```yaml
claude-review:
  if: github.event_name == 'pull_request' && github.event.pull_request.draft == false
  runs-on: ubuntu-latest
  permissions:
    contents: read
    pull-requests: write   # to post comments
    issues: read
    # No id-token: write. See the first rule below.
  steps:
    - uses: actions/checkout@v5
      with:
        fetch-depth: 1
    - uses: anthropics/claude-code-action@v1
      with:
        claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
        github_token: ${{ secrets.GITHUB_TOKEN }}
        plugin_marketplaces: "https://github.com/anthropics/claude-plugins-official.git"
        plugins: "code-review@claude-plugins-official"
        prompt: "/code-review:code-review --comment ${{ github.repository }}/pull/${{ github.event.pull_request.number }}"
        claude_args: >-
          --allowedTools "mcp__github_inline_comment__create_inline_comment"
          --append-system-prompt "Also check every change against REVIEW.md. Label each finding Block or Warn."
```

**Rules**
- **The job gets no AWS access.** The deployment role accepts pull request runs, so a job with `id-token: write` could request its credentials. This job reads untrusted text (the diff), so it must not have that permission, and it has no AWS step. The action's default sign-in needs `id-token: write`, so `github_token` is passed instead.
- **Open findings block the merge (reviewer, 2027-01-02).** `main` requires resolved conversations, so every inline finding, Block or Warn, must be resolved first. A person resolves it, after a fix or by accepting the risk. The review job itself still passes, and does not stop the plan.
- **One new secret:** `CLAUDE_CODE_OAUTH_TOKEN`, made with `claude setup-token` while signed in to the Pro account (D7). `ANTHROPIC_API_KEY` is not used.
- **Reviews count against the Pro usage limits.** A review can fail when a limit is reached. A failed review leaves no findings, so it does not block the merge. Check that the review ran before merging.
- **The token expires.** Make a new one and update the secret when the review starts failing to sign in.
- **Fork pull requests are not reviewed.** GitHub withholds secrets from them.
- **`REVIEW.md` must be committed.** It is not yet.

**Checked in the action and plugin source, 2026-12-30**
- With `github_token` set, the action does not request an OIDC token, so `id-token: write` is not needed.
- **The plugin checks only `CLAUDE.md`.** So `CLAUDE.md` must state that the `REVIEW.md` rules are part of it. The system prompt above is a second reminder. Check A10 proves whether it works.
- The action reads `CLAUDE.md` from the base branch, so the rules must be on `main` first.
- The plugin stops if Claude has already commented on the pull request. Expect one review per pull request, not one per push.
- The action uses the `@v1` tag, not a commit SHA (reviewer, 2026-12-31). New releases are picked up automatically.

**Scope (decision D6):** the review is part of this workflow, so it runs only on pull requests that change `dr-detection/**` or this workflow file. It reviews the whole diff of such a pull request, including other folders. A pull request that changes only other folders is **not reviewed**.

**Switching detection replaces the CONFIRMED alarm.** A change of `actions_enabled` forces a new composite alarm with the same name, so a plan for `off`, or for `monitor` after `off`, shows one add and one destroy. This is expected. A drill does not cause it.

## 3. Drills

| Step | Action | Then |
|---|---|---|
| 1 | Run `drill` and approve | After 5 to 6 minutes CONFIRMED goes to ALARM, and the runbook starts as a **dry run** |
| 2 | Approve or reject the runbook run, as in the test plan | |
| 3 | Run `monitor` and approve | The health check reports real results again |

**Things to know**
- **Every start and end of a drill needs a `prod` approval.** Plan for a few extra minutes, especially in test T6, where the drill must end while the runbook waits.
- **A run that waits for approval blocks the next one.** Approve or cancel the `drill` run before you start `monitor`.
- **A forgotten drill stays on** until `monitor` or `off` runs.
- **If GitHub is unavailable,** the local commands still work and are the fallback for ending a drill.

The test plan's commands A (drill on) and D (drill off) must be updated to these operations.

## 4. Change to dr-detection: the email subscription (D2)

1. Remove `aws_sns_topic_subscription.dr_alerts_email`, its local and the `alert_email_endpoints` variable.
2. Add a `removed` block, so Terraform stops tracking the subscription **without deleting it**:

```hcl
removed {
  from = aws_sns_topic_subscription.dr_alerts_email

  lifecycle {
    destroy = false
  }
}
```

3. **Checked 2026-12-30: the state has no subscription resource, so there is nothing to forget today.** If a plan ever lists it, the user applies this once, locally, before the first workflow run. A plan made before this step still holds the email, because it includes the previous state.
4. Check that the plan says the subscription is **forgotten, not destroyed**, and that a test alarm still sends an email.

**For a new environment:** subscribe by hand, then confirm the email from AWS.

```sh
aws sns subscribe --region ap-northeast-1 --protocol email \
  --topic-arn <Automation-capstone-dr-alerts ARN> --notification-endpoint <address>
```

**Cost of this choice:** the subscription is no longer created or checked by Terraform. If the topic is recreated, it must be added again.

## 5. IAM changes (D1)

### 5.1 Why the workflow cannot run today
The role cannot read or write `dr-detection/terraform.tfstate`, and has no permissions for Scheduler, EventBridge, alarms or SNS. Its Lambda, IAM and log permissions name other resources.

### 5.2 New policy: `github-actions-capstone-dr-detection-policy`
In `github-actions-infrastructure/modules/infras-role/`, attached to the role. It becomes the 8th attached policy (the default limit is 10).

| Area | Access needed | Limit to |
|---|---|---|
| State | Get and put the state; get, put and delete the lock | `dr-detection/terraform.tfstate` and `.tflock` |
| Lambda | Create, read, update, delete, tag | Function `capstone-dr-primary-health-check` |
| IAM | Manage roles and inline policies, pass role | Roles `capstone-dr-health-check-lambda` and `capstone-dr-health-check-scheduler` |
| Scheduler | Create, read, update, delete | Schedule `capstone-dr-primary-health-check` |
| CloudWatch | Put, describe, delete and tag alarms | Alarms `capstone-dr-*` |
| EventBridge | Archive, rule, targets, read the default bus | `capstone-dr-*` |
| Logs | Log groups, retention, tags, resource policy | The two `capstone-dr` log groups. The resource policy needs `*` |
| SNS | Topic, attributes, policy, tags. **Not delete:** it would lose the subscription | Topic `Automation-capstone-dr-alerts` |

`iam:PassRole` is limited to `lambda.amazonaws.com` and `scheduler.amazonaws.com` with `iam:PassedToService`. The exact action list is settled during implementation from the access-denied errors, and each addition is reviewed against `REVIEW.md`.

### 5.3 Bootstrap role
`github-bootstrap-role` lists by name the policies that may be created. Add the new policy's ARN there, and apply it locally. Without this, the role workflow is denied.

**Order:** the review rules on `main`, the bootstrap role, then the deployment role, then the email change (section 4), then the workflow.

### 5.4 Effect on other workflows
The role also accepts pull requests from this repository, so the new permissions are available to pull request runs too. This is accepted with D1.

**Accepted risk: the `plan` job (reviewer, 2026-12-30).** It runs on pull requests with `id-token: write`, and it executes their content (`node --test`, `terraform plan`). Code in a pull request can therefore use the deployment role before anyone approves anything.
- **What limits it:** pull requests from forks are skipped, so only someone who can push to this repository can trigger it.
- **What would close it:** a read-only role for pull request plans, and a deployment role that refuses pull request runs. Both are out of scope (section 8).

## 6. Prerequisites
- The primary infrastructure is deployed. `dr-detection` reads `capstone_alb_dns` from its state.
- Run `off` **before** you destroy the primary. Afterwards the plan cannot read the ALB name, so the workflow cannot turn detection off.

## 7. Acceptance

| # | Check |
|---|---|
| A1 | A pull request shows a plan, uploads nothing and changes nothing |
| A2 | A pull request never starts the apply job |
| A3 | The apply job waits for a reviewer |
| A4 | After `monitor`, the schedule is enabled and a second `monitor` run plans no changes |
| A5 | `drill` raises CONFIRMED, and the runbook starts as a dry run |
| A6 | `monitor` ends the drill, and CONFIRMED returns to OK |
| A7 | `off` disables the schedule |
| A8 | The email subscription still works after all of the above |
| A9 | The plan output, logs and artifact contain no email address |
| A10 | A test pull request that breaks a `REVIEW.md` rule gets a comment that names the problem |
| A11 | The review job cannot assume the AWS role |
| A12 | A manual run has no review job, and a failed review does not stop the plan |

## 8. Out of scope
- A pipeline for `dr-promotion/` (D4)
- A destroy workflow for `dr-detection/`
- A read-only role for pull request plans
- Changes to the existing workflows

## 9. Documents to update when implemented
- `.claude/plans/db_promotion_test_plan.md`: the drill commands, and "Applying `dr-detection/` turns the health check on"
- `CLAUDE.md`: the statement that the first apply is local and the role has no permissions for `dr-detection/`
- `README.md`: the applied-by table and the onboarding steps
