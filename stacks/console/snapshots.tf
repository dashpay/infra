# A snapshot of the status host's disk every day, the last seven kept.
#
# The disk is the only place that has the agent's SSH key, the console's
# settings and each devnet's plans and secrets (README.md, "What exists only on
# the status host"). Until January 2027 nothing copied it.
#
# A snapshot is encrypted when its volume is. The disk of the running host is
# not (host.tf), so neither are these, until the host is rebuilt.

resource "aws_iam_role" "snapshots" {
  name        = "dash-status-snapshots"
  description = "Data Lifecycle Manager: daily snapshots of the status host's disk"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "dlm.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.account_id } }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "snapshots" {
  role       = aws_iam_role.snapshots.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSDataLifecycleManagerServiceRole"
}

resource "aws_dlm_lifecycle_policy" "status" {
  description        = "Daily snapshot of the status host disk"
  execution_role_arn = aws_iam_role.snapshots.arn
  state              = "ENABLED"

  policy_details {
    # By instance, not by volume: the disk has no tag, the instance has.
    resource_types = ["INSTANCE"]
    target_tags    = { Name = aws_instance.status.tags["Name"] }

    schedule {
      name = "daily"

      create_rule {
        interval      = 24
        interval_unit = "HOURS"
        times         = ["03:30"]
      }

      retain_rule { count = 7 }

      tags_to_add = { Name = "status-dashboard-daily" }
    }
  }

  depends_on = [aws_iam_role_policy_attachment.snapshots]
}
