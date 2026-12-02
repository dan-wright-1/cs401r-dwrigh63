# NorthStar Lab 7 — Metrics and Business Value

## 1. Metric Pyramid

**Tracks:** the required system is **Churn prediction** (deployed). The second system is **Track C, the customer service agent**: built and tested in Lab 3, not deployed to production. Owners are named roles from the NorthStar stakeholder table. Thresholds tie a metric to an action.

### 1a. Churn prediction

| Layer | Metric | Calculation | Owner | Frequency | Decision (threshold → action) |
|---|---|---|---|---|---|
| Model / System | AUC-ROC | Area under ROC on the 3,000-customer test split; measured 0.7696 | VP of Technology (James Wu) | Each retrain | Below the recency-only baseline of 0.7233 → do not promote |
| Model / System | p95 inference latency | 95th percentile of `ModelLatency` per 5-min window (µs) | VP of Technology (James Wu) | Every 5 min | Above 20,000 µs (Lab 6 SLO) → freeze deploys |
| Model Output | Recall@10% | Churners in top 10% of scored customers ÷ all churners in the sample; measured 0.3106 | VP of Marketing (David Park) | Weekly on matured labels | Below 0.25 (promotion gate) → freeze promotions |
| Model Output | Top-decile alert volume | Customers scoring above the 0.674448 cutoff, per scoring run | VP of Marketing (David Park) | Daily | Above contact capacity → lower contact list to capacity |
| User Experience | Top-decile contact rate | Customers in the top 10% reached by outreach ÷ customers in the top 10% | VP of Customer Experience (Priya Nair) | Weekly | Below 80% → fix campaign delivery before judging the model |
| User Experience | Offer redemption rate | Redeemed offers ÷ offers sent to the top decile; case baseline 6% | VP of Marketing (David Park) | Monthly | Below 6% baseline after two months → review offer design |
| Business Outcome | Annual churn rate | Customers lost in 12 months ÷ active customers; case baseline 18% | CDO (Maya Chen) | Quarterly, annual headline | Above 16% at month 6 → escalate to board review |
| Business Outcome | Prevented churn revenue | Retained customers × $340 lifetime value | CFO (Robert Hess) | Monthly | Below cost of the platform ($6,661/mo) → redesign |

**Causal links (churn):**

| Link | Label | Why | Validating experiment |
|---|---|---|---|
| AUC-ROC → Recall@10% | Validated | Both measured on the same test split, same window, by the Lab 3 pipeline | — |
| Recall@10% → Top-decile contact rate | Assumed | Contact depends on campaign delivery, which isn't measured in the same population | Log delivery for a random sample of the top decile for 4 weeks (n ≥ 400, success = delivered ≥ 80%) |
| Top-decile contact → Offer redemption | Assumed | Redemption is not measured per contacted customer yet | Randomized holdout: 50% of the top decile get the offer, 50% none; 8 weeks; success = redemption lift ≥ 3 pp |
| Offer redemption → Annual churn rate | Assumed | Retention of redeemers isn't linked to the churn label | Randomized holdout with 90-day churn label; about 1,600 per arm to detect a 4 pp churn gap at a 20% base rate, 80% power, alpha 0.05 |
| Annual churn rate → Prevented churn revenue | Validated | Arithmetic from the case: customers × $340 | — |

**Window reconciliation:** the annual churn rate is a 12-month case figure, while the churn model's label is 90 days. The annual rate is a lagging business headline, not something the model measures per customer. A campaign's effect shows up first in the 90-day holdout outcome (the offer-to-churn link above), and only rolls into the annual rate over four quarters.

### 1b. Customer service agent (Track C)

| Layer | Metric | Calculation | Owner | Frequency | Decision (threshold → action) |
|---|---|---|---|---|---|
| Model / System | Scripted scenario pass rate | Scenarios passed ÷ scenarios run; Lab 3 eval: 18 of 18 | VP of Technology (James Wu) | Each prompt or model change | Below 100% on the regression set → block release |
| Model / System | Cost per session | Model + runtime cost per session; Lab 3 measured $0.01102 | VP of Technology (James Wu) | Monthly | Above $0.02 → review prompt length and tool use |
| Model Output | Escalation accuracy | Escalations that were expected ÷ expected escalations; Lab 3: 6 of 6 (small sample, n=6) | VP of Customer Experience (Priya Nair) | Weekly sample of live sessions | Below 95% → tighten escalation rules |
| User Experience | Agent resolution rate | Sessions resolved without human handoff ÷ sessions; not yet measured | VP of Customer Experience (Priya Nair) | Weekly | Below 60% → review routing scope |
| User Experience | CSAT on agent sessions | Survey score on agent-handled sessions; not yet measured | VP of Customer Experience (Priya Nair) | Monthly | Below the human-handled baseline → pull the agent from routine contacts |
| Business Outcome | Cost per resolved contact | Platform cost of agent sessions ÷ resolved contacts | CFO (Robert Hess) | Monthly | Above the human cost per contact → redesign the agent scope |
| Business Outcome | Human labor hours avoided | Routine contacts resolved by the agent × minutes per human contact ÷ 60 | VP of Customer Experience (Priya Nair) | Monthly | Below 0 → agent is adding work; roll back |

