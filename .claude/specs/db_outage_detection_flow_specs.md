# Spec: Primary database outage detection flow (Phase 1 of the DR database promotion)

| | |
|---|---|
| Status | Draft v10. v8 was approved; v9 changes how the ALB DNS name is read; v10 renames the SNS topic |
| Date | 2026-12-23 |
| Scope | Phase 1, **detect**. Phase 2, **promote** with the SSM Automation runbook, has its own spec |
| Region | **ap-northeast-1 (Tokyo) only.** Nothing is deployed in us-east-1 or ap-southeast-1, and no Route 53 resources are used |
| Delivery | A new Terraform root project with its own state, **downstream of the primary infrastructure**: it reads the ALB DNS name from the primary remote state. The only change to `aws-infrastructure/` is one output, `capstone_alb_dns` |
| Plan | `.claude/plans/db_outage_detection_plan.md` |
| Related | Design analysis: https://claude.ai/artifact/DV1UzT1xqz9gX33u4DdhkJ · Alternatives: https://claude.ai/artifact/12Uc4MJtbZSeFDBAXG5DDA |

**Change log**
- **v10:** The SNS topic `capstone-dr-alerts` is renamed **`Automation-capstone-dr-alerts`** (reviewer decision, 2026-12-24). The SSM `aws:approve` action in Phase 2 needs a topic name that starts with `Automation`, so one topic can now serve both phases. The Terraform address and the output `dr_alerts_topic_arn` do not change.
- **v9:** The primary infrastructure is now an **upstream dependency** (reviewer decision, 2026-12-23). The ALB DNS name comes from the output `capstone_alb_dns` in the primary remote state (`infras/primary/terraform.tfstate`), instead of a `data "aws_lb"` lookup. `aws-infrastructure/outputs.tf` gains that output, and the variable `primary_alb_name` is removed. No change to the runtime design.
- **v8:** (1) The "probe" Lambda is renamed the **health-check function**: `capstone-dr-primary-probe` is now `capstone-dr-primary-health-check`, and its roles, files, Terraform names, variable and output follow. Metric and alarm names do not change. (2) **V1 is confirmed** (reviewer decision, 2026-12-23): `GET http://<alb>/driver/health` returning 200 `{"status":"UP"}` means the database cluster is healthy (§1.4). The sequence diagrams were removed from §4. Entries below use the old name.
- **v7.1:** §4 is rewritten: a detailed component diagram of both regions, a numbered step table, and two sequence diagrams (one probe cycle; outage, hand-off and recovery). No design change.
- **v7:** The **cluster replication lag check is moved to future improvements** (§16.1; reviewer decision, 2026-12-22), because a primary-region outage is too hard to simulate in a learning project, so the check could not be tested. CONFIRMED now depends on the **system health check alone**. The composite alarm keeps its name and stays as the hand-off to Phase 2, with one child instead of two. Consequence: an application-tier failure in Singapore now also raises CONFIRMED (§3.2), so the Phase 2 human approval must establish whether Aurora itself is down. V1 and V5 are updated with what the code of the sibling repos shows. Entries below describe earlier drafts.
- **v6.1:** The `capstone-dr-detector-blind` alarm is **removed from Phase 1** (reviewer decision, 2026-12-22). It is recorded as a future enhancement in §16 and is not part of this spec's scope, resources, tests or plan. Consequence: a silent probe is no longer paged. It still cannot cause a CONFIRMED event, because the system-health-check alarm treats missing data as `notBreaching`.
- **v6:** The detection decision is recorded in §1.3: CONFIRMED means the **system health check AND the cluster replication lag**, together. The two child alarms are renamed to say what they check: `capstone-dr-deep-probe-down` is now `capstone-dr-system-health-check`, and `capstone-dr-replication-lag` is now `capstone-dr-cluster-replication-lag`. The composite alarm (`capstone-dr-primary-db-outage-confirmed`) and `capstone-dr-detector-blind` keep their names, because the first is the contract with Phase 2 and both already say what they do. V2 now covers idle and outage behavior.
- **v5:** The early-warning level (SUSPECTED) is removed. Phase 1 now has a single outcome, CONFIRMED. The `capstone-dr-deep-probe-failing` alarm, the `suspected` drill level, the `suspected_evaluation_periods` variable and the SUSPECTED test are gone. §6 also explains how the CONFIRMED trigger works, step by step.
- **v4:** The light check (`/actuator/health`, the `PrimaryShallowHealthy` metric and the `capstone-dr-shallow-probe-failing` alarm) is removed. The probe now makes one deep check only: the `/driver/health` path through to Aurora. The replication signal is renumbered from S3 to S2.
- **v3:** An **EventBridge Scheduler + Lambda probe** replaces the Synthetics canaries.
  - The Lambda function publishes custom metrics with the CloudWatch embedded metric format (EMF).
  - Cost falls from about 60 USD a month to **about 2–3 USD**, which suits a learning project.
  - The alarms, the composite alarm, the hand-off event and the drills keep the same design.
- **v2:** Everything moved to Tokyo, using Synthetics canaries.
- **v1:** Route 53 health checks with alarms in us-east-1.

---

## 1. Purpose

Phase 1 decides, from **Tokyo**, whether the primary Aurora database (`capstone-cluster` in ap-southeast-1) is down. It then publishes that decision as **one well-defined event on the Tokyo EventBridge default bus**, where Phase 2, the SSM promotion runbook in Tokyo, picks it up.

Phase 1 **never changes the database or the application**. It only observes, classifies, notifies and emits.

### 1.1 In scope
- Check the Singapore database path from Tokyo with a scheduled Lambda function. This is **one deep check only**: `/driver/health`, which goes through to Aurora. There is no light (ALB or BFF only) check at this stage.
- **One outcome, CONFIRMED.** It pages humans and also emits the hand-off event. There is no early-warning level at this stage.
- An archive and an audit log of detection events, kept in Tokyo.
- Controls to turn detection on and off, and to run DR drills.

### 1.2 Out of scope
- Starting the promotion. That is Phase 2, which owns its own EventBridge rule.
- Scaling the Tokyo ECS tier, switching traffic with CloudFront or DNS, and failback.
- Detecting a Tokyo outage, or detecting a primary that has already been failed over (that belongs to failback).
- Changes to `legacy-network/` or `secrets-infrastructure/`, and any change to `aws-infrastructure/` other than the `capstone_alb_dns` output.
- The cluster replication lag check, or any other second signal (§16.1).
- Telling a database failure apart from an application-tier failure. Phase 1 reports that the database path is down, not why (§3.2).

