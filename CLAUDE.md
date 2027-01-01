# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

Terraform + GitHub Actions infrastructure for the Capstone Spring Boot microservices platform on AWS (ECS Fargate, ALB, CloudFront, Aurora PostgreSQL Global Database, RDS Proxy, ElastiCache Valkey, Cognito). Primary region is **ap-southeast-1 (Singapore)**, DR region is **ap-northeast-1 (Tokyo)**, using a Pilot Light DR strategy. Application code lives in separate repos (`capstone-bff-client`, `capstone-driver-service`); this repo only references their ECR images. `README.md` holds the architecture decisions and the onboarding order.

## Three independent Terraform projects

Each one has its own S3 state in bucket `capstone-terraform-state-249899229305-ap-southeast-1-an` (S3-native locking via `use_lockfile`). They must be applied in this order:

1. `legacy-network/` (state key `legacy-network/terraform.tfstate`): VPCs, subnets (public/private/db) and the DB security group for **both** regions in one state, through the `primary/` and `dr/` submodules and the `aws.primary`/`aws.dr` providers. Outputs use a `dr_` prefix for the Tokyo copies.
2. `secrets-infrastructure/` (state key `secrets/terraform.tfstate`): creates only the empty Secrets Manager secrets (driver/BFF mTLS keystores, BFF OAuth2, blue/green validator, Aurora credentials). Values are pushed later by the `bootstrap-secrets.yml` workflow from GitHub secrets. Do not put secret values in Terraform.
3. `aws-infrastructure/`: the application platform. It reads the two states above through `terraform_remote_state` in `data.tf`.

## aws-infrastructure: one codebase, two regional states

The same root module is applied twice. The `enabled_dr` variable selects the mode, and a partial backend file selects the state key:

| Region | `-backend-config` | state key | `enabled_dr` |
|---|---|---|---|
| ap-southeast-1 | `backend-primary.hcl` | `infras/primary/terraform.tfstate` | `false` |
| ap-northeast-1 | `backend-dr.hcl` | `infras/dr/terraform.tfstate` | `true` |

How the two modes fit together (read `main.tf` `locals.share_resources` first):
- **Global or create-once modules** have `count = !var.enabled_dr ? 1 : 0` and exist only in the primary state: `database` (the Aurora Global cluster **plus** the Tokyo secondary cluster, through the `aws.dr_site` provider), `share` (IAM roles, the S3 schema bucket, and the Lambda@Edge role through `aws.us_east_1`) and `edge_authenticate_function` (Lambda@Edge in us-east-1).
- `locals.share_resources` is a ternary. In primary mode it takes IDs and ARNs from those local modules through `one(module.x[*].attr)`. In DR mode it reads them from the **primary infrastructure's remote state** (`data.terraform_remote_state.primary_infrastructure[0]`) and takes the network IDs from the `dr_*` outputs of legacy-network. **So the primary must be applied before the DR.** A new module input that differs by region should be added to both branches of this local.
- The root `outputs.tf` exists mostly to feed the DR run. Most outputs are lists (`module.x[*]`), and DR mode indexes them with `[0]`.
- Regional modules that run in both modes: `network` (IGW, NAT, route tables, VPC endpoints), `security` (NACLs and SGs), `bastion`, `redis`, `alb`, `db-proxy`, `container`, `monitor`, `driver_blue_green_hook`, `cloudfront`. The `cloudfront` module has no `count`, so the DR run also creates its own distribution, even though the comment above it says "ONLY ONCE".
- `modules/storage` is empty. The S3 bucket is defined in `modules/share`.

### Runtime topology encoded in `modules/container`
- ECS cluster `capstone-ecs-cluster` with the Service Connect namespace `capstone.local`. `driver-service` (port 8082) is the discoverable Service Connect server. `bff-client` (port 8080) is a client only, and it is the only service behind the ALB.
- Both services are ARM64 Fargate and use the native ECS **BLUE_GREEN** deployment strategy. BFF uses the ALB blue and green target groups plus the production listener rule from `modules/alb`. Driver has no load balancer. Its blue/green deployment is gated by a `POST_TEST_TRAFFIC_SHIFT` lifecycle hook, the Lambda in `modules/function/driver-blue-green-hook-function`, which finds the green tasks, opens mTLS to them with the validator certificate from Secrets Manager, and checks that the health JSON returns `status == "UP"`.
- Driver reaches Aurora only through RDS Proxy (`DB_URL` is built from the proxy endpoint, `sslmode=require`). The RDS Proxy targets a single **regional** cluster: in DR it is the Tokyo cluster ID taken from primary state, not the global endpoint.
- Container secrets are injected from Secrets Manager JSON keys (`"${arn}:key::"`).
- Image tags are pinned in `variables.tf` (`driver_service_ecr_uri`, `bff_client_ecr_uri`). These are what change after a new image is pushed.

