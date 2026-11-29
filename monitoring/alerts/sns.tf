# Escalation: one SNS topic per severity tier. Every alarm sends to exactly one
# tier topic, so changing who is paged for a tier is one subscription change, not
# an edit to every alarm. Integrations that do not exist in the course account
# (PagerDuty, Slack, the ticket queue) are documented in README.md.

locals {
  tiers = {
    p1 = "P1 critical: wake on-call and page the engineering manager"
    p2 = "P2 high: page on-call"
    p3 = "P3 medium: Slack ml-alerts channel and a ticket"
    p4 = "P4 low: ticket only"
  }
}

resource "aws_sns_topic" "tier" {
  for_each     = local.tiers
  name         = "northstar-alerts-${each.key}"
  display_name = "NorthStar ${upper(each.key)}"
  tags         = { Escalation = each.value }
}

resource "aws_sns_topic_subscription" "p1_email" {
  count     = var.p1_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.tier["p1"].arn
  protocol  = "email"
  endpoint  = var.p1_email
}

# The Glue failure rule (glue_failure.tf) publishes straight to the P3 topic.
data "aws_iam_policy_document" "p3_allow_eventbridge" {
  statement {
    sid       = "AllowAccountOwner"
    actions   = ["SNS:Publish", "SNS:Subscribe", "SNS:GetTopicAttributes", "SNS:SetTopicAttributes"]
    resources = [aws_sns_topic.tier["p3"].arn]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid       = "AllowEventBridgeGlueFailureRule"
    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.tier["p3"].arn]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.glue_failure.arn]
    }
  }
}

resource "aws_sns_topic_policy" "p3" {
  arn    = aws_sns_topic.tier["p3"].arn
  policy = data.aws_iam_policy_document.p3_allow_eventbridge.json
}

data "aws_caller_identity" "current" {}
