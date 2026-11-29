# NorthStar Churn Model: Lab 6 Runbook

Monitoring and reliability plan for the churn model served at `northstar-churn-prod`
(model package `northstar-churn-models/6`, XGBoost, 11 input features). Sections 1 to 3
answer Lab 6 Tasks 2, 4 and 5. The alert set (Task 3) is in `monitoring/alerts/`.

## 1. Drift detection plan (Task 2)

### 1.1 Which kinds of drift are most likely for NorthStar

**Data drift is the most likely and the most frequent.** NorthStar's inputs move with the
retail calendar and with decisions NorthStar makes itself:

- **Seasonal promotions.** Black Friday through the December holidays raise
  `purchase_frequency_30d` and `total_spend_90d` for most of the base at once. The baseline
  (1.2) is a snapshot at T = 2026-04-01, so its 30-day features describe March, a quiet
  month. A December comparison window will show drift on those features every year. That
  drift is real, but expected, and it is not a reason to retrain on its own.
- **Catalog refreshes.** `category_diversity_score` takes only 8 distinct values across
  9,999 customers. Adding or retiring a category changes what the score can be, so one
  catalog change can shift its whole distribution overnight.
- **Channel strategy.** A push toward online ordering moves `online_to_store_ratio` for
  customers whose loyalty has not changed at all.
- **Economic shifts.** A squeeze on household budgets lowers `avg_order_value` and
  `avg_basket_size_6m` before it changes how often people shop.

**Concept drift is less frequent but more dangerous.** The inputs look the same, but they
mean something different, so none of the input tests below can see it. For NorthStar the
likely causes are:

- **A competitor's loyalty program.** The same 45 days since last purchase used to mean
  "between trips" and now means "shopping elsewhere".
- **Changes to NorthStar's own loyalty tiers.** Lab 3's policy corpus defines tier
  thresholds and benefits. Moving a threshold changes how customers near it behave.
- **The model's own retention offers.** Customers the model flags receive offers, and some
  of them stay *because of the offer*. Over time the training labels describe a world
  without the intervention, and the relationship between features and churn shifts. This
  feedback loop is built into the system the model drives.

**Model degradation is the result, not a separate cause.** Recall@10% falls below the
0.25 promotion gate when either kind of drift goes unhandled. It can only be measured
directly once labels mature after 90 days, which is why the SLO in section 2 uses a weekly
labelled sample and section 1.3 needs earlier proxies.

### 1.2 Statistical tests per feature

**Baseline window.** The 6,999 Lab 3 training customers, with features computed at
T = 2026-04-01 over the observation window 2025-04-01 to 2026-04-01. This is the population
the registered model learned from. The 3,000 held-out test customers are not in the
baseline. Exported to `monitoring/baseline/baseline.csv` (11 endpoint features, no label,
no `churn_risk_score`) and uploaded to `s3://<bucket>/monitoring/baseline/`.

**Comparison window.** Data capture from the `champion` variant. Champion carries 90% of
traffic and makes the decisions that matter. The canary's 10% takes ten times longer to
reach a usable window. One row per request, duplicates dropped, at least **500 distinct
rows**: the job flags smaller windows as underpowered and they do not page anyone. Run
daily in production, and once per session in this lab.

| Feature | Why it is monitored | Test | Threshold (drift when) |
|---|---|---|---|
| `days_since_last_purchase` | #1 by model gain (66.7); recency is the core churn signal | PSI | > 0.2 |
| `purchase_frequency_180d` | #2 by gain (59.6) | PSI | > 0.2 |
| `purchase_frequency_30d` | #3 by gain (22.8); first to move in promotions | PSI | > 0.2 |
| `category_diversity_score` | Catalog-refresh canary; 8 distinct values | PSI | > 0.2 |
| `avg_order_value` | Economic-shift signal; continuous, right-skewed (skew 1.8) | KS | p < 0.01 |
| `total_spend_90d` | Promotion and economy signal; continuous, skew 3.2 | KS | p < 0.01 |

Gain figures come from the Lab 3 evaluation report. This table is implemented as
`DRIFT_PLAN` in `monitoring/evidently_drift.py`.

