"""Publish the model-layer and business-layer metrics after a drift job (Lab 6 Task 1).

Runs on the LAPTOP, not inside the processing job: installing Evidently in the
sklearn container upgrades urllib3 past what its botocore supports, so the job
cannot reliably call CloudWatch (handout, Task 1).

What it does, in order:
  1. Downloads drift_violations.json, drift_report.json and drift_report.html
     for --job from s3://<bucket>/monitoring/reports/<job>/ into monitoring/reports/.
  2. Reads the day's champion data capture and counts churn alerts: distinct
     requests scored at or above the fixed cutoff in
     monitoring/baseline/score_reference.json (v6's training-population p90).
     Also computes PSI of the day's scores against the baseline score deciles:
     concept-drift proxy 1 in docs/lab6-runbook.md section 1.3.
  3. Publishes to CloudWatch namespace NorthStar/ChurnModel, dimension
     EndpointName (the contract monitoring/alerts/ alarms on):
        DriftDetected               0/1   any violation in the drift job
        DriftViolationCount         count
        FeatureDrift [+ Feature]    0/1   one per DRIFT_PLAN feature
        CapturedRecords             count rows in the drift comparison window
        ChurnAlertVolume            count flagged requests today
        ChurnAlertVolumeChangePct   %     vs trailing 7-day average of ChurnAlertVolume
        ScoreDistributionPSI        none  today's scores vs baseline scores
  4. Logs the drift run to the MLflow App (experiment northstar-drift) with the
     HTML report attached, so Lab 7 can compare drift runs with training runs.

Run with the default AWS profile (boto3 under tf costs ~3 s per call):

    python monitoring/publish_metrics.py --bucket northstar-dev-data-<acct> --job nsc-evidently-<ts>
"""

import argparse
import datetime as dt
import json
import math
import sys
from pathlib import Path

import boto3

REPO = Path(__file__).resolve().parents[1]
NAMESPACE = "NorthStar/ChurnModel"


def download_reports(s3, bucket: str, job: str) -> dict:
    out = REPO / "monitoring/reports"
    out.mkdir(parents=True, exist_ok=True)
    for name in ("drift_violations.json", "drift_report.json", "drift_report.html"):
        s3.download_file(bucket, f"monitoring/reports/{job}/{name}", str(out / name))
    (out / "source_job.txt").write_text(f"{job}\ns3://{bucket}/monitoring/reports/{job}/\n")
    return json.loads((out / "drift_violations.json").read_text())


def read_capture_scores(s3, bucket: str, endpoint: str, variant: str, day: dt.date):
    """Return {input_payload: score} for one variant's capture on one UTC day.

    Keyed by the input payload, so repeated identical requests (the deploy
    script's 200 split-check calls of sample.csv) count once, matching the
    dedup in evidently_drift.load_capture.
    """
    prefix = f"datacapture/{endpoint}/{variant}/{day:%Y/%m/%d}/"
    scores = {}
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix):
        for obj in page.get("Contents", []):
            body = s3.get_object(Bucket=bucket, Key=obj["Key"])["Body"].read().decode()
            for line in body.splitlines():
                if not line.strip():
                    continue
                cap = json.loads(line)["captureData"]
                inp = cap["endpointInput"]["data"].strip()
                out = cap["endpointOutput"]["data"].strip()
                try:
                    scores[inp] = float(out.split(",")[0])
                except ValueError:
                    continue
    return prefix, scores


def psi(current, edges, eps=1e-4) -> float:
    """PSI of `current` against the baseline deciles (10 bins, 10% each by construction)."""
    counts = [0] * (len(edges) + 1)
    for s in current:
        counts[sum(s > e for e in edges)] += 1
    n = len(current)
    expected = 1.0 / len(counts)
    total = 0.0
    for c in counts:
        actual = max(c / n, eps)
        total += (actual - expected) * math.log(actual / expected)
    return total


def trailing_7d_average(cw, endpoint: str, today: dt.date):
    """Average of the daily ChurnAlertVolume datapoints in the 7 days BEFORE today."""
    start = dt.datetime.combine(today - dt.timedelta(days=7), dt.time(), dt.timezone.utc)
    end = dt.datetime.combine(today, dt.time(), dt.timezone.utc)
    resp = cw.get_metric_statistics(
        Namespace=NAMESPACE, MetricName="ChurnAlertVolume",
        Dimensions=[{"Name": "EndpointName", "Value": endpoint}],
        StartTime=start, EndTime=end, Period=86400, Statistics=["Maximum"])
    points = [p["Maximum"] for p in resp["Datapoints"]]
    return (sum(points) / len(points), len(points)) if points else (None, 0)


