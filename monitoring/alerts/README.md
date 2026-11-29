# NorthStar Alert Architecture (Lab 6 Task 3)

The alert set for the churn model endpoint `northstar-churn-prod` and the offer generation
system it feeds. The Terraform in this directory creates every alarm below (except where
noted). This document is the specification: severity, escalation and suppression.

## 1. Severity tiers and escalation

Each tier has one SNS topic, `northstar-alerts-p1` to `-p4`. Every alarm sends to exactly
one tier topic, so changing who gets paged for a tier is a single subscription change. The
course account has no PagerDuty, Slack or ticketing integration. Those subscriptions are
listed here as the production design; the topics and alarm wiring are real.

| Tier | Meaning | Escalation action | Who | Acknowledge within |
|---|---|---|---|---|
| **P1** | Customers or the business affected now; SLO burning fast | Page on-call (high urgency, any hour) **and** page the engineering manager | ML platform on-call + engineering manager | 5 min |
| **P2** | Degraded, heading for an SLO breach within hours | Page on-call (business hours, plus nights if still active after 30 min) | ML platform on-call | 15 min |
| **P3** | Needs a decision this business day; no customer impact yet | Post to Slack `#ml-alerts` **and** open a ticket in the ML queue | Model owner (data science) | 4 business hours |
| **P4** | Hygiene: monitoring itself is degraded | Open a ticket only | ML platform team backlog | Triaged within 1 week |

Paging policy: **P1 and P2 page a human; P3 and P4 never do.** If a P3 cannot be resolved
inside a business day and starts to affect an SLO, the model owner raises it to P2 by hand.

## 2. Alerts

All latency thresholds are in **microseconds**, because that is how `ModelLatency` is
emitted: 200 ms = 200000 and 500 ms = 500000. No alarm pages on a single datapoint. The
cold-start request after a deploy (~24,000 us) and the first CPU datapoint after InService
(1,101% on the reference run) are both single points.

| # | Alarm (`northstar-...`) | Layer | Signal | Fires when | Tier | Runbook |
|---|---|---|---|---|---|---|
| 1 | `p1-endpoint-5xx-rate` | Application | `Invocation5XXErrors` / `Invocations`, both variants | > 5% for 5 of 5 one-minute periods | **P1** | Availability SLO |
| 2 | `p1-latency-p95-500ms` | Application | p95 `ModelLatency`, worst variant | > **500000** us for 5 of 5 minutes | **P1** | Runbook B |
| 3 | `p2-latency-p95-200ms` | Application | p95 `ModelLatency`, worst variant | > **200000** us for 3 of 3 five-minute periods | **P2** | Runbook B |
| 4 | `p2-cpu-over-80pct-of-machine` | Infrastructure | `CPUUtilization` / 2 vCPUs, worst variant | > 80% of the machine for 3 of 3 five-minute periods | **P2** | Runbook B |
| 5 | `p3-drift-core-features` | Model | `FeatureDrift` for the 4 core features | any = 1 | **P3** | Runbook A |
| 6 | `p3-drift-seasonal-composite` | Model | `FeatureDrift` for `purchase_frequency_30d`, `total_spend_90d` | any = 1, **unless suppressed** (rule S1) | **P3** | Runbook A |
| 7 | `p3-glue-job-failed` | Pipeline | EventBridge `Glue Job State Change` to FAILED / ERROR / TIMEOUT | any match | **P3** | Re-run job, check logs |
| 8 | `p3-churn-alert-volume-drop-30pct` | Business | `ChurnAlertVolumeChangePct` (daily volume vs trailing 7-day average) | < -30% | **P3** | Section 1.3 of runbook |
| 9 | `p4-drift-job-silent-24h` | Model (meta) | `DriftDetected` sample count; **missing data = breaching** | no datapoint for 24 h | **P4** | Restart drift job / publisher |

Alarms 1 to 6 are metric-math alarms: they combine several metrics (both variants, or
several features) with an expression. So `describe-alarms` shows their `MetricName` as
`None` (section 10 of `docs/lab6-monitoring-output.txt`); the metrics are in their
`Metrics` queries. Live states at capture time (2026-11-28T18:31Z): all `OK`.

Supporting, non-paging alarms: `northstar-p3-drift-seasonal-features` (the input to the
composite, which has no actions of its own) and `northstar-suppressor-promotion-window-active`
(rule S1).

**Tier distribution: 2 P1, 2 P2, 4 P3, 1 P4.** P1 is reserved for what customers feel right
away: failed predictions, and latency high enough to time out offer generation. Drift is
P3 because it degrades results over days, not minutes, and a person has to decide whether
to retrain. Paging someone at 2 a.m. for it would only teach them to ignore pages.

### Design choices worth stating

- **"80% CPU" means 80% of the whole instance.** SageMaker sums CPU across cores, so on
  the 2-vCPU instances used here the metric runs from 0 to 200%. Alarm 4 divides by 2
  with metric math. Raw 80 would fire at 40% of the machine. That is defensible as an
  early warning, but it is not what "80%" says.
- **Worst variant, not champion only.** Alarms 2 to 4 take the MAX across champion and
  canary. A canary with a latency regression serves 10% of real customers.
