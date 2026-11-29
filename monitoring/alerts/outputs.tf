output "tier_topic_arns" {
  value = { for k, t in aws_sns_topic.tier : k => t.arn }
}

output "metric_alarm_names" {
  value = concat(
    [aws_cloudwatch_metric_alarm.p1_error_rate.alarm_name],
    [for a in aws_cloudwatch_metric_alarm.latency : a.alarm_name],
    [aws_cloudwatch_metric_alarm.p2_cpu.alarm_name],
    [for a in aws_cloudwatch_metric_alarm.drift : a.alarm_name],
    [aws_cloudwatch_metric_alarm.promotion_window.alarm_name],
    [aws_cloudwatch_metric_alarm.p3_alert_volume_drop.alarm_name],
    [aws_cloudwatch_metric_alarm.p3_glue_failure.alarm_name],
    [aws_cloudwatch_metric_alarm.p4_drift_job_silent.alarm_name],
  )
}

output "composite_alarm_name" {
  value = aws_cloudwatch_composite_alarm.seasonal_drift.alarm_name
}