### 1.3 Decision record: how an outage is detected

Decided on 2026-12-22 (reviewer), replacing the earlier two-check decision of the same day: an outage is declared when the **system health check** fails for 5 minutes in a row.

| Check | Alarm | Question it answers | Comes from |
|---|---|---|---|
| **System health check** | `capstone-dr-system-health-check` | Does the primary's database path still answer? (`/driver/health` unhealthy for 5 minutes in a row) | Our health-check Lambda, seen from outside |

The composite alarm `capstone-dr-primary-db-outage-confirmed` (`ALARM(system-health-check)`) is the single signal Phase 2 listens for. It has only one child today. It is kept because it is the contract with Phase 2: a second check can be added to its rule later without changing Phase 2.

**Why the replication lag check was dropped for now:** proving it works needs a real or simulated loss of the primary region, which is impractical in a learning project. An untested check that can block CONFIRMED is worse than no check. The system health check can be tested end to end (T2, T4, T5).

**What this costs:** CONFIRMED means "the primary's database path is down as seen from Tokyo". It does **not** prove that Aurora is down (§3.2).

### 1.4 Health contract (V1, confirmed 2026-12-23)

The health-check function calls **`GET http://<alb>/driver/health`** and reads the answer as follows:

| Answer | Meaning | Recorded value |
|---|---|---|
| HTTP **200** with `{"status":"UP"}` | **The database cluster is healthy** | `PrimaryDeepHealthy = 1` |
| Anything else: another status code, another body, a timeout or a connection error | The database path is not healthy | `PrimaryDeepHealthy = 0` |

The contract works in one direction. `UP` means the database is healthy, but a failed answer does not prove that the database is down, because another part of the path may have failed (§3.2).

One case is left for test T5: RDS Proxy stays reachable while Aurora behind it is lost. The contract needs the answer to stop being `UP` in that case too.

---

## 2. Facts from the current repo that shape this design

| Fact | Where | Consequence |
|---|---|---|
| ALB `capstone-alb` is internet-facing, with an **HTTP:80** listener and an SG allowing `0.0.0.0/0:80`. Its `/*` rule forwards to the BFF blue target group | `aws-infrastructure/modules/alb/main.tf`, `modules/security/main.tf` | A Tokyo Lambda function outside any VPC can reach the Singapore ALB over the public internet |
| CloudFront has a `/driver/health` behaviour with caching disabled and **no Lambda@Edge** | `aws-infrastructure/modules/cdn/main.tf` | The deep health path is public and needs no Cognito token |
| The DR run creates a **second** CloudFront distribution | `aws-infrastructure/main.tf` (`cloudfront` has no `count`) | Check the **Singapore ALB**, not CloudFront, so the signal is regional |
| Root `outputs.tf` exports the ALB DNS name as `capstone_alb_dns` (added for this project, v9) | `aws-infrastructure/outputs.tf` | Read it with `terraform_remote_state`, as the DR run reads the primary. The primary must be applied, with this output, **before** this project |
| The existing Lambdas are Node ESM (`index.mjs`), uploaded as gitignored prebuilt zips that include `node_modules` | `aws-infrastructure/modules/function/*` | The health-check function has **no dependencies**: it uses the built-in `fetch`. So Terraform can zip it with `archive_file`, with no `npm ci` step |
| `/driver/health` on the BFF calls driver-service `/actuator/health`. The driver uses Spring Boot 3.5 actuator defaults, with no health overrides, and has both JPA and Redis on the classpath | `capstone-bff-client` `DriverService.checkServiceHealth()`; `capstone-driver-service` `pom.xml`, `application-ecs.properties` | The health status includes the **database and Valkey**. Either one being down makes the health check fail |
| The BFF has a 5 s response timeout to the driver and no handler for 5xx or timeouts. The driver's Hikari connection timeout is 30 s | `RestClientFactory`, `GlobalExceptionHandler` | When the DB is down, the BFF answers non-200 or the health check times out. Both are recorded as 0 |
| The BFF health call obtains a Cognito client-credentials token, and sends the `x-amzn-ecs-blue-green-test` header | `RestClientFactory`, `DriverService` | A Cognito failure makes the health check fail. During a driver blue/green deployment the health-check function may be routed to the **green** tasks |
| No EventBridge, SNS, Scheduler or Route 53 resources exist in the repo | grep across the repo | Every resource here is new |
| The Terraform state bucket is in ap-southeast-1 | `*/state.tf` | Acceptable, because everything is pre-provisioned. See the break-glass procedure in §9 and decision D6 |
| `infrastructure-clean-up.yml` can destroy the primary stack | `.github/workflows/` | A planned destroy looks like an outage, so turn detection off first (§9) |

---

## 3. Design principles

1. **Detection lives in the DR region.** All resources are in ap-northeast-1. Singapore is only read, by the health-check function and by a remote-state read at plan time.
2. **Detection shares its fate with the promotion target, and nothing more.** If Tokyo is down there is nothing to promote to, so detection depends on no other region.
3. **Small, dependency-free code.** The only code is one health-check Lambda of about 40 lines, using Node 22 `fetch` and EMF logging, with no SDK calls. Everything else is managed configuration.
4. **An unhealthy result is data, not an error.** The health-check function always records 1 or 0. A Lambda error or a missing datapoint means the *detector* has a problem, never an outage. In this phase nothing pages on that (see §16).
5. **One tested signal, then a human.** CONFIRMED needs 5 consecutive failures of a check we can actually exercise. It never promotes anything by itself: Phase 2 requires human approval.
6. **One event per alarm state transition.** Consumers still deduplicate, because EventBridge delivers at least once.
7. **Every part can be drilled** without touching the database.

### 3.1 Accepted trade-off: a single vantage point

The health-check function runs only from Tokyo. If the network between Tokyo and Singapore is partitioned while Singapore is still serving users, the health check fails and CONFIRMED is raised. Three things guard against acting on that:
- the 5-minute CONFIRMED window;
- the **mandatory human approval** in Phase 2, which includes a preflight summary;
- optional decision D4, a second health check through the CloudFront path, which takes a different network route.

### 3.2 Accepted trade-off: a single signal

With one check, everything on the request path can raise CONFIRMED while Aurora is healthy: the ALB, BFF, driver-service, RDS Proxy, **Valkey**, **Cognito**, or a bad driver deployment. This is accepted for Phase 1, on these conditions:
- **Phase 2 must keep the human approval**, and must not auto-approve on CONFIRMED.
- The Phase 2 preflight shows the evidence needed to tell the cases apart (§7): the state of the Aurora global cluster and its current replication lag, read for the approver. That is information for a person, not an alarm.
- The alert text says "database path down", and tells the reader to check the application tier first.