- **Glue failures come from the state-change event, not task metrics.** A transform run
  that died on an S3 AccessDenied reported `numFailedTasks = 0`. The EventBridge rule
  `northstar-glue-job-failure` sends the notification to the P3 topic. Alarm 7 shows the
  same condition as an alarm state for the dashboard, with no actions, so nobody is
  notified twice.
- **The 7-day comparison is computed by the publisher.** A CloudWatch alarm cannot compare
  a 1-day period with a 7-day one. `ANOMALY_DETECTION_BAND` can, but it needs about two
  weeks of history to train, and it leaves an orphaned detector behind on teardown.
  `monitoring/publish_metrics.py` reads the trailing 7 days of `ChurnAlertVolume` and
  publishes the % change. With less than 7 days of history (true in this lab), it averages
  whatever exists.
- **Missing data.** Every alarm treats missing data as "not breaching", except #9, whose
  whole job is to notice missing data. Without #9, a broken drift job would look exactly
  like a model that never drifts.

### Two roles: one observes, one executes

The drift job runs as `northstar-dev-ModelMonitorExecution`, not `northstar-dev-ModelMonitor`.

- **`ModelMonitor` is the observer.** It reads metrics, alarms and job status, and it can
  write nothing to S3 and pull nothing from ECR. It is the identity for people and tools
  that *watch* the platform.
- **`ModelMonitorExecution` is the executor.** It pulls the processing container, reads
  `datacapture/` and `monitoring/`, and writes reports, but only under `monitoring/`. So a
  drift job can never change the `raw/`, `features/` or `artifacts/` data it is judging.
  It has no CloudWatch write either: metrics are published from the operator's laptop
  after the job returns.

Keeping the two apart means a compromised or buggy watcher cannot alter what it watches,
and a buggy job cannot hide its own result.

## 3. Suppression rules

### S1: Promotion windows suppress seasonal drift alerts (built)

- **Condition:** a declared promotion window is active, such as Black Friday, holiday or
  clearance. Marketing's promotion calendar publishes `NorthStar/ChurnModel`
  `PromotionWindowActive = 1` for each hour a promotion runs, which puts the alarm
  `northstar-suppressor-promotion-window-active` into ALARM.
- **Suppresses:** alarm #6 (`p3-drift-seasonal-composite`), the drift alert for
  `purchase_frequency_30d` and `total_spend_90d`. Promotions inflate those two features
  every year. Section 1.2 of the runbook explains why, against a March-based baseline.
- **Does not suppress:** alarm #5, core-feature drift. A promotion is no reason for
  `days_since_last_purchase` or `category_diversity_score` to move. If they do, something
  else is happening, and someone should hear about it.
- **Mechanism:** a CloudWatch composite alarm with `ActionsSuppressor`. The drift alarm
  still changes state, so the dashboard and history stay honest. Only the notification is
  held. Wait period 2 min, extension period 1 h after the promotion ends.
- **Alert storm it prevents:** without S1, every promotion produces a P3 drift alert on
  every daily run for the length of the promotion, about 40 identical alerts across the
  holiday season, each saying something the business planned.

### S2: Deployment window suppresses infrastructure and latency P2s (specified, not built)

- **Condition:** the 15 minutes after a `CreateEndpoint`, `UpdateEndpoint` or
  `UpdateEndpointWeightsAndCapacities` call on `northstar-churn-prod`. A canary rollout
  warms new instances, and both cold-start latency and the junk first CPU datapoint
  happen then.
- **Suppresses:** #3 `p2-latency-p95-200ms` and #4 `p2-cpu-over-80pct-of-machine`.
- **Never suppresses:** #1 and #2 (the P1s). A deploy that breaks the endpoint must page
  immediately, and a deploy window is exactly when that happens.
- **How it would be built:** an EventBridge rule on the CloudTrail SageMaker API calls
  above triggers a small Lambda function. It publishes `DeploymentWindowActive = 1` for 15
  minutes, and an `ActionsSuppressor` composite wraps alarms 3 and 4, as in S1.
- **Why it is not built here:** the P2 alarms already require three consecutive 5-minute
  breaches (15 minutes), which outlasts a ~24,000 us cold start. S2 is the next step if
  deploys ever start tripping P2s, for example a rollout that warms slowly under load.

## 4. Operating this directory

```bash
cd monitoring/alerts
terraform init                      # remote state: s3://northstar-tfstate-<acct>/lab6/alerts.tfstate
terraform plan -out=tfplan          # review: 4 topics, 1 policy, 1 rule, 1 target, 10 alarms, 1 composite
terraform apply tfplan
```

Optional: `-var p1_email=<you>` subscribes an email to the P1 topic. AWS sends a
confirmation email, and the subscription stays pending until you click it.

**Teardown order: `terraform destroy` here first, then `scripts/teardown-lab6.sh`.** The
teardown script deletes metric alarms by name but not composite alarms, SNS topics or the
EventBridge rule. A metric alarm that a composite still references cannot be deleted
anyway. State is remote, so no `terraform.tfstate` is ever written here.

**Cost:** 10 metric alarms at $0.10 and 1 composite at $0.50 per alarm-month, prorated
hourly, comes to about $0.002 per hour while they exist. SNS topics and the EventBridge
rule are free at this volume.