**Causal links (Track C):**

| Link | Label | Why | Validating experiment |
|---|---|---|---|
| Scenario pass rate → Escalation accuracy | Validated | Both measured on the Lab 3 scripted set, same sessions | — |
| Escalation accuracy → Agent resolution rate | Assumed | Resolution isn't measured on live sessions | Shadow mode on 2 weeks of live routine contacts; success = resolution rate ≥ 60%, n ≥ 1,000 contacts |
| Agent resolution rate → CSAT | Assumed | No live CSAT yet | Randomized A/B on routine contacts: agent vs. current path; n ≥ 1,500 per arm; success = CSAT not lower by more than 0.2 points |
| Cost per session → Cost per resolved contact | Assumed | Depends on the resolution rate, which isn't measured | Computed once resolution is measured; no separate experiment needed |

## 2. Unit Economics

### 2a. Rate card (pulled 2026-12-01)

Command pattern, run with `--region us-east-1` (the endpoint location) and a `usagetype` filter (what is priced):

```
aws pricing get-products --service-code AmazonSageMaker --region us-east-1 \
  --filters 'Type=TERM_MATCH,Field=usagetype,Value=<usagetype>' --query 'PriceList' --output json
```

Glue uses `--service-code AWSGlue` with `usagetype` `USE1-ETL-DPU-Hour`. Every row below was pulled on 2026-12-01; the returned `description` field is reproduced.

| Resource | usagetype | Rate | Returned description | Source file |
|---|---|---|---|---|
| SageMaker Hosting ml.t2.medium | USE1-Host:ml.t2.medium | $0.056/hr | "$0.056 per Hosting ml.t2.medium hour in US East (N. Virginia)" | docs/lab7-ratecard-ml-t2-medium.json |
| SageMaker Hosting ml.m5.large | USE1-Host:ml.m5.large | $0.115/hr | "$0.115 per Hosting ml.m5.large hour in US East (N. Virginia)" | docs/lab7-ratecard-ml-m5-large.json |
| SageMaker Processing ml.t3.medium | USE1-Processing:ml.t3.medium | $0.05/hr | "$0.05 per Processing ml.t3.medium hour in US East (N. Virginia)" | docs/lab7-ratecard-processing-t3-medium.json |
| Glue ETL | USE1-ETL-DPU-Hour | $0.44/DPU-hr | "$0.44 per Data Processing Unit-Hour for AWS Glue ETL job" | docs/lab7-ratecard-glue-etl.json |
| Feature Store writes | USE1-FeatureStore:WriteRequestUnits | $1.25 per million RU | "$1.25 per million SageMaker Feature Store write request units in US East (N. Virginia)" | docs/lab7-ratecard-featurestore-write.json |
| Feature Store reads | USE1-FeatureStore:ReadRequestUnits | $0.25 per million RU | "$0.25 per million SageMaker Feature Store read request units in US East (N. Virginia)" | docs/lab7-ratecard-featurestore-read.json |

### 2b. Cost per 1,000 churn predictions

Volume: 2.1M customers scored daily = 63.875M predictions per month (2.1M × 365 ÷ 12).

Pipeline scale factor: **273×**, approved. Production transactions are 34.48M per year (0.72 × $3.2B ÷ $87 + 0.28 × $3.2B ÷ $112). The lab dataset has 157,627 transaction rows over 15 months, which annualizes to 126,102 per year. 34.48M ÷ 126,102 ≈ 273.