A longer window would not help: a broken deployment stays broken. It would only delay real detections, so the window stays at 5 minutes (D2).

---

## 4. Architecture and workflow

The same step numbers, (1) to (10), are used in the diagram and the table.

### 4.1 Component diagram

Solid boxes in Tokyo are built by Phase 1. The dotted box belongs to Phase 2 and is shown only to mark the hand-off.

```
┌─ ap-northeast-1 (Tokyo): everything built by Phase 1 ──────────────────────────────────────┐
│ HEALTH CHECK                                                                               │
│ ┌───────────────────────────┐  (1) invoke    ┌──────────────────────────────────────┐      │
│ │ EventBridge Scheduler     │  every minute  │ Lambda                               │      │
│ │ capstone-dr-primary-      ├───────────────►│ capstone-dr-primary-health-check     │      │
│ │ health-check              │                │                                      │      │
│ │ rate(1 minute), 0 retries │                │ Node 22, no VPC, 5 s request timeout │      │
│ └───────────────────────────┘                └───┬──────────────────────────────┬───┘      │
│                                                  │ (5) one EMF log line         │          │
│                                                  ▼                              │          │
│ MEASURE                       ┌──────────────────────────────────────┐          │          │
│                               │ CloudWatch Logs                      │          │          │
│                               │ /aws/lambda/                         │          │          │
│                               │ capstone-dr-primary-health-check     │          │          │
│                               └──────────────────┬───────────────────┘          │          │
│                                                  │ (6) metric extracted         │          │
│                                                  ▼                              │          │
│                               ┌──────────────────────────────────────┐          │          │
│                               │ CloudWatch metrics, Capstone/DR      │          │          │
│                               │ PrimaryDeepHealthy (1 or 0)          │          │          │
│                               │ PrimaryDeepLatency (ms)              │          │          │
│                               └──────────────────┬───────────────────┘          │          │
│                                                  │ (7) 5 of 5 minutes below 1   │          │
│ DECIDE                                           ▼                              │          │
│                               ┌──────────────────────────────────────┐          │          │
│                               │ Metric alarm                         │          │          │
│                               │ capstone-dr-system-health-check      │          │          │
│                               └──────────────────┬───────────────────┘          │          │
│                                                  │ (8) child in ALARM           │          │
│                                                  ▼                              │          │
│                               ┌──────────────────────────────────────┐          │          │
│                               │ Composite alarm = CONFIRMED          │          │          │
│                               │ capstone-dr-primary-db-outage-       │          │          │
│                               │ confirmed                            │          │          │
│                               └───┬──────────────────────────────┬───┘          │          │
│ NOTIFY AND HAND OFF               │ (9a) alarm action            │ (9b) event   │          │
│                                   ▼                              ▼              │          │
│                      ┌────────────────────────┐    ┌──────────────────────────┐ │          │
│                      │ SNS email, Automation- │    │ EventBridge default bus  │ │          │
│                      │ capstone-dr-alerts     │    │ alarm state change       │ │          │
│                      └────────────────────────┘    └─┬──────────┬──────────┬──┘ │          │
│                                               (10a)  │   (10b)  │   (10c)  ┊    │          │
│                                                      ▼          ▼          ▼    │          │
│                                                ┌─────────┐ ┌─────────┐ ┌┄┄┄┄┄┄┄┐│          │
│                                                │ Archive │ │ Rule to │ ┊Phase 2┊│          │
│                                                │ 90 days │ │audit log│ ┊runbook┊│          │
│                                                └─────────┘ └─────────┘ └┄┄┄┄┄┄┄┘│          │
│                                                                                 │          │
└─────────────────────────────────────────────────────────────────────────────────┼──────────┘
                                                                                  │
                     (2) GET http://<alb-dns>/driver/health, over the internet    │
                     (4) answer: HTTP status and body, or a timeout               │
┌─ ap-southeast-1 (Singapore): existing stack, only read, never changed ──────────┼──────────┐
│                                                                                 │          │
│ ┌───────────────────┐ (3a) HTTPS ┌───────────────────┐       (2) HTTP:80        │          │
│ │ bff-client (ECS)  │◄───────────┤ ALB capstone-alb  │◄─────────────────────────┘          │
│ │ port 8080         │   8080     │ listener HTTP:80  │                                     │
│ └─┬───────────────┬─┘            └───────────────────┘                                     │
│   │               │ (3b) token, when the cached one has expired                            │
│   │               └──────────────────────────────►┌───────────────────┐                    │
│   │ (3c) mTLS 8082, /actuator/health              │ Cognito           │                    │
│   ▼                                               └───────────────────┘                    │
│ ┌───────────────────┐ (3d) 5432  ┌───────────────────┐  5432  ┌───────────────────┐        │
│ │ driver-service    ├───────────►│ RDS Proxy         ├───────►│ Aurora primary    │        │
│ │ (ECS) port 8082   │            │ capstone-rds-proxy│        │ capstone-cluster  │        │
│ └─────────┬─────────┘            └───────────────────┘        └───────────────────┘        │
│           │ (3e) 6379            ┌───────────────────┐                                     │
│           └─────────────────────►│ Valkey cache      │                                     │
│                                  └───────────────────┘                                     │
└────────────────────────────────────────────────────────────────────────────────────────────┘
```

### 4.2 Steps