**Why PSI for the first four.** All four are discrete or count-like. Over 9,999 baseline
customers they take 8 to 347 distinct values, and `purchase_frequency_30d` takes 10 values
and is 0 for 41% of customers. KS assumes a continuous distribution and gives distorted
p-values on heavily tied data. PSI bins the data, so ties do not matter, and it measures
*how large* the shift is, so the same threshold means the same thing at 500 rows or
50,000. 0.2 is the usual "significant shift" line, and it matches the Task 1 alert.

**Why KS, at 0.01, for the two money features.** They are continuous with long right
tails, which is where KS is strongest: it uses the whole distribution and needs no binning.
KS returns a p-value, though, and with 500 or more rows even a trivial shift is
"significant". At p < 0.05, two independent KS tests on clean data give a false alarm in
about 1 run in 10 (1 - 0.95²). At 0.01 it is about 1 in 50. Checked daily, that is the
difference between a false page every week and a few per quarter.

**The direction trap.** PSI rises with drift, so drift means `value > threshold`. The KS
p-value falls with drift, so drift means `value < threshold`. `drift_direction()`
implements that per method and raises an error on an unknown method or a NaN, rather than
silently reporting "no drift". `tests/test_drift_direction.py` checks it against the
handout's synthetic table, including KS p = 0.0 at maximal shift.

**Not monitored, and why.** `purchase_frequency_90d` moves with the 30- and 180-day
counts. `total_lifetime_value` moves slowly by design. `customer_tenure_days` (gain 9.2)
and `avg_basket_size_6m` (9.2) carry little of the model's signal. `online_to_store_ratio`
is the next candidate to add if NorthStar launches a channel push.

**Seasonal drift is expected.** In promotion windows, `purchase_frequency_30d` and
`total_spend_90d` will cross their thresholds every year. The P3 drift alerts for those
two features are suppressed during declared promotion windows (suppression rule in
`monitoring/alerts/`). The long-term fix is a seasonally matched baseline: compare
December with the previous December, not with March.

### 1.3 Detecting concept drift before labels exist

The churn label is "no purchase in the 90 days after scoring", so ground truth for today's
prediction arrives in three months. Two proxies cover the gap: one fast and one closer to
the truth.

**Proxy 1: score distribution shift. Lag: same day.** Data capture records the model's
output score with every request. Compute PSI of the day's champion scores against the
scores the model gives the baseline customers, and alert at PSI > 0.2. Also track the
share of requests scored above the top-decile cutoff; that is the business metric from
Task 1.

*Limitation, stated honestly:* the model is deterministic, so a score shift can only come
from an input shift. This proxy catches **multivariate** input drift that the
one-feature-at-a-time tests in 1.2 miss, for example features that each look stable but
move together. It cannot detect pure concept drift, where the inputs stay put and their
meaning changes. Proxy 2 exists for that.

**Proxy 2: early silence among flagged customers. Lag: 60 days (30 for an early warning).**
Every churner is, by definition, silent for the full 90 days. So the silence rate of the
customers the model flags is an early, one-sided read on the model's precision. Measured
on the Lab 2 data (9,999 customers, T = 2026-04-01, churn rate 0.220):

| Silence window after T | Share of customers silent | P(churn given silent) | P(silent given churn) |
|---|---|---|---|
| 30 days | 0.456 | 0.482 | 1.000 |
| 60 days | 0.293 | 0.752 | 1.000 |

At 30 days, silence is a weak signal: fewer than half of silent customers go on to churn.
At 60 days it is a strong one: three in four do. The plan:

- Each week, take the cohort the model flagged (top decile by score) 60 days earlier and
  compute its 60-day silence rate. The expected rate is measured once on the Lab 3 test
  split (top decile, silence in (T, T+60]) and logged to MLflow next to the training run.
- **Alert when the cohort's silence rate falls more than 10 percentage points below
  expected, two weeks in a row.** Flagged customers are buying again at a rate the model
  did not predict, so the relationship between features and churn has moved. This can
  happen with every input test green.
- The 30-day rate runs the same way as an early warning (lag 30 days). It feeds a P4
  ticket, not a page, because P(churn given silent30) is only 0.48.
- **Confound:** retention offers make flagged customers buy again. Hold out a small random
  share of flagged customers from offers (5% is enough for a weekly estimate) and compute
  the silence rate on that group only. Otherwise the model's own success looks like
  concept drift.

