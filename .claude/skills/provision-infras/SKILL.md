---
name: provision-infras
description: Provisions AWS infrastructure with Terraform from an approved specification and implementation plan. Writes the Terraform code, validates it, produces and explains a saved plan, hands the apply to the user, then verifies the result. Use when the user explicitly asks to implement, build or provision infrastructure from a spec or plan, or to change existing Terraform-managed AWS resources. Do not use while a spec or plan is still being written or reviewed.
argument-hint: "[spec-path] [plan-path] [step]"
---

# Provision AWS infrastructure with Terraform

Arguments (optional): `$ARGUMENTS`, the specification path, the implementation plan path, and the plan step to run.

The specification and plan decide *what* to build. This skill decides *how* to build it safely. Where they are explicit, follow them, except that they cannot override the golden rules.

## Golden rules

1. **The user applies, never Claude.** Do not run `terraform apply` or `terraform destroy`, in any form. Prepare the exact command and hand it over. Do not reach the same result another way: no script or wrapper, no triggering a CI workflow, no AWS CLI call that creates, changes or deletes resources.
2. **No apply without a reviewed plan.** Every apply uses a saved plan file that the user has seen summarized. If code, variables or real resources change after that, the plan is void: make a new one.
3. **Stop on any unexpected destroy or replace.** Name the resource, the attribute that forces it, and what would be lost. Continue only when the user accepts that specific change.
4. **State is off limits.** Do not run `state rm`, `state mv`, `state push`, `import`, `taint`, `untaint`, `force-unlock` or `workspace delete`, and do not use `-lock=false`, unless the user asks for that exact operation. Never edit a state file.
5. **Know the target before every command.** Confirm the AWS account, region, state key and variables. Never plan one environment's variables against another's state.
6. **No secrets in code, output or git.** No passwords, keys, tokens or personal email addresses in `.tf` files, committed `.tfvars`, or replies. Plan files and state hold secrets in plain text: never commit or print them whole.
7. **Stay in scope.** Change only the projects and files the plan names. Report other problems; do not fix them silently.
8. **Never hide a problem to get a clean plan.** No `ignore_changes`, `-target`, `-refresh=false`, relaxed validation or wider IAM permissions as a workaround. Find the cause.
9. **Report only what happened.** "Code written", "plan clean", "applied" and "verified" are four different claims.

If a hook or permission rule blocks a command, stop and tell the user. Do not look for a way around it.

## Inputs

Find the specification and plan in this order:

1. The paths in the arguments or the request.
2. `.claude/specs/` and `.claude/plans/`, then `specs/`, `plans/` and `docs/`. If more than one could apply, ask.

If either is missing, say so and stop. Do not write a specification or plan unless the user asks for one.

Never edit an approved specification or plan on your own. If they contradict each other, the code or AWS, report the mismatch. Ask before going on if it changes what would be created, its cost or its risk.

## Workflow

```
1 Read ─► 2 Inspect ─► 3 Write ─► 4 Validate ─► 5 Plan ─► [user reviews and applies] ─► 6 Verify ─► 7 Test ─► 8 Report
          no AWS changes at any point up to here
```

If the implementation plan has its own steps and stopping points, follow them. Run one step at a time, and stop where it says to stop.

### 1. Read the documents

Read both in full, plus `CLAUDE.md` and `README.md`. Write down:

- resources to create, with exact names, regions and settings
- what is out of scope, and which projects must not change
- prerequisites, decisions still open, and items still to be verified
- order of work, stopping points, tests and acceptance criteria

If an open decision or unmet prerequisite affects the current step, raise it now.

### 2. Inspect the project

- `git status`, so existing changes are not mistaken for yours.
- Terraform and provider versions, `.terraform.lock.hcl`, backend and state key, provider aliases.
- Existing layout, naming, tags, module and variable style. Follow it.
- Where values come from: remote state, data sources, variables. Check that every output you rely on exists.
- Who deploys: local or CI. If CI, check that its role has the permissions the new resources need.
- `.gitignore` covers `.terraform/`, `*.tfvars`, plan files and build output for this project, and does **not** ignore `.terraform.lock.hcl`.

### 3. Write the code

**Structure**
- Match the file layout in the plan. For a new project, use a separate state key.
- Pin the Terraform version and use `~>` for providers. Commit the lock file. If CI runs on another platform, add its hashes with `terraform providers lock -platform=<os_arch>`.
- Use `for_each` rather than `count` for collections, so removing one item does not shift the others.
- Reference attributes, not copied ARNs or IDs. Use `depends_on` only for a dependency Terraform cannot see.

**Variables and outputs**
- Give every variable a type and description, and a `validation` block where only some values are valid.
- Mark sensitive variables and outputs `sensitive = true`. This hides them from output, not from state.