| Component | Arithmetic | Monthly cost | Per 1,000 predictions |
|---|---|---|---|
| Inference compute | 730 hr × $0.115 (ml.m5.large, 24x7) | $83.95 | $0.0013 |
| Amortized training | Trained locally; billed $0 (see note) | $0.00 | $0.0000 |
| Feature Store online reads | 63.875M reads × $0.25/M | $15.97 | $0.0002 |
| Glue ETL, allocated to churn | 428 DPU-sec × 273 ÷ 3600 = 32.46 DPU-hr/pass; × 30.42 passes/month = 987.2 DPU-hr; × 1/3 × $0.44 | $144.79 | $0.0023 |
| Glue crawler, allocated to churn | 0.1122 DPU-hr (Nov) × 273 = 30.63 DPU-hr; × 1/3 × $0.44 | $4.49 | $0.0001 |
| **Total** | | **$249.20** | **$0.0039** |

Range: the four measured Glue passes gave 380–502 DPU-seconds. At 380 the total is $233.0/month ($0.0036 per 1,000). At 502 it is $274.2/month ($0.0043 per 1,000). The conclusion holds across the range.

Note on training: the reference trains locally, not on SageMaker, so the training line bills $0. That cost moved to local compute and isn't eliminated.

Assumptions to state in the write-up: one ml.m5.large endpoint running all month; one Glue pass per day; one online read per prediction at 1 RU; pipeline cost split evenly across the three AI systems (1/3 to churn). The 1/3 split across the three AI systems was approved. Every row is in `docs/lab7-cost-model.csv`, and the monthly column sums to $249.20.

### 2c. Six-category platform cost (all three AI systems, monthly)

Platform total: **$6,660.78/month**, against the $85,000/month AI platform budget. That is **7.8%** of budget. Every row is in `docs/lab7-cost-model.csv`.

| Category | Monthly | Stated assumption |
|---|---|---|
| Compute (training) | $0.00 | Churn trains locally; cost moved to local compute, not eliminated |
| Compute (inference) | $83.95 | One ml.m5.large churn endpoint, 24x7 (Labs 5–6 architecture) |
| Data pipeline, storage and transfer | $463.82 | Glue ETL and crawler for all three systems (1/3 each); Feature Store reads for churn ($15.97); S3 storage is negligible ($0.0036 in Nov) |
| Third-party APIs and services (Bedrock) | $2,909.46 | Track C agent, 264,017 sessions/month (62% of 14,000 contacts/day, all assumed handled by the agent) × $0.01102 measured per session (Lab 3). Track B: $0, not deployed |
| Human labor | $3,200.00 | 40 hr/month × $80/hr (approved) |
| Platform and tooling | $3.55 | CloudWatch: about 10 custom metrics × $0.30 and 5 alarms × $0.10 ($3.50). Lab 6 Evidently drift check runs daily on ml.t3.medium, about $0.05. MLflow App is serverless ($0) |
| **Total** | **$6,660.78** | |

Comparison to budget: the platform uses 7.8% of the $85,000 monthly allocation. The gap is a finding, not an error. Most of the budget is unused, which suggests the decisions that matter most are labor and agent volume, not infrastructure. Your measured November invoice was $5.13, which is well under the modeled figure because the endpoints weren't running all month.

Caveats: Track B is costed at $0, which understates the platform. The Bedrock per-session cost comes from Lab 3 runs, and the rates it used still need to be cited against the Bedrock pricing page by date. The 62% routine share is from the case, and I assumed all of those contacts go to the agent.

### 2d. One cost optimization: route routine contacts away from the agent

**Change:** the case says 62% of the 14,000 daily contacts are routine (order status, returns, loyalty points) and need no human judgment. Today the Track C agent handles them. Replace that path with rule-based intent routing that looks up the answer directly, using a Lambda function behind an API. The agent keeps non-routine contacts.

| | Current (agent) | Optimized (routing) |
|---|---|---|
| Routine contacts/month | 264,017 | 264,017 |
| Per-contact cost | $0.01102 (Lab 3 measured) | Lambda request $0.0000002 + up to 1 GB-s × $0.0000167 |
| Monthly variable cost | $2,909.46 | $0.05 request + $4.40 duration (upper bound) = $4.45 |
| One-time build, amortized | — | 80 hr × $80 = $6,400 ÷ 12 = $533.33 |
| **Monthly total** | **$2,909.46** | **$537.78** |

**Saving:** $2,909.46 − $537.78 = **$2,371.68/month, 81.5%**. Once the build is paid off, the saving is about 99.8%, leaving $4.45/month of variable cost. Scenario rows are in `docs/lab7-cost-model.csv`, prefixed `scenario_routing_`. They are excluded from the baseline total: rows without that prefix sum to $6,660.78, and the scenario rows sum to $537.78 on their own.

