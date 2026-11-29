# -- P3: Glue job failure (pipeline layer) ------------------------------------
# Alarm on the job's state-change EVENT, not on Glue task metrics: a transform
# run that died on an S3 AccessDenied reported numFailedTasks = 0 (handout,
# trap verified 2026-11-18). The task metrics miss driver failures; the event
# does not.

resource "aws_cloudwatch_event_rule" "glue_failure" {
  name        = "northstar-glue-job-failure"
  description = "Glue Job State Change to FAILED, ERROR or TIMEOUT for northstar jobs. Notifies the P3 topic."

  event_pattern = jsonencode({
    source        = ["aws.glue"]
    "detail-type" = ["Glue Job State Change"]
    detail = {
      jobName = [{ prefix = var.glue_job_prefix }]
      state   = ["FAILED", "ERROR", "TIMEOUT"]
    }
  })
}

resource "aws_cloudwatch_event_target" "glue_failure_p3" {
  rule      = aws_cloudwatch_event_rule.glue_failure.name
  target_id = "p3-topic"
  arn       = aws_sns_topic.tier["p3"].arn
}

# The rule above sends the notification. This alarm makes the same condition
# visible as alarm state (dashboard, capture section 10) without paging twice.
resource "aws_cloudwatch_metric_alarm" "p3_glue_failure" {
  alarm_name          = "northstar-p3-glue-job-failed"
  alarm_description   = "P3. A northstar Glue job reached FAILED, ERROR or TIMEOUT. Notification is sent by EventBridge rule northstar-glue-job-failure to the P3 topic; this alarm shows the state."
  namespace           = "AWS/Events"
  metric_name         = "TriggeredRules"
  dimensions          = { RuleName = aws_cloudwatch_event_rule.glue_failure.name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
}