| Step | From → to | What happens | If it fails |
|---|---|---|---|
| **1** | Scheduler → Lambda | Invokes the health-check function once a minute, using the role `capstone-dr-health-check-scheduler`. No retries | No datapoint for that minute. Missing data never counts as an outage |
| **2** | Lambda → Singapore ALB | `GET /driver/health` over the public internet, HTTP:80, with a 5 s limit | Recorded as 0 |
| **3a** | ALB → BFF | Forwards to the live BFF target group, HTTPS 8080 | Recorded as 0 |
| **3b** | BFF → Cognito | Gets a machine-to-machine token if the cached one has expired | Recorded as 0, although the DB may be fine |
| **3c** | BFF → driver-service | Calls `/actuator/health` over mTLS, port 8082, with a 5 s limit | Recorded as 0 |
| **3d** | driver-service → RDS Proxy → Aurora | Checks the database connection. **This is the part we care about** | Recorded as 0 (§1.4) |
| **3e** | driver-service → Valkey | Checks the cache connection | Recorded as 0, although the DB may be fine |
| **4** | ALB → Lambda | The answer comes back. Healthy means HTTP 200 **and** `"status":"UP"` in the body | Anything else is recorded as 0 |
| **5** | Lambda → CloudWatch Logs | Writes one EMF log line holding the result (1 or 0), the latency and `deepDetail` | No datapoint, as in step 1 |
| **6** | Logs → metrics | CloudWatch turns the log line into `PrimaryDeepHealthy` and `PrimaryDeepLatency` | No datapoint, as in step 1 |
| **7** | Metric → `system-health-check` | The alarm goes to ALARM after 5 bad minutes out of 5 | |
| **8** | `system-health-check` → composite | The composite follows its child within seconds. **This is CONFIRMED** | |
| **9a** | Composite → SNS | Emails the operator, on ALARM and again on OK | The event in 9b is still sent |
| **9b** | Composite → EventBridge | CloudWatch publishes the state change on the Tokyo default bus | The email in 9a is still sent |
| **10a** | Bus → archive | Keeps the event for 90 days, for replay | |
| **10b** | Bus → audit rule → log group | Writes the event to `/aws/events/capstone-dr-detection` | |
| **10c** | Bus → Phase 2 rule | Starts the promotion runbook, which waits for human approval. **Not built in Phase 1** | |

Steps 1 to 7 run every minute. Steps 8 to 10 run only when the state changes. The metric alarm's own state changes also reach the bus, so the archive and audit log record both alarms. Phase 2 listens only to the composite.

## 5. Signals

| ID | Source | Target | What it proves | Used for |
|---|---|---|---|---|
| **S1** deep | Health-check Lambda, metric `Capstone/DR PrimaryDeepHealthy` | `http://<singapore-alb-dns>/driver/health`. Healthy means HTTP 200 **and** a body containing `"status":"UP"` within a 5 s timeout | The ALB, BFF, driver-service, RDS Proxy and Aurora primary all respond. By the health contract (§1.4), **the database cluster is healthy** | The only input to CONFIRMED |

The metrics carry one dimension, `Target = primary-ap-southeast-1`. That gives 2 custom metrics in total: `PrimaryDeepHealthy` and `PrimaryDeepLatency`.

### 5.1 Health-check function (illustrative, `dr-detection/function/primary-health-check/index.mjs`)

```js
const NAMESPACE  = process.env.METRIC_NAMESPACE ?? 'Capstone/DR';
const TIMEOUT_MS = Number(process.env.REQUEST_TIMEOUT_MS ?? 5000);
const EXPECTED   = process.env.EXPECTED_STRING;           // "status":"UP"
const FORCE_FAIL = process.env.FORCE_FAIL === 'true';     // DR drill switch

async function check(url) {
  const started = Date.now();
  if (FORCE_FAIL) return { healthy: 0, latencyMs: 0, detail: 'drill: forced failure' };
  try {
    const res  = await fetch(url, {
      signal: AbortSignal.timeout(TIMEOUT_MS),
      headers: { 'User-Agent': 'capstone-dr-health-check' },
    });
    const body = await res.text();
    const healthy = res.status === 200 && body.includes(EXPECTED) ? 1 : 0;
    return { healthy, latencyMs: Date.now() - started, detail: `HTTP ${res.status}` };
  } catch (err) {
    // Timeout, DNS or TCP failure means the target is unhealthy, NOT that this function failed.
    return { healthy: 0, latencyMs: Date.now() - started, detail: `${err.name}: ${err.message}` };
  }
}

export const handler = async () => {
  const deep = await check(process.env.DEEP_URL);

  // CloudWatch Embedded Metric Format: metrics are extracted from this log line.
  // No cloudwatch:PutMetricData call, no SDK, no extra IAM.
  console.log(JSON.stringify({
    _aws: {
      Timestamp: Date.now(),
      CloudWatchMetrics: [{
        Namespace: NAMESPACE,
        Dimensions: [['Target']],
        Metrics: [
          { Name: 'PrimaryDeepHealthy',    Unit: 'Count' },
          { Name: 'PrimaryDeepLatency',    Unit: 'Milliseconds' },
        ],
      }],
    },
    Target: 'primary-ap-southeast-1',
    PrimaryDeepHealthy:    deep.healthy,
    PrimaryDeepLatency:    deep.latencyMs,
    deepDetail:    deep.detail,     // logged for triage, not a metric
    drill:         FORCE_FAIL,
  }));
};
```

Function settings:
- `nodejs22.x`, `arm64` (the same architecture as the ECS tasks), 128 MB.
- Timeout **15 s**: one request of up to 5 s, plus headroom.
- **Not in a VPC.** It reaches the public ALB without a NAT gateway, and starts faster.
- The function does not retry inside itself. The alarm windows absorb single blips.

Packaging: `data "archive_file"` zips `index.mjs` directly, and `source_code_hash` triggers a redeploy when it changes. **There is no manual build step**, unlike the existing Lambda zips. The `.build/` output must be gitignored.

### 5.2 Classification matrix

| S1 deep | Likely cause | Level |
|---|---|---|
| ✅ | Healthy | none |
| ❌ for less than 5 minutes | A blip, a task restart or a short deployment problem | none |
| ❌ for 5 minutes in a row | **Primary DB or region down**, *or* a failure elsewhere on the path (ALB, BFF, driver, RDS Proxy, Valkey, Cognito), *or* the stack was destroyed, *or* a Tokyo↔Singapore partition (§3.1, §3.2) | **CONFIRMED** |

The function's `deepDetail` log helps triage, but only coarsely: `HTTP 5xx` means the ALB answered, so the region and network are up and the fault is behind the ALB. A timeout or connection error is ambiguous, because a DB outage can also show up as a timeout.

---

## 6. Alarms and timing (all in ap-northeast-1)

| Alarm | Type | Metric and rule | Missing data | Actions |
|---|---|---|---|---|
| `capstone-dr-system-health-check` | metric | `PrimaryDeepHealthy`, `Minimum`, 60 s, **5 of 5** below 1 | `notBreaching` | none (child of the composite) |
| **`capstone-dr-primary-db-outage-confirmed`** | **composite** | `ALARM("capstone-dr-system-health-check")` | n/a | **CONFIRMED**: SNS on ALARM and OK, **plus the hand-off event** |

A Lambda error, a throttle, a disabled schedule or a broken role all mean no EMF line is written, so no datapoint arrives. **Missing health-check data never counts toward CONFIRMED** (the system-health-check alarm treats it as `notBreaching`). Nobody is paged about a silent health check in this phase (§16).