### Lambda functions
Both are Node ESM (`index.mjs`). Terraform uploads them from a **prebuilt zip that is gitignored**, so `terraform plan` fails until you build the zips:
```sh
cd aws-infrastructure/modules/function/driver-blue-green-hook-function && npm ci && zip -r driver-blue-green-hook-function.zip index.mjs package.json package-lock.json node_modules
cd aws-infrastructure/modules/function/edge-authenticate-function && npm ci && zip -r cognito-jwt-edge-auth-function.zip index.mjs package.json package-lock.json node_modules
```
The edge function hardcodes the Cognito user pool ID and client ID, because Lambda@Edge has no environment variables. It runs as the CloudFront `viewer-request` association and validates `Authorization: Bearer` access tokens.

## Commands

There are no tests. Each workflow runs `fmt` and `validate` as its checks. Run them from the project directory:
```sh
cd aws-infrastructure
terraform init -reconfigure -backend-config=backend-primary.hcl   # or backend-dr.hcl
terraform fmt -check -recursive    # CI fails on unformatted code
terraform validate
terraform plan -var="aws_region=ap-southeast-1" -var="enabled_dr=false" -var="ecs_desired_task=1"
# DR:  -var="aws_region=ap-northeast-1" -var="enabled_dr=true"
```
Always pass `-reconfigure` when you switch between the primary and DR backends, so you never plan DR variables against the primary state (or the reverse). The other two projects use a plain `terraform init` with no backend config.

Real applies go through GitHub Actions (`.github/workflows/`), which use OIDC into the role `github-actions-infrastructure-deployment-role`:
- `infrastructure-deployment.yml`: plan runs on a PR. Apply runs on a push to `main`, or on `workflow_dispatch` with the `aws_region` and `ecs_desired_task` inputs. The plan, and the Lambda zips built with it, are passed to the apply job as an artifact. The apply job uses the `prod` environment.
- `*-clean-up.yml`: destroy workflows for each project, started manually.
- `legacy-network-*`, `secrets-module-*` and `bootstrap-secrets.yml` cover the upstream projects.

## Code review

**Every rule in `REVIEW.md` is a rule of this file.** Any review, including the automated pull request review, must read `REVIEW.md`, check the change against it, quote the rule that is broken, and label the finding **Block** or **Warn**. Check the Block rules before anything else: secrets in Terraform, what a merge to `main` applies, both regions (`locals.share_resources`, create-once `count`), the promotion safety controls, new dependencies on Singapore in the recovery path, and the `dr-detection/` rules (health contract, alarm and topic names, drills).

## Other files
- `docker-compose.yml` is for running the app locally. It builds the sibling repos (`../capstone-bff-client`, `../capstone-driver-service`, `../eureka-server`) and mounts `../certs`. It is not used by AWS.
- The `terraform.tfstate*` files on disk at the repo root and in `aws-infrastructure/` are stale local leftovers and are gitignored. The real state is in S3.

## Code review eval (added 2026-12-31)

**Why:** 
- Evaluate /code-review: Claude finds pull requests that introduced a bug you fixed, and saves them as a test set. 
- A bug got through review: find out why /code-review missed it, and close the gap with a `REVIEW.md` rule

**What it measures:** the local `/code-review` command, guided by the working copy's `REVIEW.md`. The CI review job runs the `code-review` plugin instead, so the scores only approximate it.

**How:**
- The set is in `.claude/code-review/eval/`: `cases.yaml` (past PRs and expected findings) and `config.yaml` (`reps` and review level). Build and change it with `/eval-builder`.
- The user approves every case, label and run. A run uses the user's Claude plan.
- See the current size, cost and last scores with `claude code-review eval show`. Run with `claude code-review eval run --model claude-sonnet-5-6 --max-cost 10`. Keep the model the same between runs that are compared.
- Add a case when a real bug is found and fixed. A healthy PR is one with no known bug.

**Tuning `REVIEW.md`:**
- Wait for about 20 bug PRs, then make two runs with nothing changed, to see how much scores move by chance.
- Change one rule at a time, run again and compare. A rule must not name a case's file, function, PR or incident.
- With `reps: 1` each PR is reviewed once. Set `reps: 3` before tuning.
- From 20 bug PRs on, some cases become held-out test cases. Then do not open `cases.yaml`, and leave the eval folder out of searches.

**Keep case details out of this file and `REVIEW.md`.** The reviewer reads them, so listing the expected bugs here would give it the answers.

**Not in CI.** The eval runs by hand. A run that misses every bug still exits successfully, so it cannot gate a merge by itself.

