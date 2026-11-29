# CloudWatch alarms for the NorthStar churn model (Lab 6 Task 3).
#
# Every alarm name contains "northstar": capture section 10 and
# scripts/teardown-lab6.sh both find alarms by that string.
#
# Units and traps this file is written around (Lab 6 handout, "Traps"):
#   * ModelLatency is MICROSECONDS. 200 ms = 200000, 500 ms = 500000.
#   * The first request after a deploy takes ~24,000 us (cold start), and the
#     first CPU datapoint after InService is junk (1,101% on the reference run).
#     Nothing below pages on a single datapoint.
#   * CPUUtilization is summed across cores (0-200% on 2 vCPUs). The CPU alarm
#     divides by the vCPU count, so 80 means 80% of the whole machine.
#   * Descriptions are plain ASCII: some AWS APIs reject non-ASCII characters.

locals {
  ep     = var.endpoint_name
  topics = { for k, t in aws_sns_topic.tier : k => t.arn }
  ids    = { for v in var.variants : v => replace(v, "-", "_") }
}

# -- P1: endpoint error rate -------------------------------------------------
resource "aws_cloudwatch_metric_alarm" "p1_error_rate" {
  alarm_name          = "northstar-p1-endpoint-5xx-rate"
  alarm_description   = "P1. More than 5% of requests to ${local.ep} returned 5XX for 5 consecutive minutes. Availability SLO burn. Runbook: docs/lab6-runbook.md."
  comparison_operator = "GreaterThanThreshold"
  threshold           = 5
  evaluation_periods  = 5
  datapoints_to_alarm = 5
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.topics["p1"]]
  ok_actions          = [local.topics["p1"]]

  dynamic "metric_query" {
    for_each = local.ids
    content {
      id = "err_${metric_query.value}"
      metric {
        namespace   = "AWS/SageMaker"
        metric_name = "Invocation5XXErrors"
        dimensions  = { EndpointName = local.ep, VariantName = metric_query.key }
        period      = 60
        stat        = "Sum"
      }
    }
  }

  dynamic "metric_query" {
    for_each = local.ids
    content {
      id = "inv_${metric_query.value}"
      metric {
        namespace   = "AWS/SageMaker"
        metric_name = "Invocations"
        dimensions  = { EndpointName = local.ep, VariantName = metric_query.key }
        period      = 60
        stat        = "Sum"
      }
    }
  }

  metric_query {
    id          = "err"
    expression  = join(" + ", [for v in values(local.ids) : "FILL(err_${v}, 0)"])
    return_data = false
  }

  metric_query {
    id          = "inv"
    expression  = join(" + ", [for v in values(local.ids) : "FILL(inv_${v}, 0)"])
    return_data = false
  }

  metric_query {
    id          = "rate"
    expression  = "IF(inv > 0, 100 * err / inv, 0)"
    label       = "5XX error rate (%)"
    return_data = true
  }
}