`actions_enabled = var.detection_enabled` applies to every alarm that has actions.

### How the CONFIRMED trigger works

- **`system-health-check`** says: "Singapore has not answered a healthy `/driver/health` for 5 minutes in a row."
- **The composite alarm** follows it. It adds no measurement of its own. Its job is to give Phase 2 one stable name to listen for, however many checks sit behind it.

Timeline of a real outage (Aurora primary lost at 10:00):

| Time | What happens | Composite alarm |
|---|---|---|
| 10:00 | Primary fails. The next check gets an error or a timeout and records `PrimaryDeepHealthy = 0` | OK |
| 10:05–10:06 | Five failed checks in a row. `system-health-check` turns to ALARM, and the composite follows within seconds | **ALARM** |
| 10:06 | CloudWatch publishes the state change on the Tokyo EventBridge bus. SNS pages humans. The Phase 2 rule starts the runbook, which waits for approval | ALARM |
| later | If Singapore comes back, both alarms return to OK, and Phase 2 can cancel the pending approval | OK |

A 2-minute failure does nothing, because the alarm needs 5 minutes in a row.

### Worst-case time to CONFIRMED

Target: **≤ 8 minutes** from the outage to the event on the Tokyo bus.

| Step | Time |
|---|---|
| Five consecutive failed checks, each with up to a 5 s timeout, plus EMF metric extraction | ~5–6 min |
| Composite evaluation and event | seconds |
| **Total** | **~5–6 min** |

All thresholds are Terraform variables (D2).

---

## 7. Hand-off contract to Phase 2

The output of Phase 1 is the **native composite-alarm state-change event on the ap-northeast-1 EventBridge default bus**. Delivery is at least once.

```json
{
  "version": "0",
  "id": "c4a1…",
  "detail-type": "CloudWatch Alarm State Change",
  "source": "aws.cloudwatch",
  "account": "<account-id>",
  "time": "2026-12-21T10:15:42Z",
  "region": "ap-northeast-1",
  "resources": ["arn:aws:cloudwatch:ap-northeast-1:<account-id>:alarm:capstone-dr-primary-db-outage-confirmed"],
  "detail": {
    "alarmName": "capstone-dr-primary-db-outage-confirmed",
    "state":         { "value": "ALARM", "reason": "…", "timestamp": "2026-12-21T10:15:42.123+0000" },
    "previousState": { "value": "OK", "timestamp": "…" },
    "configuration": { "alarmRule": "ALARM(\"capstone-dr-system-health-check\")" }
  }
}
```

Guarantees:
- **Detection confirmed** means `detail.alarmName == "capstone-dr-primary-db-outage-confirmed"` **and** `detail.state.value == "ALARM"`.
- **Recovered** is the same alarm with `state.value == "OK"`. Phase 2 can use it to cancel a pending approval.
- **CONFIRMED does not mean that Aurora itself is down** (§3.2). Phase 2 must not treat it as sufficient to promote without human approval.
- An event is emitted only on a state change; it is not repeated while the state holds.
- The alarm names are stable and exported as Terraform outputs.
- `detection_enabled = false` disables the schedule, so no CONFIRMED transition can happen (§9).

What Phase 2 is expected to do (for information only; it is built in the Phase 2 spec):
- Have its own rule on the **default bus** in ap-northeast-1:
  ```json
  { "source": ["aws.cloudwatch"], "detail-type": ["CloudWatch Alarm State Change"],
    "detail": { "alarmName": ["capstone-dr-primary-db-outage-confirmed"], "state": { "value": ["ALARM"] } } }
  ```
- Deduplicate using an incident ID made from `detail.alarmName` plus `detail.state.timestamp`.
- In its preflight, re-read the current state rather than trusting the event alone: `cloudwatch:DescribeAlarms` for the system-health-check alarm, `rds:DescribeGlobalClusters`, and the recent `AuroraGlobalDBReplicationLag` values for `capstone-dr-cluster`. Show that state in the approval message. This matters because Phase 1 cannot tell a DB failure from an application failure (§3.2) or a partition (§3.1).

Decision D3 covers whether to use a dedicated custom bus instead.

---

## 8. Terraform resources

### 8.1 Project layout (new root, sibling of `legacy-network/`)
```
dr-detection/
├── version.tf        # terraform >= 1.10 (use_lockfile); aws ~> 6.0; archive ~> 2.0
├── provider.tf       # default aws = ap-northeast-1; aws.primary = ap-southeast-1 (declared, unused since v9)
├── state.tf          # S3 backend: existing bucket, key "dr-detection/terraform.tfstate", use_lockfile = true
├── data.tf           # data "terraform_remote_state" (primary infrastructure); data "archive_file" (function zip)
├── variables.tf
├── health_check.tf   # Lambda, its role and log group; Scheduler schedule and its role
├── alarms.tf         # the metric alarm and the composite alarm
├── events.tf         # default-bus archive; audit rule → log group
├── notifications.tf  # SNS topic, policy and subscriptions
├── outputs.tf
└── function/primary-health-check/index.mjs
```
There is **no** `us_east_1` provider and no Route 53. The primary infrastructure is read through its remote state, so no resource or data source uses `aws.primary`.

Apply order: `legacy-network/`, `secrets-infrastructure/`, `aws-infrastructure/` (primary), then `dr-detection/`.

### 8.2 Resource inventory (all in ap-northeast-1)