**Status 2026-12-31:** 12 bug PRs and 8 healthy PRs. The first run of this set (`reps: 1`) caught 18 of 19 expected findings. This is a rough baseline, not yet enough for tuning.

## DR testing guardrails (added 2026-12-28)

**Why:** while planning how Claude helps test `dr-promotion/`, a review found two gaps. During testing, Claude prepares commands and checks results. The user runs everything that changes AWS and gives every approval.

| Gap found | Guardrail |
|---|---|
| `promotion_mode` defaulted to `failover`, but spec §7 requires `dry_run` until the tests pass. A plain apply gave the runbook role the failover permission, and a manual start with `AlarmCheck=skip` is not a drill, so nothing would force it to a dry run | The default in `dr-promotion/variables.tf` is `dry_run`, so IAM itself prevents a failover. Set `failover` only for T8; plan step 8 makes it the default after the tests pass |
| `block-execute.sh` stopped `terraform apply` and `destroy`, but not the AWS CLI calls that can move the database or approve a run | Rule 7 blocks global cluster failover, switchover and removal, starting or signalling an automation, event replay, and security group ingress revocation. Rule 8 blocks the `architecting` profile and assuming `architecting-role`, because that role approves promotions |

- **The hook is not a full barrier.** It matches command text, so it misses calls inside scripts or SDKs, operations not on its list, and `terraform test`, which creates real resources unless it is mocked.
- **So Claude uses only the read-only profile `readonly` for every AWS call** (`AWS_PROFILE=readonly`). The user `anh-lab-aws` is only for signing in; Claude never makes calls as that user. Its policy and trust drafts are in `.claude/iam/`. **Attach this policy only to the `readonly` role. Never attach it to the user `anh-lab-aws`.** The policy blocks switching to any other role (AWS calls this `sts:AssumeRole`). On the `readonly` role, that is what we want: Claude can't switch to a role with more power. On the user, it would block the user from switching to `architecting-role`, so the user couldn't approve a promotion.
- **Setting up or updating the `readonly` role.** The user runs these from the repo root, with a profile that can manage IAM; Claude never runs them.
  ```sh
  # Only if the role doesn't exist: create it, trusting anh-lab-aws
  aws iam create-role --role-name readonly \
    --assume-role-policy-document file://.claude/iam/capstone-readonly-trust.json \
    --profile architecting

  # Add or update the permissions, on the role and not on the user
  aws iam put-role-policy --role-name readonly \
    --policy-name capstone-readonly \
    --policy-document file://.claude/iam/capstone-readonly-policy.json \
    --profile architecting

  # Set up the local profile
  aws configure set role_arn arn:aws:iam::249899229305:role/readonly --profile readonly
  aws configure set source_profile default --profile readonly
  ```
  The trust draft allows only the user `anh-lab-aws`, so `default` must be signed in as that user, not as `architecting-role`.
- **The user runs primary plans.** Planning `aws-infrastructure/` reads the Aurora master password, which `readonly` cannot do. Claude can plan `dr-detection/` and `dr-promotion/` with `-lock=false`.
- **Not applied yet:** on 2026-12-28 the deployed runbook was still in `failover` mode. Apply the `dry_run` default before testing against a redeployed primary.

**Test procedures:** `.claude/plans/db_promotion_test_plan.md` is the only place that defines the Phase 2 tests. Results go in `.claude/reports/`.

## DR database promotion workflow (design checkpoint, not implemented)

The DR promotion flow appears only in `images/Capstone-Architecting.jpg`. None of it is in Terraform yet: there are no EventBridge, Step Functions, DynamoDB, SNS or Synthetics resources. In the diagram, health checks and canaries feed EventBridge, which goes cross-region to a DR assessment Lambda backed by DynamoDB. From there a Step Functions workflow runs an SNS, API Gateway and Lambda approval, then `aws-sdk:rds:failoverGlobalCluster`, and an operator deploys the DR app through GitHub Actions.

Findings from the design review:
- `FailoverGlobalCluster` is a no-data-loss switchover unless `AllowDataLoss=true` is passed with the Tokyo cluster ARN. It is asynchronous, and Step Functions has no `.sync` for RDS, so the workflow must poll `DescribeGlobalClusters` before marking the failover complete.
- The approval path must not depend on Singapore, which rules out the Singapore Cognito pool. It needs an idempotent conditional write, a timeout with escalation, and no GET-link approvals, because email scanners click links.
- A silent heartbeat can be a false positive. Use consecutive-stale counters or active probes from outside Singapore, and use `incident_id` as the execution name.
- The DR app deploy still depends on Singapore through the tfstate bucket and remote state, ECR images, Secrets Manager (no replicas), Cognito and the edge function, and CloudFront. Failback will also drift the primary Terraform state.