def log_to_mlflow(app_arn: str, job: str, summary: dict, variant: str, extra: dict) -> str:
    import mlflow  # needs `pip install mlflow sagemaker-mlflow`; the second resolves the ARN URI

    mlflow.set_tracking_uri(app_arn)
    mlflow.set_experiment("northstar-drift")
    with mlflow.start_run(run_name=f"drift-{job}") as run:
        mlflow.log_params({
            "processing_job": job,
            "baseline_records": summary["baseline_records"],
            "captured_records": summary["captured_records"],
            "variant": variant,
            "model_package": "northstar-churn-models/6",
            "underpowered_window": summary["underpowered_window"],
        })
        for feat, d in summary["per_feature"].items():
            mlflow.log_metric(f"{d['method']}_{feat}", d["value"])
        mlflow.log_metric("violation_count", summary["violation_count"])
        for k, v in extra.items():
            mlflow.log_metric(k, v)
        mlflow.log_artifact(str(REPO / "monitoring/reports/drift_report.html"))
        return run.info.run_id


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--bucket", required=True)
    ap.add_argument("--job", required=True, help="Completed nsc-evidently-<ts> processing job")
    ap.add_argument("--endpoint", default="northstar-churn-prod")
    ap.add_argument("--variant", default="champion")
    ap.add_argument("--date", default=None, help="UTC capture day YYYY-MM-DD (default: today)")
    ap.add_argument("--mlflow-app-name", default="northstar-mlflow")
    ap.add_argument("--no-mlflow", action="store_true")
    ap.add_argument("--region", default="us-east-1")
    args = ap.parse_args()

    s3 = boto3.client("s3", region_name=args.region)
    cw = boto3.client("cloudwatch", region_name=args.region)
    day = dt.date.fromisoformat(args.date) if args.date else dt.datetime.now(dt.timezone.utc).date()
    ref = json.loads((REPO / "monitoring/baseline/score_reference.json").read_text())

    # 1. Drift summary
    summary = download_reports(s3, args.bucket, args.job)
    if summary["underpowered_window"]:
        sys.exit(f"REFUSING to publish: the drift window had {summary['captured_records']} rows "
                 "(< 500). Results on a window that small are not trustworthy. Send more "
                 "traffic and re-run the job.")
    print(f"drift job {args.job}: {summary['captured_records']} captured rows, "
          f"{summary['violation_count']} violation(s)")

    # 2. Business layer + score proxy from the day's capture
    prefix, scores = read_capture_scores(s3, args.bucket, args.endpoint, args.variant, day)
    if not scores:
        sys.exit(f"FATAL: no capture under s3://{args.bucket}/{prefix}")
    volume = sum(s >= ref["churn_alert_cutoff"] for s in scores.values())
    score_psi = psi(list(scores.values()), ref["score_decile_edges"])
    avg7, ndays = trailing_7d_average(cw, args.endpoint, day)
    change = 0.0 if not avg7 else 100.0 * (volume - avg7) / avg7
    print(f"capture {prefix}: {len(scores)} distinct requests, {volume} at or above cutoff "
          f"{ref['churn_alert_cutoff']} ({volume / len(scores):.1%})")
    print(f"trailing 7-day average: {avg7 if avg7 is not None else 'none'} over {ndays} day(s) "
          f"-> change {change:+.1f}%" + ("  (no history yet: reported as 0)" if not avg7 else ""))
    print(f"score distribution PSI vs baseline: {score_psi:.4f}")

    # 3. Publish
    ep = {"Name": "EndpointName", "Value": args.endpoint}
    now = dt.datetime.now(dt.timezone.utc)
    data = [
        {"MetricName": "DriftDetected", "Dimensions": [ep], "Value": int(summary["drift_detected"]), "Unit": "None"},
        {"MetricName": "DriftViolationCount", "Dimensions": [ep], "Value": summary["violation_count"], "Unit": "Count"},
        {"MetricName": "CapturedRecords", "Dimensions": [ep], "Value": summary["captured_records"], "Unit": "Count"},
        {"MetricName": "ChurnAlertVolume", "Dimensions": [ep], "Value": volume, "Unit": "Count"},
        {"MetricName": "ChurnAlertVolumeChangePct", "Dimensions": [ep], "Value": round(change, 2), "Unit": "Percent"},
        {"MetricName": "ScoreDistributionPSI", "Dimensions": [ep], "Value": round(score_psi, 6), "Unit": "None"},
    ]
    for feat, d in summary["per_feature"].items():
        data.append({"MetricName": "FeatureDrift", "Unit": "None", "Value": int(d["drifted"]),
                     "Dimensions": [ep, {"Name": "Feature", "Value": feat}]})
    for m in data:
        m["Timestamp"] = now
    for i in range(0, len(data), 20):  # PutMetricData accepts up to 1,000; 20 keeps calls small
        cw.put_metric_data(Namespace=NAMESPACE, MetricData=data[i:i + 20])
    print(f"published {len(data)} datapoints to {NAMESPACE} at {now:%Y-%m-%dT%H:%M:%SZ}")

    # 4. MLflow
    if not args.no_mlflow:
        sm = boto3.client("sagemaker", region_name=args.region)
        apps = [a for a in sm.list_mlflow_apps()["Summaries"] if a["Name"] == args.mlflow_app_name]
        if not apps:
            print(f"WARN: no MLflow App named {args.mlflow_app_name}; skipped MLflow logging")
        else:
            run_id = log_to_mlflow(apps[0]["Arn"], args.job, summary, args.variant, {
                "churn_alert_volume": volume, "churn_alert_change_pct": change,
                "score_distribution_psi": score_psi})
            print(f"logged MLflow run {run_id} in experiment northstar-drift")
    return 0


if __name__ == "__main__":
    sys.exit(main())