**Tradeoff (operational):**
- **Coverage:** rules only handle intents someone has written. Anything the rules miss falls back to the agent, so the savings shrink as the fallback rate grows. The 62% is the case's estimate, not a measured share of NorthStar's traffic.
- **Build risk:** the 80-hour build estimate was approved. Each extra 80 hours adds $533/month for the first year.
- **Service quality:** rule-based answers are less flexible when a customer phrases a request unusually, and a wrong lookup costs more than a slow one.

**Check against the Lab 6 SLOs:** all four survive unchanged. The churn endpoint isn't touched, so availability (99.5%), latency (p95 under 20 ms), prediction quality (Recall@10% ≥ 0.25 on the weekly sample) and fairness (tier recall gap ≤ 10 pp) are unaffected. The routing service needs its own SLO, such as a routine-contact resolution rate and response time, which we haven't written. That is the gap to close before this ships.

## 3. Executive Value Scorecard

### NorthStar AI Platform — Q4 2026 Value Scorecard

**Audience:** Maya Chen (CDO) and Robert Hess (CFO).

#### Platform Summary

The platform predicts which customers are likely to leave in the next 90 days, so retention offers can reach them before they go. It was built to address the $128.5M a year NorthStar loses to churn. It also includes a customer service assistant for routine questions. Both are built and tested, and the churn system is deployed, but neither has yet been measured on live customers.

#### Systems Status

| System | Business Metric | Current Performance | vs. Target | Status |
|---|---|---|---|---|
| Churn Prediction | Annual customer loss rate | 18% today; no live campaign measured yet | Target 14% in one year. Achievable range is about 16.7–17.1% | Action Required |
| Customer service assistant (routine questions) | Cost per conversation | $0.011 in testing; not yet live | No target set | Watch |

#### Can We Hit the Stated Target?

**No, not with the current design.** The 14% target would require keeping 84,000 more customers each year. The system flags the 10% of customers most likely to leave, about 210,000 people. Of the roughly 378,000 customers who leave each year, the system's list catches about 117,000. To reach 14%, the retention offer would have to win back about 72% of the customers it contacts. Even a perfect list would need about 40%.