Once labels mature at 90 days, recall@10% on the weekly labelled sample is the direct
measure, and it is the prediction-quality SLO in section 2.

## 2. Service level objectives (Task 4)

Window: a rolling 30 days (43,200 minutes) for availability and latency, and a rolling
quarter (13 weeks) for the two weekly model SLOs. Measured values come from the Lab 6
live session on 2 x ml.t2.medium (`docs/lab6-monitoring-output.txt`, section 8): champion
p50 3,093 us, p95 10,926 us, p99 20,125 us.

| SLO | Target | SLI (good / total) | Error budget | Deployment freeze trigger |
|---|---|---|---|---|
| **Availability** | 99.5% | Successful predictions (non-5XX) / total requests | **0.5% of requests**, which is **216 min/month** of full outage (0.005 x 43,200). At 100,000 requests a day, that is 15,000 failed requests a month | **50% of the budget spent** (108 min or 7,500 failures) in the window: freeze all non-urgent deploys. **100% spent:** freeze everything except fixes for the outage. Alarm `northstar-p1-endpoint-5xx-rate` in ALARM during a rollout: stop the rollout and shift weight back to champion |
| **Latency (p95)** | < 20 ms (`ModelLatency` <= 20000) | Requests completing in < 20 ms / total requests (95% must be good) | **5% of requests** may exceed 20 ms. As time: **432** of the month's 8,640 five-minute windows may have p95 > 20000 us | **Any single deploy that spends > 10% of the monthly budget** (> 43 windows): pause deploys until the warm-up is fixed. **50% spent:** deploys only in the low-traffic window, after pre-warming new instances with synthetic traffic. **100% spent:** freeze all deploys |
| **Prediction quality** | Recall@10% >= 0.25 on the weekly sample | Weekly labelled samples passing / total weekly samples | **1 failing week per quarter** (target 12 of 13 weeks, 92.3%) | **First failing week:** freeze model promotions; only a retrain candidate that passes 0.25 on the newest matured labels may ship. **Second failing week in the quarter (budget gone):** roll back to the previous Approved version if it scores higher on the same sample, otherwise ship the retrain |
| **Fairness** | Recall gap across loyalty tiers <= 10 pp | Weeks with max minus min tier recall <= 10 pp / total weeks | **1 week out of 13 per quarter** | **Any breach week:** freeze promotions and send the slice table to the model owner. **Second breach (budget gone):** switch offer targeting from one global top-10% list to a top 10% within each tier, which caps the gap by construction, until a retrained model passes |

**How each budget is measured.**

- **Availability** is `Invocation5XXErrors` / `Invocations`, summed over both variants.
  This is the same expression as alarm 1 in `monitoring/alerts/`.
- **Latency** is the share of requests above 20000 us. `ModelLatency` p95 per 5-minute
  window is the practical proxy.
- **Prediction quality and fairness** both use labels that mature 90 days after scoring,
  so "this week's sample" is the customers scored 13 weeks ago. Sections 1.3's proxies
  cover the gap.

**Why the latency budget is tighter than it looks.** On this endpoint, p99 was already
about 20,000 us and p95 about 10,900 us, so the margin under the 20 ms SLO is roughly 1.8x
on t2.medium, not the ~5x the handout measured on m5.large. The ~24,000 us cold start
after every deploy is above the SLO. **Our own deploys spend this budget**, which is why
the freeze triggers are written around deploys: a canary rollout that warms slowly can use
up a month's latency budget in an afternoon.

