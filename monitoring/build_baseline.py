"""Build the Lab 6 drift baseline and the live-traffic holdout from Lab 2 features.

Reproduces the Lab 3/4 split exactly (models/churn/churn_model.py: rows ordered by
customer_id, as the Athena query orders them; drop null labels; then
train_test_split(test_size=0.30, random_state=42, stratify=churn_label)):

  monitoring/baseline/baseline.csv   the 6,999 customers the model trained on
                                     (fit + early-stopping rows), 11 endpoint
                                     features, header row. Committed; uploaded to
                                     s3://<bucket>/monitoring/baseline/
  monitoring/traffic/holdout.csv     the 3,000 held-out test customers, same 11
                                     features, no header. Sent to the endpoint one
                                     row per request by send_traffic.py. Not
                                     committed (gitignored).

The split is checked against docs/lab_3/lab3-evidence/slice-evaluation.csv: the
per-tier test counts and positives must match what Lab 3 reported, or this exits.

    python monitoring/build_baseline.py --features-dir <dir of features/customers parquet>
"""

import argparse
import glob
import os
import sys
from pathlib import Path

import pandas as pd
from sklearn.model_selection import train_test_split

REPO = Path(__file__).resolve().parents[1]

FEATURE_COLUMNS = [
    "days_since_last_purchase", "customer_tenure_days", "purchase_frequency_30d",
    "purchase_frequency_90d", "purchase_frequency_180d", "avg_order_value",
    "total_spend_90d", "total_lifetime_value", "avg_basket_size_6m",
    "category_diversity_score", "online_to_store_ratio",
]
LABEL = "churn_label"
SEED = 42


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--features-dir", required=True,
                    help="Local copy of s3://<bucket>/features/customers/ (parquet)")
    ap.add_argument("--model-path", default=None,
                    help="Optional: unpacked xgboost-model from the v6 model.tar.gz; "
                         "writes monitoring/baseline/score_reference.json")
    args = ap.parse_args()

    files = glob.glob(os.path.join(args.features_dir, "*.parquet"))
    if not files:
        sys.exit(f"no parquet files in {args.features_dir}")
    df = pd.concat((pd.read_parquet(f) for f in files), ignore_index=True)

    # Same row order and filtering as training, or the seeded split differs.
    df = (df.sort_values("customer_id")
            .dropna(subset=[LABEL])
            .reset_index(drop=True))
    y = df[LABEL].astype(int).to_numpy()
    fit_idx, test_idx = train_test_split(range(len(df)), test_size=0.30,
                                         random_state=SEED, stratify=y)
    fit, test = df.iloc[list(fit_idx)], df.iloc[list(test_idx)]

    # Prove it is the Lab 3 split, not just a split of the same size.
    lab3 = pd.read_csv(REPO / "docs/lab_3/lab3-evidence/slice-evaluation.csv")
    got = (test.groupby("loyalty_tier")[LABEL].agg(n="size", positives="sum")
               .reset_index().rename(columns={"loyalty_tier": "tier"}))
    check = lab3[["tier", "n", "positives"]].merge(got, on="tier", suffixes=("_lab3", "_now"))
    print(check.to_string(index=False))
    if not ((check.n_lab3 == check.n_now) & (check.positives_lab3 == check.positives_now)).all():
        sys.exit("FATAL: test split does not match Lab 3. Row order or data changed.")
    print(f"split matches Lab 3: {len(fit)} baseline (training) customers, "
          f"{len(test)} holdout customers")

    for c in FEATURE_COLUMNS:
        if df[c].isna().any():
            sys.exit(f"FATAL: {c} has nulls; the endpoint CSV cannot carry them")

    out_base = REPO / "monitoring/baseline/baseline.csv"
    out_traffic = REPO / "monitoring/traffic/holdout.csv"
    out_base.parent.mkdir(parents=True, exist_ok=True)
    out_traffic.parent.mkdir(parents=True, exist_ok=True)
    # lineterminator="\n": on Windows the default would write CRLF, and the
    # endpoint's CSV parser and the capture dedup both see "\r" as data.
    fit[FEATURE_COLUMNS].to_csv(out_base, index=False, lineterminator="\n")
    test[FEATURE_COLUMNS].to_csv(out_traffic, index=False, header=False, lineterminator="\n")
    print(f"wrote {out_base.relative_to(REPO)} ({len(fit)} rows + header)")
    print(f"wrote {out_traffic.relative_to(REPO)} ({len(test)} rows, no header)")

    if args.model_path:
        write_score_reference(args.model_path, fit[FEATURE_COLUMNS])
    return 0


def write_score_reference(model_path: str, base: pd.DataFrame) -> None:
    """Score the baseline with the deployed model; write the business cutoff and
    the score-distribution reference that publish_metrics.py compares against.

    The churn-alert cutoff is the 90th percentile of the model's scores on its
    own training population: a request scoring at or above it is a customer the
    retention team would contact (top decile). Fixed here, not computed from
    live traffic, or the live share would be 10% by construction.
    """
    import json
    import numpy as np
    import xgboost as xgb

    booster = xgb.Booster()
    booster.load_model(model_path)
    scores = booster.predict(xgb.DMatrix(base.to_numpy(), feature_names=FEATURE_COLUMNS))
    edges = np.percentile(scores, np.arange(10, 100, 10)).round(6).tolist()  # 9 inner edges
    ref = {
        "model_package": "northstar-churn-models/6",
        "scored_rows": int(len(scores)),
        "churn_alert_cutoff": round(float(np.percentile(scores, 90)), 6),
        "score_decile_edges": edges,
        "score_mean": round(float(scores.mean()), 6),
    }
    out = REPO / "monitoring/baseline/score_reference.json"
    out.write_text(json.dumps(ref, indent=2) + "\n")
    print(f"wrote {out.relative_to(REPO)}: cutoff {ref['churn_alert_cutoff']}")


if __name__ == "__main__":
    sys.exit(main())