For comparison, published retention-offer results for subscription businesses are typically 17–23%. One vendor reports 25–30%, but that's a company's own claim, not a controlled study. [Chargebee eCommerce retention guide](https://go.chargebee.com/rs/463-NSB-124/images/Retention%20for%20eCommerce%20Subscriptions-%20The%20Ultimate%20Cheat%20Sheet.pdf?version=0) puts the average at 17.4%. [Paddle, reduce churn](https://www.paddle.com/blog/reduce-churn) claims 25–30%. Both measure saves differently, so the comparison is rough.

**What's achievable:** at a 17–23% win-back rate, the system would reduce churn by about 1 point, to roughly 16.7–17.1%. Across 117,000 contacted at-risk customers, that's about 20,000–27,000 retained customers a year, worth about $6.8M–$9.2M in lifetime value at $340 each. That's large compared with the platform's roughly $80,000 a year in running costs.

**What would have to change to hit 14%:** the offer would need to win back at least 40% of contacted customers even with a perfect list, or the contact list would need to cover far more of the at-risk population than 10%. How many churners a wider list would catch hasn't been measured, so we can't say yet whether it would help.

#### Attribution

**Method:** a randomized holdout. Within the top 10% list, half of customers get the retention offer and half get nothing, for 90 days. The difference in churn between the two groups is the business impact.

**Counterfactual:** the customers in the holdout group, who would have churned at the same rate as those contacted without the system.

**Confidence: Medium.** The holdout is the right design, and it's what makes the number credible to a CFO. Confidence is medium rather than high because (1) the sample used to build the system isn't a random draw from all customers, (2) the 90-day outcome window means results arrive a quarter late, and (3) the save rate itself is unmeasured, and the figure above relies on vendor benchmarks.

#### Investment Recommendation

| System | Recommendation | Rationale |
|---|---|---|
| Churn Prediction | Hold | The platform's cost is small compared with the value it could return, but the 14% target is wrong. Re-baseline to about 17%, then run the 90-day holdout before expanding spend. |
| Customer service assistant | Hold | Cost per conversation is low in testing, but no customer has used it yet. Measure resolution and satisfaction on live contacts before expanding. |

#### Open Questions

1. **What is the real win-back rate of a retention offer on this customer base?** The 17–23% benchmark comes from other businesses. A 90-day randomized holdout will answer this.
2. **How well does the list catch churners beyond the top 10%?** If a top-20% list catches meaningfully more, expanding the contact list may be worth more than improving the offer.
3. **How many customers does the assistant resolve on its own?** It has been tested on scripted scenarios only.
4. **Is the $340 lifetime value per customer right for retained customers?** The $6.8M–$9.2M figure depends on it.

## 4. Value Methodology Note

## Value Methodology Note: Churn Prediction with Top-10% Retention Outreach

| Field | Value |
|-------|-------|
| 1. System name | Churn prediction and top-10% retention outreach (Lab 5–6 deployment) |
| 2. Business objective | Reduce annual churn from 18% toward 14%, recovering part of the $128.5M annual churn loss |
| 3. Value dimension (efficiency / revenue / risk / experience) | Revenue (retained customers and their lifetime value) |
| 4. Primary metric | Retained customers per 1,000 contacted, at 90 days, in the treated arm minus the holdout arm |
| 5. Guardrail metrics (>=2) | (a) Offer cost per contacted customer, from the campaign ledger, must not exceed the value per retained customer times the measured lift; (b) recall gap across loyalty tiers stays within 10 percentage points (Lab 6 fairness SLO); (c) contact delivery rate stays at or above 80% |
| 6. Attribution method | Randomized holdout inside the top 10% list: 50% receive the retention offer, 50% receive nothing |
| 7. Counterfactual | The retention team's current manual segmentation (customers with more than 60 days since last purchase). Its churn-catch rate is not yet measured: the labeled customer data needed to compute it was removed in the Lab 2 teardown. Planned measurement: once labels are restored, compute the share of 90-day churners the rule flags on the 3,000-customer test split and report it beside the model's Recall@10% of 0.3106. The holdout's control arm is the no-offer group, and the manual rule is a second baseline |
| 8. Measurement window | Enrollment over 4 weeks; outcome window 90 days after each customer's contact date |
| 9. Time to observe outcome | 90 days, matching the churn label. Engagement (contact and redemption) is reported at 30 days as interim data; no churn result is reported before day 90 |
| 10. Confidence level (Low / Medium / High) | Medium |
| 11. Known confounders | Holiday and seasonal purchasing; other marketing campaigns reaching the same customers; the training sample isn't a random draw from all customers; changes in price or product range during the window; customers who would have stayed anyway (a save rate alone doesn't show the offer's effect) |
| 12. Financial conversion logic | Value per 1,000 contacted = (retention lift × 1,000 × $340 lifetime value) − (offer cost × 1,000) − allocated platform cost. The whole platform costs $6,660.78/month. Churn's allocated share is $249.20/month (Section 2b), which is about $1.19 per 1,000 top-decile customers per month ($249.20 ÷ 210 thousand). That is the platform cost this system is charged in the financial conversion. |
| 13. Metric owner and review cadence | Primary metric owner: CFO (Robert Hess). Campaign delivery and redemption: VP of Marketing (David Park). Monthly review, with a quarterly report to the CDO (Maya Chen) |

## 5. Measurement Reflection

**Weakest assumption 1: offer redemption → 90-day churn.** This is the link the whole business case depends on. Redemption is logged, but nothing ties a redeemed offer to whether that customer leaves within 90 days. The validating experiment is the holdout above. Population: the top 10% list, split 50/50 (about 105,000 per arm from 210,000 customers). Duration: 90 days after contact. Success criterion: the treated arm churns at least 1 percentage point less than the holdout, with a 95% confidence interval that excludes zero. A 1-point effect at a 20% base rate and 80% power needs about 25,000 customers per arm, so the holdout has enough power. An effect this size is the smallest that would move the platform toward its target.

**Weakest assumption 2: recall on the training sample → recall on the live base.** The 0.3106 recall was measured on a sample that isn't a random draw from all customers. If the live base ranks differently, the list catches fewer churners than the model implies. Validating experiment: score a random sample of 2,000 live customers, wait 90 days for labels, and compute recall within each customer's top 10%. Population: the 2,000 random customers. Duration: about 105 days, including label maturity. Success criterion: recall of at least 0.25, the promotion gate, with the upper bound of the interval above the gate.

**Least observed layer: Business Outcome.** Model and system performance are measured every five minutes. Business outcomes aren't measured per customer at all. What's missing is a log of offers sent, offers redeemed, and each contacted customer's churn status 90 days later, keyed to customer_id and joined to the churn label. Engineering that log means an offer-events table written when campaigns send and redeem, plus a 90-day join job. My rough estimate is three to four weeks of engineering; that is an estimate, not a measured figure.