| # | Resource | Name | Notes |
|---|---|---|---|
| 1 | `aws_iam_role` + `aws_iam_role_policy` | `capstone-dr-health-check-lambda` | Trusts `lambda.amazonaws.com`. Allows only `logs:CreateLogStream` and `logs:PutLogEvents` on its own log group. **No CloudWatch API permission is needed**, because EMF is used |
| 2 | `aws_cloudwatch_log_group` | `/aws/lambda/capstone-dr-primary-health-check` | 14-day retention. Created before the function |
| 3 | `aws_lambda_function` | `capstone-dr-primary-health-check` | `nodejs22.x`, `arm64`, 128 MB, 15 s timeout, no VPC. Environment: `DEEP_URL`, `EXPECTED_STRING`, `REQUEST_TIMEOUT_MS`, `METRIC_NAMESPACE`, `FORCE_FAIL` |
| 4 | `aws_iam_role` + policy | `capstone-dr-health-check-scheduler` | Trusts `scheduler.amazonaws.com`, with an `aws:SourceAccount` condition. Allows `lambda:InvokeFunction` on the health-check function only. Scheduler invokes through this role, so **no** `aws_lambda_permission` is needed |
| 5 | `aws_scheduler_schedule` | `capstone-dr-primary-health-check` | `rate(1 minute)`. `flexible_time_window { mode = "OFF" }`. `state = var.detection_enabled ? "ENABLED" : "DISABLED"`. `retry_policy`: 0 retries, maximum event age 60 s, because a late check is useless |
| 6 | `aws_cloudwatch_metric_alarm` | `capstone-dr-system-health-check` | See §6 |
| 7 | `aws_cloudwatch_composite_alarm` | `capstone-dr-primary-db-outage-confirmed` | The hand-off alarm |
| 8 | `aws_sns_topic` + `aws_sns_topic_policy` + subscriptions | `Automation-capstone-dr-alerts` | Shared DR topic, which Phase 2 reuses. The `Automation` prefix is required by its approval step. Do not encrypt it with the AWS-managed SSE key, because CloudWatch cannot publish to that. Use either no SSE or a customer managed key |
| 9 | `aws_cloudwatch_event_archive` | `capstone-dr-detection-archive` | Source is the default bus. The pattern matches only `capstone-dr-*` alarm events. Kept 90 days |
| 10 | `aws_cloudwatch_log_group` + `aws_cloudwatch_log_resource_policy` | `/aws/events/capstone-dr-detection` | Audit log kept 90 days. The resource policy lets EventBridge write to it |
| 11 | `aws_cloudwatch_event_rule` + target | `capstone-dr-detection-audit` | Sends `capstone-dr-*` alarm events to the audit log group |

This comes to about 17 Terraform resources, plus one per email subscription. There is no S3 bucket, no Synthetics, no VPC resource, no Route 53, no DynamoDB and nothing in us-east-1.

### 8.3 Key HCL (illustrative)

```hcl
# provider.tf
provider "aws" {
  region = var.dr_region # ap-northeast-1
}

provider "aws" {
  alias  = "primary" # read-only lookups
  region = var.primary_region
}

# data.tf
data "terraform_remote_state" "primary_infrastructure" {
  backend = "s3"
  config = {
    bucket = "capstone-terraform-state-249899229305-ap-southeast-1-an"
    key    = "infras/primary/terraform.tfstate"
    region = "ap-southeast-1"
  }
}

data "archive_file" "primary_health_check" {
  type        = "zip"
  source_file = "${path.module}/function/primary-health-check/index.mjs"
  output_path = "${path.module}/.build/primary-health-check.zip"
}

# health_check.tf
resource "aws_cloudwatch_log_group" "primary_health_check" {
  name              = "/aws/lambda/capstone-dr-primary-health-check"
  retention_in_days = 14
  tags              = var.tags
}

resource "aws_lambda_function" "primary_health_check" {
  function_name    = "capstone-dr-primary-health-check"
  role             = aws_iam_role.health_check_lambda.arn
  runtime          = "nodejs22.x"
  architectures    = ["arm64"]
  handler          = "index.handler"
  filename         = data.archive_file.primary_health_check.output_path
  source_code_hash = data.archive_file.primary_health_check.output_base64sha256
  memory_size      = 128
  timeout          = 15

  environment {
    variables = {
      DEEP_URL           = "http://${data.terraform_remote_state.primary_infrastructure.outputs.capstone_alb_dns}${var.deep_health_path}"
      EXPECTED_STRING    = var.health_search_string
      REQUEST_TIMEOUT_MS = tostring(var.request_timeout_ms)
      METRIC_NAMESPACE   = "Capstone/DR"
      FORCE_FAIL         = tostring(var.drill_level != "none")
    }
  }

  depends_on = [aws_cloudwatch_log_group.primary_health_check]
  tags       = var.tags
}

resource "aws_scheduler_schedule" "primary_health_check" {
  name                = "capstone-dr-primary-health-check"
  schedule_expression = var.health_check_schedule        # "rate(1 minute)"
  state               = var.detection_enabled ? "ENABLED" : "DISABLED"

  flexible_time_window { mode = "OFF" }

  target {
    arn      = aws_lambda_function.primary_health_check.arn
    role_arn = aws_iam_role.health_check_scheduler.arn
    retry_policy {
      maximum_retry_attempts       = 0
      maximum_event_age_in_seconds = 60
    }
  }
}

# alarms.tf
resource "aws_cloudwatch_metric_alarm" "system_health_check" {
  alarm_name          = "capstone-dr-system-health-check"
  namespace           = "Capstone/DR"
  metric_name         = "PrimaryDeepHealthy"
  dimensions          = { Target = "primary-ap-southeast-1" }
  statistic           = "Minimum"
  period              = 60
  evaluation_periods  = var.confirmed_evaluation_periods   # 5
  datapoints_to_alarm = var.confirmed_evaluation_periods
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
}

resource "aws_cloudwatch_composite_alarm" "confirmed" {
  alarm_name        = "capstone-dr-primary-db-outage-confirmed"
  alarm_description = "Primary (ap-southeast-1) database path is down as seen from Tokyo. Check the app tier (ECS, Valkey, Cognito) before promoting. Phase 2 hand-off."
  alarm_rule        = "ALARM(\"${aws_cloudwatch_metric_alarm.system_health_check.alarm_name}\")"
  actions_enabled   = var.detection_enabled
  alarm_actions     = [aws_sns_topic.dr_alerts.arn]
  ok_actions        = [aws_sns_topic.dr_alerts.arn]
  tags              = var.tags
}
```

### 8.4 Variables

| Variable | Default | Purpose |
|---|---|---|
| `detection_enabled` | `true` | Master switch. Enables or disables the schedule and the alarm actions |
| `drill_level` | `"none"` | One of `none` or `confirmed` (§10). `confirmed` forces the health-check function to report a failure |
| `deep_health_path` | `"/driver/health"` | The deep-check path, through to Aurora |
| `health_search_string` | `"\"status\":\"UP\""` | Must match the exact bytes in the response |
| `request_timeout_ms` | `5000` | Timeout per HTTP check |
| `health_check_schedule` | `"rate(1 minute)"` | The cost of each check is almost nothing, so keep it at 1 minute |
| `confirmed_evaluation_periods` | `5` | Minutes of consecutive failed checks before the system-health-check alarm fires |
| `alert_email_endpoints` | `[]` | Passed in through a GitHub secret or tfvars, **never committed**. Each email subscription must be confirmed by hand |
| `primary_region` / `dr_region` | `ap-southeast-1` / `ap-northeast-1` | |
| `tags` | `{ Project = "capstone", Component = "dr-detection" }` | |

