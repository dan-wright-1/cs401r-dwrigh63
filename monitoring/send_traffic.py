"""Send the 3,000 held-out test customers to the endpoint, ONE ROW PER REQUEST.

One row per request matters: data capture stores each request body as one
record, so a batched payload of 200 rows becomes 1 row in the drift window
(handout trap 2). Rows come from monitoring/traffic/holdout.csv, written by
build_baseline.py: the Lab 3 test split, same population as the baseline, so
the honest expectation is little or no drift.

Run with the default AWS profile, not tf: tf re-resolves credentials on every
call (~3 s each), which would turn 3,000 requests into hours.

    $env:AWS_PROFILE = $null   # or Remove-Item Env:AWS_PROFILE
    python monitoring/send_traffic.py
"""

import argparse
import collections
import statistics
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

import boto3
from botocore.config import Config

REPO = Path(__file__).resolve().parents[1]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--endpoint", default="northstar-churn-prod")
    ap.add_argument("--rows", default=str(REPO / "monitoring/traffic/holdout.csv"))
    ap.add_argument("--limit", type=int, default=None, help="Send only the first N rows")
    ap.add_argument("--workers", type=int, default=8,
                    help="Concurrent requests. 8 keeps two t2.medium instances well "
                         "under the CPU alarm while finishing 3,000 rows in minutes.")
    ap.add_argument("--region", default="us-east-1")
    args = ap.parse_args()

    rows = [ln.strip() for ln in open(args.rows, encoding="ascii") if ln.strip()]
    if args.limit:
        rows = rows[: args.limit]
    bad = [r for r in rows if len(r.split(",")) != 11]
    if bad:
        sys.exit(f"FATAL: {len(bad)} rows do not have 11 fields; first: {bad[0]!r}")

    rt = boto3.client("sagemaker-runtime", region_name=args.region,
                      config=Config(retries={"max_attempts": 3, "mode": "standard"},
                                    max_pool_connections=args.workers))

    def invoke(body: str):
        t0 = time.perf_counter()
        resp = rt.invoke_endpoint(EndpointName=args.endpoint, ContentType="text/csv",
                                  Body=body.encode("ascii"))
        score = float(resp["Body"].read().decode().strip())
        return resp["InvokedProductionVariant"], score, (time.perf_counter() - t0) * 1000

    variants, scores, client_ms, errors = collections.Counter(), [], [], []
    start = time.time()
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = [pool.submit(invoke, r) for r in rows]
        for i, f in enumerate(as_completed(futures), 1):
            try:
                v, s, ms = f.result()
                variants[v] += 1
                scores.append(s)
                client_ms.append(ms)
            except Exception as exc:  # keep going; report at the end
                errors.append(repr(exc))
            if i % 500 == 0:
                print(f"  {i}/{len(rows)} sent ({time.time() - start:.0f}s)")

    print(f"\nsent {len(rows)} single-row requests in {time.time() - start:.0f}s")
    print(f"by variant: {dict(variants)}")
    print(f"errors: {len(errors)}" + (f" (first: {errors[0]})" if errors else ""))
    if scores:
        print(f"score mean {statistics.mean(scores):.4f}; "
              f"client round-trip median {statistics.median(client_ms):.0f} ms "
              "(includes network; ModelLatency in CloudWatch is the model alone)")
    print("\nCapture lands in S3 asynchronously, several minutes behind. Wait ~5 min, then:")
    print(f"  aws s3 ls s3://<bucket>/datacapture/{args.endpoint}/champion/ --recursive | wc -l")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