**The fairness SLO is honest about launch state.** On the Lab 3 test split, recall@10%
from the single global list was 0.443 for Bronze and 0.135 for Gold, a **31 pp gap**
(`docs/lab_3/lab3-evidence/slice-evaluation.csv`). Platinum has only 21 churners in 3,000
customers, too few to conclude anything. Measured as written, this SLO would be in breach
on launch day. So the SLO is measured on within-tier recall (each tier's own top 10%):
Silver 0.252 to Platinum 0.524, still a 27 pp gap. The first-breach trigger above already
applies, and the per-tier targeting fallback is the remediation. A tier with fewer than 30
matured churners in a week is reported as "insufficient sample" and not counted as either
good or bad.

## 3. Runbooks (Task 5)

Two runbooks, matching the alarms in `monitoring/alerts/`: **A (data drift)** and
**B (latency spike)**.

## Runbook: Data drift on `days_since_last_purchase` (PSI > 0.2)

### Detection
- **Alert:** `northstar-p3-drift-core-features` (P3). It fires when the daily Evidently
  job reports `FeatureDrift{Feature=days_since_last_purchase} = 1`, meaning PSI > 0.2
  against the Lab 3 training baseline, on a window of 500 or more distinct champion rows.
- **Secondary signals that confirm it:**
  - `ScoreDistributionPSI` > 0.1: the shift reaches the model's output.
  - `ChurnAlertVolumeChangePct` moves by more than 30%.
  - Other features flagged in the same run, especially `purchase_frequency_30d` and
    `purchase_frequency_180d`, which move with recency.

### Triage (< 5 minutes)
- **Step 1:** Open `drift_violations.json` for the job
  (`s3://<bucket>/monitoring/reports/<job>/`). Confirm `underpowered_window` is false and
  `captured_records` is 500 or more, and read the PSI value. An underpowered window is a
  false alarm: close it as such and send more traffic.
- **Step 2:** Rule out the pipeline before blaming the world. In the dashboard pipeline
  layer, check whether the feature job ran, failed (`northstar-p3-glue-job-failed`) or ran
  with a changed `FEATURE_CUTOFF`. A stale or wrong cutoff date shifts recency for every
  customer at once.
- **Step 3:** Check the calendar. Is a promotion active (`PromotionWindowActive`)? Was
  there a store closure or a catalog launch? Recency drifting together with
  `purchase_frequency_30d` during a promotion is the expected seasonal pattern.

### Containment Options
- **Option A: fix the pipeline and re-score.** Choose this when step 2 finds a pipeline
  cause. Correct the job, re-run transform and feature-engineer, re-run the drift job, and
  confirm the PSI returns below 0.2. The model is not changed.
- **Option B: graceful degradation, keep serving and change who acts on the scores.**
  Choose this when the shift is real and the model's ranking can no longer be trusted, for
  example when the score PSI is also above 0.2.
  - Keep the endpoint up so nothing downstream fails.
  - Switch retention targeting to per-tier top-10% lists, plus the recency-only
    `churn_risk_score` from the Feature Store as a second ranking. The recency rule loses
    a little lift (Lab 3: AUC 0.78 for the model against the recency baseline), but it
    cannot be misled by a learned relationship that has gone stale.
  - Cap the daily offer volume at the trailing 7-day average, so a drifted model cannot
    flood customers with offers.
- **Option C: retrain.** Choose this when the drift persists for 3 or more daily runs and
  is not seasonal. Run the Lab 4 training pipeline on a window that includes the new
  period. Promote only through the canary process, and only if the candidate passes the
  0.25 recall gate.

### Escalation
- **Trigger for escalating beyond on-call:** any of
  - PSI > 0.5 on this feature
  - 3 or more features drifted in one run
  - score PSI > 0.2 at the same time
  - drift persisting for 3 daily runs
- **Who is paged:** the alert becomes P2. That pages the ML platform on-call and notifies
  the churn model owner (data science) to decide whether to retrain.
- **SLA for response:** 15 minutes to acknowledge (P2). The model owner decides on a
  containment option within 4 business hours.

### Resolution Verification
- The next drift job, on 500 or more rows, reports `days_since_last_purchase` PSI < 0.2,
  so `FeatureDrift` for it is 0, and `northstar-p3-drift-core-features` returns to **OK**.
  This must hold for **2 consecutive daily runs**.
- `ScoreDistributionPSI` is back below 0.1, and `ChurnAlertVolumeChangePct` is within
  plus or minus 30%.
- If the model was retrained: the new version's recall@10% on the latest matured labels
  is 0.25 or higher, recorded in MLflow next to the drift run that triggered it.

### Post-Incident Actions
- **Within 24 hours:**
  - Record the cause (pipeline, seasonal or a real population shift) in the incident log.
  - Link the drift run and any retraining run in MLflow (experiment `northstar-drift`).
  - If the cause was seasonal, add the window to the promotion calendar, so suppression
    rule S1 covers it next year.
- **Postmortem required:** yes, if Option B or C was used (offers were re-targeted, or the
  model was retrained or rolled back), or if mis-targeted offers went out for more than 1
  day. No, for expected seasonal drift confirmed in step 3.

## Runbook: Inference latency spike (p95 > 500 ms, `ModelLatency` > 500000, for > 5 minutes)

### Detection
- **Alert:** `northstar-p1-latency-p95-500ms` (P1). The worst-variant p95 `ModelLatency`
  is above **500000 us** for 5 consecutive one-minute periods. It is usually preceded by
  `northstar-p2-latency-p95-200ms`.
- **Secondary signals that confirm it:**
  - which variant is slow (the dashboard application layer plots champion and canary)
  - `OverheadLatency` rising: SageMaker's front end, not the model
  - `northstar-p2-cpu-over-80pct-of-machine` or a high `MemoryUtilization`: the instance
    is saturated
  - a spike in `Invocations`: load
  - `northstar-p1-endpoint-5xx-rate`: requests have started to fail, not just slow down

### Triage (< 5 minutes)
- **Step 1:** Find the variant. If only the canary is slow, a deploy is the cause: go to
  Option A.
- **Step 2:** Check for a recent change:
  `aws sagemaker describe-endpoint --endpoint-name northstar-churn-prod` (status
  `Updating`? a new `EndpointConfigName`?), and CloudTrail for `UpdateEndpoint` or
  `UpdateEndpointWeightsAndCapacities` in the last hour.
- **Step 3:** Load or model? Compare `Invocations` with its normal rate, and CPU and memory
  with the ~0.1% CPU and ~10% memory seen at normal load. A high request rate with
  saturated CPU means capacity (Option B). Normal load with slow inference means the model
  or its container.

### Containment Options
- **Option A: shift traffic off the slow variant (about 85 seconds).** Choose this when
  one variant is the cause, usually a canary:
  `aws sagemaker update-endpoint-weights-and-capacities --endpoint-name northstar-churn-prod --desired-weights-and-capacities VariantName=champion,DesiredWeight=10 VariantName=canary,DesiredWeight=0`.
  This stops the canary serving. It does not stop it billing.
- **Option B: add capacity (about 4 minutes).** Choose this when load is the cause. The
  ml.t2.medium instances cannot be auto-scaling targets, so roll a new endpoint config
  with more instances or ml.m5.large (quota 30), using `update-endpoint` (managed
  blue/green, zero downtime).
- **Option C: graceful degradation in the offer generation system.** Choose this when
  neither A nor B restores latency within 10 minutes.
  - The caller enforces a 300 ms timeout on the real-time call.
  - On timeout, it uses the customer's score from the last completed daily batch, or the
    Feature Store's recency-based `churn_risk_score` if there is no batch score.
  - Customers still get an offer decision based on yesterday's data instead of an error.
  - Log every fallback, so the volume of degraded decisions is visible and reviewed
    afterwards.

### Escalation
- **Trigger for escalating beyond on-call:**
  - latency not back under 500 ms within **15 minutes** of the page
  - `northstar-p1-endpoint-5xx-rate` also fires
  - Option C is active for more than 1 hour
- **Who is paged:** P1 already pages the ML platform on-call and the engineering manager.
  Escalation adds the owner of the offer generation system, because degraded decisions
  are now reaching customers.
- **SLA for response:** 5 minutes to acknowledge. 30 minutes to mitigate with A, B or C.

### Resolution Verification
- `northstar-p1-latency-p95-500ms` and `northstar-p2-latency-p95-200ms` are both back in
  **OK**.
- p95 `ModelLatency` is under **20000 us** (the latency SLO) for 3 consecutive 5-minute
  periods.
- The `Invocation5XXErrors` rate is under 0.5%, and offer generation reports zero
  fallbacks for 30 minutes.

### Post-Incident Actions
- **Within 24 hours:**
  - Calculate how much of the monthly latency budget the incident used (5-minute windows
    with p95 > 20000 us, out of 432) and how much availability budget, and apply the
    freeze triggers in section 2.
  - If a deploy caused it, roll back or delete the failing variant. A variant at weight 0
    still bills.
- **Postmortem required:** yes, always. Every P1 gets one, as does any incident that
  spends more than 10% of a monthly error budget.
