# Code review rules

These rules come from how this repository can break. `CLAUDE.md` explains the architecture behind them.

- **Block:** do not merge until it is fixed.
- **Warn:** fix it, or explain why not.

## Block

| Rule                                                                                                                                                      | Why                                                                                          |
|-----------------------------------------------------------------------------------------------------------------------------------------------------------|----------------------------------------------------------------------------------------------|
| No secret values in Terraform code, state, outputs or logs                                                                                                | `secrets-infrastructure/` creates empty secrets by design. Values are added separately       |
| A merge to `main` must be safe to apply to Singapore                                                                                                      | A push that changes `aws-infrastructure/` applies the primary                                |
| A new input that differs by region is set in **both** branches of `locals.share_resources`                                                                | A pull request plans only Singapore, so a missing Tokyo value can stay hidden until recovery |
| A resource that must exist only once has `count = !var.enabled_dr ? 1 : 0`                                                                                | The same code is applied once per region                                                     |
| `promotion_mode` defaults to `dry_run`, and the failover permission exists only in `failover` mode                                                        | IAM is what stops an unwanted failover                                                       |
| Nothing removes the human approval, or the recheck after it                                                                                               | Promoting on a false alarm causes a real outage                                              |
| The recovery path gets no new runtime dependency on Singapore                                                                                             | Recovery is needed when Singapore may be unavailable                                         |

### `dr-detection/` and its workflow

| Rule | Why |
|---|---|
| Only a successful check counts as healthy: HTTP 200 with `"status":"UP"`. An error, timeout or unexpected reply is recorded as unhealthy | A false "healthy" hides a real outage |
| The names `capstone-dr-primary-db-outage-confirmed` and `Automation-capstone-dr-alerts` do not change without the matching `dr-promotion/` change | The runbook is started by the alarm and sends its approval requests to the topic |
| A change that weakens detection (alarm periods, threshold, missing-data handling, schedule or alarm actions) needs a written justification | Detection can stop working while everything still looks green |
| `drill_level` stays `none` by default, and no committed value or automatic run turns a drill on | A drill hides real outages while it runs |
| Singapore is only read. No resource is created with the `aws.primary` provider | Detection must keep working when Singapore does not |
| No email address in code, plan output, logs or artifacts | The repository is public |

### `dr-promotion/` and its workflow

| Rule | Why |
|---|---|
| The five stop rules stay, both before and after approval. If the global cluster or the CONFIRMED alarm can't be read, the run stops | Promoting on unknown state can cause a real outage |
| A dry run never becomes a failover. A drill forces `dry_run`, and the recheck uses the mode the approver was shown | The approver agreed to one specific action |
| Failover is requested once (`maxAttempts: 1`), for the Tokyo cluster ARN, with `AllowDataLoss: true` | A timed-out call may already have been accepted. Without the flag, it is a switchover, which needs a healthy Singapore |
| The approvers, target cluster, SNS topic and runbook role are set by Terraform, never by run parameters | Whoever starts a run must not choose who approves it or what it moves |
| The runbook role can change only two things: fail over (in `failover` mode) and publish to the alert topic. The trigger role can start only this runbook | These roles can move the database |
| Every ending sends a notification, and evidence that can't be read is shown as unknown, never as healthy | A silent or misleading run costs time in an outage |
| The workflow only deploys. It never starts, approves or signals a run, replays events, or moves the database | Those decisions belong to a person |
| The workflow applies only a saved plan, from a manual run on `main`, after `prod` approval, and never while a run is active. `failover` also needs the typed confirmation | A merge or a mistaken click must not arm the runbook |
| The review job has no `id-token` permission | It reads untrusted text, and the deployment role accepts pull request runs |
| No email address in code, plan output, logs or artifacts | The repository is public |

## Warn

| Rule                                                                                  | Why                                                                                |
|---------------------------------------------------------------------------------------|------------------------------------------------------------------------------------|
| IAM policies name their actions and resources. Explain any `*`                        | Some of these roles can move data                                                  |
| A new public port or `0.0.0.0/0` needs a reason                                       | Public access should be a decision, not a default                                  |
| Terraform must not reset a value that autoscaling manages                             | `bff-client` ignores changes to `desired_count`, but `driver-service` does not yet |
| A change to runbook or Lambda logic comes with unit tests, including the failure case | A failed read must never count as healthy                                          |
| Image tags are specific, never `latest`                                               | A rollback needs a known version                                                   |
| A change in behavior updates the specification, test plan or `CLAUDE.md`              | Stale documents mislead the next reviewer, and an operator during an incident      |

### `dr-promotion/` and its workflow

| Rule | Why |
|---|---|
| A change to `approver_arns` or the approval timeout explains why | It changes who decides, or how long they have |
| A test that protects a Block rule is not removed or loosened without a reason | The tests are the only automatic check on the runbook |
| The job summary shows the mode before and after, and warns on `failover` to `dry_run` | A routine deployment can disarm the runbook unnoticed |

## Do not comment on

- Formatting. `terraform fmt -check` covers it in CI.
- Choices already recorded as accepted, such as one NAT gateway per region, unless the change makes them worse.