### 8.5 Outputs (consumed by the Phase 2 spec)
- `confirmed_alarm_name` and `confirmed_alarm_arn`
- `signal_alarm_names`, a map with one key today, `system_health_check`, for the Phase 2 preflight
- `dr_alerts_topic_arn`
- `detection_archive_arn`, for replay
- `health_check_function_name`, for drills and break-glass

---

## 9. Operational controls

| Situation | Action |
|---|---|
| Normal operation | `detection_enabled = true`, `drill_level = "none"` |
| Planned primary destroy (`infrastructure-clean-up.yml`), scaling ECS to 0, a risky driver deployment, or DB maintenance | Before starting, apply with `detection_enabled = false`, and re-enable afterwards. Recreating the primary changes the ALB DNS, so re-apply this project afterwards to point the health-check function at the new ALB |
| Stopping detection **during** a Singapore outage, when `plan` can't run because the state bucket, including the primary remote state, is in Singapore | Break-glass in ap-northeast-1: first `aws lambda put-function-concurrency --function-name capstone-dr-primary-health-check --reserved-concurrent-executions 0` (stops the health-check function instantly), then `aws cloudwatch disable-alarm-actions --alarm-names capstone-dr-primary-db-outage-confirmed`. Reconcile Terraform afterwards with `delete-function-concurrency` and an apply |
| Primary destroyed and not yet recreated | The output `capstone_alb_dns` is gone from the primary state, so expect `plan` here to fail. Make changes to this project (such as `detection_enabled = false`) **before** destroying the primary |
| DR drill | See §10 |

---

## 10. Testing and acceptance criteria

| # | Test | How | Expected |
|---|---|---|---|
| T0 | Unit test of the health-check function (local) | `node --test` against a local HTTP stub returning 200/UP, 200/DOWN, 503, and a hang longer than the timeout | Returns 1, 0, 0 and 0, and never throws |
| T1 | Baseline | Apply with defaults | One EMF line per minute, with `PrimaryDeepHealthy = 1`. All alarms OK. No `capstone-dr-*` ALARM events |
| T2 | Confirmed drill | `drill_level = "confirmed"` | CONFIRMED pages within about 6 minutes. **Exactly one** composite ALARM event is archived |
| T3 | Recovery | Set `drill_level = "none"` | OK transitions are paged and logged |
| T4 | Real outage of the application tier | Scale the primary `driver-service` to 0 with the ECS CLI, then restore it | The health-check function records 0 with no drill flag, and **CONFIRMED fires**. This is the accepted trade-off in §3.2, and it proves the chain end to end with a real failure |
| T5 | Real loss of the database path | Revoke the RDS Proxy security group's ingress rule from the private SG (port 5432). Pooled connections expire within 90 s (Hikari `max-lifetime`). **Second run:** restore, then revoke the DB security group's ingress rule from the RDS Proxy SG, so the proxy is reachable but Aurora is not. Restore by re-applying the primary stack | `/driver/health` stops returning 200/`UP`, and **CONFIRMED fires**, in both runs. If the second run still returns `UP`, RDS Proxy is hiding the loss of Aurora, and driver-service needs a health indicator that runs a real query |
| T6 | Silent health check | Set the break-glass concurrency to 0, or `detection_enabled = false` | No datapoints. The system-health-check alarm stays OK, and CONFIRMED does **not** fire |
| T7 | Planned destroy | `detection_enabled = false`, then run the primary clean-up | No pages and no CONFIRMED event |
| T8 | Replay for Phase 2 | Replay the T2 event from the archive | The event reaches the Phase 2 rule. This is the hook for the Phase 2 tests |

Acceptance:
- T0 to T7 pass. T8 is run with Phase 2.
- Resources exist **only in ap-northeast-1**.
- `terraform fmt -check -recursive` and `validate` pass.
- The only change in `aws-infrastructure/` is the `capstone_alb_dns` output.

---

## 11. Failure modes of the detector itself

| Failure | Effect | Mitigation |
|---|---|---|
| **Tokyo↔Singapore network partition** while Singapore is serving users | S1 fails, giving a **false CONFIRMED** | The 5-minute window, the **human approval** in Phase 2 with its preflight summary, and optional D4 (a health check through CloudFront) |
| Tokyo impaired | No detection | Accepted: promotion into Tokyo is impossible anyway (principle 2) |
| Lambda errors, is throttled, or the schedule or role breaks | No S1 datapoints, so CONFIRMED cannot fire | **Not alerted in this phase** (accepted; see §16). Check the Lambda's Errors metric and logs by hand. The function needs at most 1 concurrent execution, so the account concurrency limit is not a concern |
| The request hangs on a slow target | The function would time out | The 5 s per-request timeout is well under the 15 s function timeout, so a slow target is recorded as 0, never as a function error |
| Singapore down, so `terraform plan` cannot run | The configuration can't be changed through Terraform during the outage | Not needed, because everything is pre-provisioned. Use the CLI break-glass in §9, or move state to Tokyo (D6) |
| `/driver/health` keeps answering `UP` after Aurora is lost, because RDS Proxy still accepts connections | A DB outage goes unseen, and there is no second signal to catch it | Not expected (§1.4). The second run of T5 checks it |
| **Application-tier failure** (BFF, driver, RDS Proxy, Valkey, Cognito, bad driver deployment) while Aurora is healthy | **False CONFIRMED** for the database | Accepted (§3.2). Human approval with the Phase 2 preflight evidence. The replication lag check would filter most of these cases (§16.1) |
| Duplicate event delivery | Phase 2 may start twice | Phase 2 deduplicates (§7) |
| Email subscriptions not confirmed | Pages go nowhere | Checked during T2 |

---

## 12. IAM and CI/CD

