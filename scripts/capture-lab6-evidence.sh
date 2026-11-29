#!/usr/bin/env bash
#
# Lab 6 evidence capture: the handout's "Window 1" and "Window 2" blocks, unchanged
# in content, with three local fixes for Windows / Git Bash:
#   1. aws.exe ends --output text lines with \r. The wrapper strips it, or $ACCT,
#      $B and every name read back carry a CR.
#   2. MSYS_NO_PATHCONV=1, or Git Bash rewrites the namespace
#      /aws/sagemaker/Endpoints into a Windows path and section 9 comes back empty.
#   3. The 12-hour start time uses GNU date, not python3 (the Windows Store stub).
#
#   bash scripts/capture-lab6-evidence.sh window1    # everything live; CREATES the file
#   bash scripts/teardown-lab6.sh
#   bash scripts/capture-lab6-evidence.sh window2    # after teardown; APPENDS section 12
set -uo pipefail
aws () { command aws "$@" | tr -d '\r'; }
export MSYS_NO_PATHCONV=1

OUT=docs/lab6-monitoring-output.txt
EP=northstar-churn-prod
ACCT=$(aws sts get-caller-identity --query Account --output text)
B=northstar-dev-data-$ACCT
NS=NorthStar/ChurnModel
S=$(date -u -d '-12 hours' +%Y-%m-%dT%H:%M:%SZ)
E=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cap () { echo; echo "===== $1 ($(date -u +%Y-%m-%dT%H:%M:%SZ)) ====="; }

case "${1:-}" in
window1)
{
echo "Lab 6 monitoring evidence - account $ACCT"
cap "1. Endpoint, variants, data capture"
aws sagemaker describe-endpoint --endpoint-name $EP \
--query '{Status:EndpointStatus,Config:EndpointConfigName,Variants:ProductionVariants[].{Name:VariantName,Weight:CurrentWeight},Capture:DataCaptureConfig}'
cap "2. Captured objects per variant"
for v in champion canary; do
echo "$v: $(aws s3 ls s3://$B/datacapture/$EP/$v/ --recursive | wc -l | tr -d ' ') files"
done
cap "3. Baseline in S3"
aws s3 ls s3://$B/monitoring/baseline/
cap "4. Drift jobs"
for j in $(aws sagemaker list-processing-jobs --name-contains nsc-evidently \
--query 'ProcessingJobSummaries[].ProcessingJobName' --output text); do
aws sagemaker describe-processing-job --processing-job-name $j \
--query '{Job:ProcessingJobName,Status:ProcessingJobStatus,Role:RoleArn,Instance:ProcessingResources.ClusterConfig.InstanceType,Start:ProcessingStartTime,End:ProcessingEndTime}'
done
cap "5. Business layer: custom metric"
aws cloudwatch get-metric-statistics --namespace $NS --metric-name ChurnAlertVolume \
--dimensions Name=EndpointName,Value=$EP \
--start-time $S --end-time $E --period 3600 --statistics Maximum
cap "6. Model layer: drift metric"
aws cloudwatch get-metric-statistics --namespace $NS --metric-name DriftDetected \
--dimensions Name=EndpointName,Value=$EP \
--start-time $S --end-time $E --period 300 --statistics Maximum \
--query 'Datapoints[].[Timestamp,Maximum]' --output text
cap "7. Pipeline layer: recent Glue job runs"
for j in northstar-dev-transform northstar-dev-feature-engineer; do
aws glue get-job-runs --job-name $j \
--query 'JobRuns[:3].[JobName,StartedOn,JobRunState,ExecutionTime]' --output text
done
cap "8. Application layer: ModelLatency p50/p95/p99 on champion (MICROSECONDS)"
aws cloudwatch get-metric-statistics --namespace AWS/SageMaker --metric-name ModelLatency \
--dimensions Name=EndpointName,Value=$EP Name=VariantName,Value=champion \
--start-time $S --end-time $E --period 3600 --extended-statistics p50 p95 p99 \
--query 'Datapoints[].[Timestamp,ExtendedStatistics.p50,ExtendedStatistics.p95,ExtendedStatistics.p99]' --output text
cap "9. Infrastructure layer: CPU and memory on champion (last 30 min, 5-min averages)"
for m in CPUUtilization MemoryUtilization; do
echo "-- $m"
aws cloudwatch get-metric-statistics --namespace /aws/sagemaker/Endpoints --metric-name $m \
--dimensions Name=EndpointName,Value=$EP Name=VariantName,Value=champion \
--start-time $S --end-time $E --period 300 --statistics Average \
--query 'sort_by(Datapoints,&Timestamp)[-6:].[Timestamp,Average]' --output text
done
cap "10. Alarms: threshold and state"
aws cloudwatch describe-alarms \
--query 'MetricAlarms[?contains(AlarmName,`northstar`)].[AlarmName,MetricName,Threshold,StateValue]' --output text
cap "11. Dashboard"
aws cloudwatch list-dashboards --dashboard-name-prefix NorthStar-AI-Platform \
--query 'DashboardEntries[].[DashboardName,LastModified]' --output text
} 2>&1 | tee "$OUT"
;;
window2)
{
cap "12. After teardown: live API"
echo "endpoints: $(aws sagemaker list-endpoints --query 'Endpoints[].EndpointName' --output text | wc -w | tr -d ' ')"
echo "running processing jobs: $(aws sagemaker list-processing-jobs --status-equals InProgress --query 'ProcessingJobSummaries[].ProcessingJobName' --output text | wc -w | tr -d ' ')"
echo "northstar alarms: $(aws cloudwatch describe-alarms --query 'MetricAlarms[?contains(AlarmName,`northstar`)].AlarmName' --output text | wc -w | tr -d ' ')"
} 2>&1 | tee -a "$OUT"
;;
*)
echo "usage: bash scripts/capture-lab6-evidence.sh window1|window2" >&2
exit 2
;;
esac