# -- P1 / P2: p95 latency, worst variant -------------------------------------
locals {
  latency_alarms = {
    p1 = {
      name      = "northstar-p1-latency-p95-500ms"
      threshold = 500000 # 500 ms in MICROSECONDS
      period    = 60
      evals     = 5
      text      = "P1. p95 ModelLatency above 500 ms (500000 us) for 5 consecutive minutes on the worst variant. Runbook B (latency spike)."
    }
    p2 = {
      name      = "northstar-p2-latency-p95-200ms"
      threshold = 200000 # 200 ms in MICROSECONDS
      period    = 300
      evals     = 3
      text      = "P2. p95 ModelLatency above 200 ms (200000 us) for three 5-minute periods. Steady state is ~4,150 us; cold start ~24,000 us does not trip this."
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "latency" {
  for_each            = local.latency_alarms
  alarm_name          = each.value.name
  alarm_description   = each.value.text
  comparison_operator = "GreaterThanThreshold"
  threshold           = each.value.threshold
  evaluation_periods  = each.value.evals
  datapoints_to_alarm = each.value.evals
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.topics[each.key]]
  ok_actions          = [local.topics[each.key]]

  dynamic "metric_query" {
    for_each = local.ids
    content {
      id = "lat_${metric_query.value}"
      metric {
        namespace   = "AWS/SageMaker"
        metric_name = "ModelLatency"
        dimensions  = { EndpointName = local.ep, VariantName = metric_query.key }
        period      = each.value.period
        stat        = "p95"
        unit        = "Microseconds"
      }
    }
  }

  metric_query {
    id          = "worst"
    expression  = "MAX([${join(", ", [for v in values(local.ids) : "lat_${v}"])}])"
    label       = "p95 ModelLatency, worst variant (us)"
    return_data = true
  }
}

# -- P2: CPU, as a share of the whole machine --------------------------------
resource "aws_cloudwatch_metric_alarm" "p2_cpu" {
  alarm_name          = "northstar-p2-cpu-over-80pct-of-machine"
  alarm_description   = "P2. Worst variant above 80% of the whole instance (CPUUtilization / ${var.vcpus_per_instance} vCPUs) for three 5-minute periods. The raw metric sums cores, so raw 80 would be 40% of the machine."
  comparison_operator = "GreaterThanThreshold"
  threshold           = 80
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.topics["p2"]]
  ok_actions          = [local.topics["p2"]]

  dynamic "metric_query" {
    for_each = local.ids
    content {
      id = "cpu_${metric_query.value}"
      metric {
        namespace   = "/aws/sagemaker/Endpoints"
        metric_name = "CPUUtilization"
        dimensions  = { EndpointName = local.ep, VariantName = metric_query.key }
        period      = 300
        stat        = "Average"
      }
    }
  }

  metric_query {
    id          = "machine_pct"
    expression  = "MAX([${join(", ", [for v in values(local.ids) : "cpu_${v}"])}]) / ${var.vcpus_per_instance}"
    label       = "CPU, % of whole instance (worst variant)"
    return_data = true
  }
}

# -- P3: data drift (per-feature metrics from monitoring/publish_metrics.py) --
locals {
  drift_groups = {
    core     = var.core_drift_features
    seasonal = var.seasonal_drift_features
  }
}

resource "aws_cloudwatch_metric_alarm" "drift" {
  for_each            = local.drift_groups
  alarm_name          = "northstar-p3-drift-${each.key}-features"
  alarm_description   = each.key == "core" ? "P3. Evidently drift job flagged a core feature (${join(", ", each.value)}). Never suppressed. Runbook A (data drift)." : "P3. Evidently drift job flagged a seasonal feature (${join(", ", each.value)}). No actions of its own: it notifies through the composite alarm, which is suppressed during promotion windows."
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  # Core features notify directly. Seasonal ones notify only via the composite.
  alarm_actions = each.key == "core" ? [local.topics["p3"]] : []

  dynamic "metric_query" {
    for_each = { for f in each.value : f => replace(f, "-", "_") }
    content {
      id = "f_${metric_query.value}"
      metric {
        namespace   = var.metric_namespace
        metric_name = "FeatureDrift"
        dimensions  = { EndpointName = local.ep, Feature = metric_query.key }
        period      = 3600
        stat        = "Maximum"
      }
    }
  }

  metric_query {
    id          = "any_drift"
    expression  = "MAX([${join(", ", [for f in each.value : "f_${f}"])}])"
    label       = "Any ${each.key} feature drifted (0/1)"
    return_data = true
  }
}

# -- Suppression rule: promotion windows silence seasonal drift --------------
# Marketing's promotion calendar publishes PromotionWindowActive = 1 each hour
# a declared promotion runs (Black Friday, holiday, clearance). While this alarm
# is in ALARM, the composite below holds its actions.
resource "aws_cloudwatch_metric_alarm" "promotion_window" {
  alarm_name          = "northstar-suppressor-promotion-window-active"
  alarm_description   = "Suppressor, not an alert. In ALARM while a declared promotion window is active; holds the actions of northstar-p3-drift-seasonal-composite. No actions."
  namespace           = var.metric_namespace
  metric_name         = "PromotionWindowActive"
  statistic           = "Maximum"
  period              = 3600
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
}

resource "aws_cloudwatch_composite_alarm" "seasonal_drift" {
  alarm_name        = "northstar-p3-drift-seasonal-composite"
  alarm_description = "P3. Seasonal-feature drift, except during declared promotion windows, when this drift is expected (runbook section 1.2)."
  alarm_rule        = "ALARM(\"${aws_cloudwatch_metric_alarm.drift["seasonal"].alarm_name}\")"
  alarm_actions     = [local.topics["p3"]]

  actions_suppressor {
    alarm            = aws_cloudwatch_metric_alarm.promotion_window.alarm_name
    wait_period      = 120  # suppressor must reach ALARM within 2 min of the drift alarm
    extension_period = 3600 # stay quiet for 1 h after the promotion ends
  }
}

# -- P3: business layer, churn alert volume vs 7-day average ------------------
# The publisher computes the % change against the trailing 7-day average itself:
# an alarm cannot mix a 1-day and a 7-day period, and ANOMALY_DETECTION_BAND
# leaves an orphaned detector behind on teardown.
resource "aws_cloudwatch_metric_alarm" "p3_alert_volume_drop" {
  alarm_name          = "northstar-p3-churn-alert-volume-drop-30pct"
  alarm_description   = "P3. Daily churn alert volume fell more than 30% below its trailing 7-day average. Either churn risk really fell or scoring or upstream data broke."
  namespace           = var.metric_namespace
  metric_name         = "ChurnAlertVolumeChangePct"
  dimensions          = { EndpointName = local.ep }
  statistic           = "Minimum"
  period              = 86400
  evaluation_periods  = 1
  comparison_operator = "LessThanThreshold"
  threshold           = -30
  treat_missing_data  = "notBreaching"
  alarm_actions       = [local.topics["p3"]]
}

# -- P4: the drift job stopped reporting --------------------------------------
resource "aws_cloudwatch_metric_alarm" "p4_drift_job_silent" {
  alarm_name          = "northstar-p4-drift-job-silent-24h"
  alarm_description   = "P4. No DriftDetected datapoint for 24 hours: the drift job or the publisher stopped running, so drift would go unseen. Missing data counts as breaching."
  namespace           = var.metric_namespace
  metric_name         = "DriftDetected"
  dimensions          = { EndpointName = local.ep }
  statistic           = "SampleCount"
  period              = 3600
  evaluation_periods  = 24
  datapoints_to_alarm = 24
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"
  alarm_actions       = [local.topics["p4"]]
}