The DR promotion is split into two phases (decided with the reviewer):
- **Phase 1, detect the outage.** Spec: `.claude/specs/db_outage_detection_flow_specs.md` (draft v10). Plan: `.claude/plans/db_outage_detection_plan.md`, carried out with the `provision-infras` skill. It is a new, separate Terraform root project, `dr-detection/`, with its own state key, and it is downstream of the primary infrastructure (apply the primary first). Its only change to `aws-infrastructure/` is the `capstone_alb_dns` output. **Status 2026-12-23: plan steps 1 to 3 are written (code, unit tests, `validate`). Nothing is applied. Next is the user's code review, then step 4.** The user runs every apply and destroy: `.claude/hooks/block-execute.sh` blocks them for Claude. Unit tests: `node --test` in `dr-detection/function/primary-health-check/`.
- **Phase 2, promote the database.** An **SSM Automation runbook in Tokyo**. Spec: `.claude/specs/db_promotion_flow_specs.md` (v4, approved 2026-12-25). Plan: `.claude/plans/db_promotion_plan.md` (approved; **steps 1 to 4 written in `dr-promotion/`, nothing applied. Next is the user's code review, then step 5**). Unit tests: `python3.12 -B -m unittest discover -s tests -t .` in `dr-promotion/runbook/`. It must not change or remove any Phase 1 resource, except the agreed SNS topic rename (`Automation-capstone-dr-alerts`, shared by both phases). The steps are a preflight with RPO lag, `aws:approve` with IAM approvers, failover with `AllowDataLoss=true`, `aws:waitForAwsResourceProperty`, and an SNS alert. After that, GitHub Actions deploys the Tokyo app tier. The alternative (Option B) is a `workflow_dispatch` GitHub workflow gated by `prod` environment reviewers.

Phase 1 decisions (checkpoint 2026-12-22):
- **Everything runs in ap-northeast-1 (Tokyo).** Nothing in us-east-1 and no Route 53 (this is a learning project with no hosted zone). Singapore is only read: the ALB DNS name is the `capstone_alb_dns` output in the primary remote state (spec v9).
- **Health-check function:** EventBridge Scheduler runs a Lambda (`capstone-dr-primary-health-check`, Node 22, no VPC, no dependencies) every minute. It calls `GET http://<alb>/driver/health` (deep check only: no light check, no early-warning level) and writes metrics with the CloudWatch embedded metric format into `Capstone/DR`. Terraform zips it with `archive_file`.
- **Health contract (V1, confirmed 2026-12-23):** 200 with `{"status":"UP"}` from `/driver/health` means the database cluster is healthy. Anything else is recorded as unhealthy.
- **An outage is declared by the system health check alone:** the health-check function recording a failure for 5 minutes in a row (`capstone-dr-system-health-check`). The composite alarm `capstone-dr-primary-db-outage-confirmed` has only that child. It is kept as the stable hand-off name, and its state change on the Tokyo default EventBridge bus is what Phase 2 listens for.
- **Future improvements, not in Phase 1:** the cluster replication lag check (`AuroraGlobalDBReplicationLag`, spec §16.1), deferred because a primary-region outage is too hard to simulate here, and an alarm for a silent health check (`detector-blind`, spec §16.2). A silent health check cannot confirm an outage.
- **Known weaknesses:**
  - CONFIRMED means "the database path is down", not "Aurora is down". A failure of the BFF, driver, RDS Proxy, Valkey or Cognito, or a bad driver deployment, also raises it. So Phase 2 keeps a mandatory human approval, with the Aurora state and replication lag shown to the approver.
  - RDS Proxy could in theory stay reachable and hide a lost Aurora. The second run of test T5 checks this.
  - The health check runs only from Tokyo, so a Tokyo-Singapore network partition also looks like an outage.
  - The GitHub OIDC deployment role has no permissions for `dr-detection/` yet (V5). The first apply is local.
- **Operations:** turn detection off (`detection_enabled = false`) before running the primary clean-up workflow, because a planned destroy looks like an outage. Drills use `drill_level = "confirmed"`.
- Cost is about $2 a month.

Open decisions:
- build the flow, or use AWS ARC Region switch
- approval channel
- scope after promotion: database only, or also scaling Tokyo ECS
- where the Phase 2 code lives
- the Phase 1 open decisions D2 to D6 listed in the spec

Reports:
- Analysis: https://claude.ai/artifact/DV1UzT1xqz9gX33u4DdhkJ
- Alternatives: https://claude.ai/artifact/12Uc4MJtbZSeFDBAXG5DDA
- Phase 1 detection spec: `.claude/specs/db_outage_detection_flow_specs.md`