- **Deployment workflow** (future; not part of this deliverable): `dr-detection-deployment.yml` and `dr-detection-clean-up.yml`, modelled on `legacy-network-deployment.yml`. The flow is `workflow_dispatch`, then plan, then apply with the `prod` environment, with `env` set to `ap-northeast-1`. Unlike `infrastructure-deployment.yml`, no zip-building step is needed, because Terraform builds the zip itself.
- **OIDC role** `github-actions-infrastructure-deployment-role` **cannot deploy this project today** (V5). Its policies, in the `github-actions-infrastructure` repo, are scoped to named resources and do not cover any of this. So the first apply uses a local administrator profile. Before a workflow can work, that repo must add, scoped to `capstone-dr-*` where possible:
  - `s3:GetObject` and `PutObject` on `dr-detection/terraform.tfstate`, and the same plus `DeleteObject` on its `.tflock`
  - `lambda:CreateFunction`, `UpdateFunctionCode`, `UpdateFunctionConfiguration`, `GetFunction`, `DeleteFunction` and `TagResource`
  - `scheduler:*Schedule*`
  - `cloudwatch:PutMetricAlarm`, `PutCompositeAlarm`, `DeleteAlarms` and `Describe*`
  - `events:*Rule*`, `*Target*` and `*Archive*`
  - `sns:*Topic*` and `Subscribe`
  - `logs:CreateLogGroup`, `PutRetentionPolicy`, `PutResourcePolicy`, `DescribeResourcePolicies` and `DeleteResourcePolicy`
  - `iam:CreateRole`, `PutRolePolicy` and `PassRole` on `capstone-dr-*`
  - `s3:GetObject` on `infras/primary/terraform.tfstate`, for the remote-state read. That file holds the whole primary state, so whoever can plan this project can read all of it
- **Runtime roles**: `capstone-dr-health-check-lambda` (write to its own logs only) and `capstone-dr-health-check-scheduler` (invoke the health-check function only). Everything else is granted through resource policies on the SNS topic and the CloudWatch Logs log group.

---

## 13. Cost (rough; check with the AWS Pricing Calculator)

| Item | Approximate cost per month |
|---|---|
| Lambda: ~43,200 invocations × 128 MB × ~1 s ≈ 5,400 GB-s | **~0 USD** (inside the Lambda free tier) |
| EventBridge Scheduler: ~43,200 invocations | ~0.05 USD (or free tier) |
| 2 custom metrics (EMF) | ~0.60 USD |
| 1 metric alarm and 1 composite alarm | ~0.60 USD |
| Logs, the EventBridge archive and SNS | < 0.50 USD |
| **Total** | **~2 USD** |

For comparison, v2 (Synthetics) was about 60 USD and v1 (Route 53, us-east-1) was under 10 USD.

---

## 14. Open decisions (for the reviewer)

| ID | Decision | Default in this draft |
|---|---|---|
| D1 | **Decided 2026-12-22:** CONFIRMED = system health check only. The replication lag check is a future improvement (§1.3, §16.1) | Closed |
| D2 | Thresholds, trading speed against false positives | 5 of 5 failed checks, giving about 5–6 minutes |
| D3 | Hand-off bus: the default bus, or a custom `capstone-dr-events` bus | Default bus |
| D4 | Add a second check through the primary CloudFront `/driver/health`, as a different network path against partitions. It would be one more `fetch` in the same function, at no extra cost | Not included. The distribution domain would come from a variable, because it isn't exported |
| D5 | Notification channel: SNS email, or also Slack or Teams through Amazon Q Developer in chat applications | SNS email |
| D6 | State location: the existing Singapore bucket, or a new Tokyo bucket for the DR projects | Existing bucket, with a new key |
| D7 | A "DR readiness" alert when replication lag is high while the primary is healthy | Moved to §16, with the replication lag check |

## 15. Items to verify before implementation

| ID | Item | How |
|---|---|---|
| **V1** | What a healthy database looks like to the health-check function | **Confirmed by the reviewer, 2026-12-23:** the function calls `GET http://<alb>/driver/health`, and HTTP 200 with `{"status":"UP"}` means the database cluster is healthy (§1.4). The code of both services agrees (§2). No longer a blocker. T5 tests it for real |
| V3 | A Lambda function outside a VPC in Tokyo reaches the Singapore ALB on HTTP:80. This must still work if the ALB is later restricted to CloudFront only, which would need D4 or an allow-list | T1 |
| V4 | EMF extraction works for the `nodejs22.x` log format with this payload. `Unit: "Milliseconds"` is accepted | T1: the metrics appear under `Capstone/DR` |
| V5 | The OIDC deployment role has the permissions listed in §12 | **Checked in the repo code 2026-12-22: it does not.** Needs a change in `github-actions-infrastructure` before any CI workflow. Does not block a local apply |
| V6 | EventBridge Scheduler at `rate(1 minute)` produces exactly one datapoint per 60 s period, so `Minimum` and `SampleCount` see no gaps in normal operation | T1: check `SampleCount` over 1 hour |

---

## 16. Future enhancements (not in scope, not planned for this phase)

Decided 2026-12-22: the following are **not** built, tested or costed in Phase 1.

### 16.1 Cluster replication lag check

A second, independent signal from AWS's own measurement of Aurora: has the primary stopped sending changes to Tokyo? Combined with the system health check, it would stop most application-tier failures from raising CONFIRMED (§3.2).

| Item | Design to pick up later |
|---|---|
| Alarm | `capstone-dr-cluster-replication-lag`: `AWS/RDS` `AuroraGlobalDBReplicationLag`, `DBClusterIdentifier = capstone-dr-cluster`, `Maximum`, 60 s, 3 of 3 above 60000 ms |
| Composite rule | `ALARM("capstone-dr-system-health-check") AND ALARM("capstone-dr-cluster-replication-lag")`. The composite's name, the event and the Phase 2 rule do not change |
| Extra variables | `dr_cluster_identifier`, `replication_lag_threshold_ms`. The `confirmed` drill must also force this alarm, for example with a threshold of -1 |
| Must be known first (formerly V2) | What the metric does in three cases: (1) normal writes; (2) primary idle for 30+ minutes; (3) primary lost: does it climb, freeze at its last value, or stop? This decides `treat_missing_data`, and whether `AuroraGlobalDBRPOLag` is a better choice. Cases 1 and 2 can be observed at any time. Case 3 is the one that is hard to simulate |
| Risk if added untested | If the metric freezes when the primary is lost, the AND rule would **block** a real CONFIRMED |

### 16.2 Other enhancements

| Enhancement | Notes |
|---|---|
| **`capstone-dr-detector-blind` alarm** | `PrimaryDeepHealthy` `SampleCount`, 60 s, 3 of 3 below 1, `treat_missing_data = breaching`, SNS on ALARM and OK. It would page when the health-check function stops reporting (Lambda error or throttle, disabled schedule, broken role). Its absence means a dead health check is silent until someone looks. Accepted risk for a learning project |
| DR readiness alert (formerly D7) | Warn when replication lag is high while the primary is healthy. It reuses the §16.1 alarm |
| Delivery check for pages | Nothing verifies after T2 that the SNS email subscription stays confirmed |
| Separate topics | CONFIRMED pages and any future detector alerts would share `Automation-capstone-dr-alerts` |