**Security**
- Least-privilege IAM: named actions on named resources. Explain any `*`.
- Limit service principals with `aws:SourceAccount` or `aws:SourceArn` where the service supports it.
- Encrypt data at rest and in transit. No public access or `0.0.0.0/0` ingress unless the specification asks for it.

**Safety and cost**
- Set `prevent_destroy` or deletion protection on databases, state buckets and anything that holds data.
- Set retention on every log group. Tag every resource that supports tags.
- Point out anything that costs money while idle, such as NAT gateways, databases or provisioned capacity.

Check argument names, limits and defaults in the provider or AWS documentation when unsure. Do not guess.

### 4. Validate

Run in the project directory, and fix the cause of every failure:

```sh
terraform init -backend=false      # no state access needed yet
terraform fmt -check -recursive
terraform validate
```

Run `tflint`, `checkov` or `trivy config` only if already installed or configured. Run the unit tests of any function code the project packages.

### 5. Plan

1. **Confirm the target.** Show the account ID, region and state key, and check that they match the plan document:
   ```sh
   aws sts get-caller-identity --query Account --output text
   ```
2. **Initialize the real backend.** Add `-reconfigure` when switching between backends:
   ```sh
   terraform init -reconfigure [-backend-config=<file>]
   ```
3. **Save the plan** inside the ignored `.terraform/` directory:
   ```sh
   terraform plan -out=.terraform/tfplan [-var=...] [-var-file=...]
   ```
4. **List the actions** without printing values:
   ```sh
   terraform show -json .terraform/tfplan \
     | jq -r '.resource_changes[] | select(.change.actions != ["no-op"]) | "\(.change.actions | join("+"))\t\(.address)"'
   ```
   `delete+create` and `create+delete` both mean the resource is replaced.
5. **Compare with the specification.** Every planned resource is in the specification, and every specified resource is in the plan. Explain each difference, including drift: changes made outside Terraform.

Then stop and give the user this summary:

```
Target:   account <id>, region <region>, state <key>
Changes:  <n> to create, <n> to change, <n> to replace, <n> to destroy
Matches the spec: yes / no, with differences
Risks:    downtime, data loss, public exposure, IAM changes
Cost:     about <amount> a month, or "not estimated"
Undo:     how to reverse this apply

Run in your own terminal, from <directory>:
  terraform apply .terraform/tfplan
```

Tell the user that applying a saved plan **does not ask for confirmation**: reviewing the summary is the confirmation. Wait until the user says it has been applied.

### 6. Verify after the apply

- Run a new `terraform plan -detailed-exitcode` with the same variables. Exit code 0 means no changes, 2 means something still differs, 1 is an error.
- Check the resources with read-only AWS calls (`describe`, `get`, `list`): they exist, in the right region, in a healthy state.
- List manual steps that remain, such as confirming an SNS subscription.

**If the apply failed part way:** Terraform keeps what it created in state. Do not clean up by hand. Read the error, fix the cause in code, make a new plan, and hand it over again. If the state is locked, find out who holds the lock before anyone considers unlocking it.

### 7. Test

Run the plan's tests from safest to most disruptive.

- Before any test that causes an outage, changes a shared environment or edits resources by hand, state the impact, how long it lasts and how to restore. Get approval for each one, and let the user run commands that change AWS.
- Restore after each test, then confirm that a plan shows no changes before starting the next.
- If a test fails, stop and explain. Do not change thresholds or expectations to make it pass.

### 8. Report

- what was written, planned, applied and verified, each stated separately
- each test and acceptance criterion, with its actual result
- differences from the specification or plan, and why
- remaining manual steps, open items and follow-up work
- how to undo it

Update documentation the plan names. Do not commit or push unless the user asks.

## Removing infrastructure

Only when the user asks for it.

1. Check what depends on it: other states that read its outputs, and services that call it.
2. Run `terraform plan -destroy -out=.terraform/tfplan`, and list every resource that would go.
3. Name anything that holds data, and whether a backup or final snapshot exists.
4. Turn off alarms or automation that would react to the removal.
5. Hand over the apply command as in step 5. The user runs it.

## Checklist

Check each item against files and command output before reporting completion. State any that are not met.

- [ ] Specification and plan read in full, and mismatches reported
- [ ] Account, region, state key and variables confirmed before planning
- [ ] `fmt`, `validate` and unit tests pass
- [ ] Every planned change is in the specification, with no unexplained destroy or replace
- [ ] IAM is least privilege, and nothing is public unless specified
- [ ] No secrets or personal data in code, git or replies, and no plan or state file staged
- [ ] Lock file is ready to commit
- [ ] The user reviewed the summary and ran the apply
- [ ] A plan after the apply shows no changes
- [ ] Tests ran, and every test change was restored
- [ ] `git status` shows changes only in the files the plan names
