# Alarms on the host of the website tool that serves www.dash.org since
# 2026-12-29 (and dash.dev, dashfoundation.io, and the way to the forum).
# The host itself is not in this repository (dashpay/dash-platform-website
# makes it); if it is replaced, its new id goes here and into the two
# statements for it in stacks/account/iam-users.tf.
#
# Nothing is notified from here: there is no SNS topic and no action. The
# status console reads every alarm of the account every five minutes and
# opens an incident for one that is in ALARM. The names are used there (a
# row of the Remediation page can name an alarm), so they are not changed
# without changing that row.
#
# The host has basic monitoring, one CPU figure every five minutes, which is
# why the period is 300 seconds. Memory is not here: EC2 does not report it,
# and the host has neither the CloudWatch agent nor an instance profile.
#
# While the host is stopped (to be enlarged, say) there is no data, and the
# alarms go to INSUFFICIENT_DATA, which opens nothing.

locals {
  website_server_id = "i-04bb119eb325e3f73" # platform-website-mainnet

  website_server_alarms = {
    platform-website-mainnet-cpu-high = {
      description = "CPU of the dash.org website host above 80% for ten minutes"
      metric      = "CPUUtilization"
      comparison  = "GreaterThanThreshold"
      threshold   = 80
    }

    # The host is a burstable type (t4g). With no credits left it goes on at
    # full speed and is billed for it, or is slowed down, depending on its
    # credit setting; either way it is too small for its load by then.
    platform-website-mainnet-cpu-credits-low = {
      description = "CPU credits of the dash.org website host under 60 for ten minutes"
      metric      = "CPUCreditBalance"
      comparison  = "LessThanThreshold"
      threshold   = 60
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "website_server" {
  for_each = local.website_server_alarms

  alarm_name          = each.key
  alarm_description   = each.value.description
  namespace           = "AWS/EC2"
  metric_name         = each.value.metric
  dimensions          = { InstanceId = local.website_server_id }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  comparison_operator = each.value.comparison
  threshold           = each.value.threshold
  treat_missing_data  = "missing"
}
