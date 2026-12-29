# IAM users, with what each may do.
#
# Managed here: the user, the AWS-managed policies attached to it, and its
# inline policies. Not managed here, on purpose: access keys, console
# passwords and MFA devices. They are secrets or belong to the person, and
# nothing secret may reach the state. They are made by hand (README).
#
# These three are all the users the account has. `quantum`, `vivek` and
# `gitlab-runner`, which were here, and the service users `backup-wp2021`,
# `backup-forum2023` (stack `storage`) and `wordpress-media` (stack `web`)
# were deleted on 2026-12-14. A new user needs a reason that a role cannot
# serve: CI gets a role through the GitHub Actions identity provider
# (github-oidc.tf), a host gets an instance role.
#
# Removing a user from this map deletes the user. AWS refuses that while the
# user still has access keys, a password or an MFA device: remove those by
# hand first.

locals {
  users = {
    # Head of infrastructure. Console password with MFA, and access keys.
    # This is also the user this repository is applied with, so a mistake in
    # this entry can lock Terraform out of the account.
    daniel = {
      aws_managed_policies = ["AdministratorAccess"]
    }

    # The infraclaw worker: the virtual machine where requests made to the
    # infraclaw bot in Slack are carried out. It holds this user's access
    # key behind a broker that hands out one-hour sessions. What it may do
    # is the inline policy below, and nothing else.
    infraclaw-worker = {
      aws_managed_policies = []
    }

    # Reads the account's activity log and the Organization's costs, and
    # nothing else (aws-watch.tf). A user and not a role because what uses
    # it runs outside AWS.
    infraclaw-aws-watch = {
      aws_managed_policies = []
    }
  }

  # The policies written in this stack, by the user that holds them.
  user_own_policies = {
    infraclaw-worker    = [aws_iam_policy.infraclaw_worker.arn]
    infraclaw-aws-watch = [aws_iam_policy.aws_watch.arn]
  }

  user_policy_attachments = merge([
    for user, u in local.users : {
      for policy in u.aws_managed_policies : "${user}/${policy}" => {
        user   = user
        policy = policy
      }
    }
  ]...)
}

resource "aws_iam_user" "this" {
  for_each = local.users

  name = each.key

  lifecycle {
    # The IAM console keeps the description of an access key as a tag on the
    # user, with the key's id as the tag's name. Access keys are not managed
    # here, so neither are their descriptions: writing them down would put
    # key ids in this repository, and leaving them out would delete them.
    ignore_changes = [tags]
  }
}

resource "aws_iam_user_policy_attachment" "this" {
  for_each = local.user_policy_attachments

  user       = aws_iam_user.this[each.value.user].name
  policy_arn = "arn:aws:iam::aws:policy/${each.value.policy}"
}

# What each user holds is what is written in this file and nothing more: a
# policy attached to a user by hand, or an inline policy put on one, shows
# in the next plan as something to remove. Without these two resources a
# plan says "No changes" while a user carries a policy nobody here wrote,
# which is how somebody who once had administrator rights would keep them.
resource "aws_iam_user_policy_attachments_exclusive" "this" {
  for_each = local.users

  user_name = aws_iam_user.this[each.key].name
  policy_arns = concat(
    [for policy in each.value.aws_managed_policies : "arn:aws:iam::aws:policy/${policy}"],
    lookup(local.user_own_policies, each.key, []),
  )

  depends_on = [
    aws_iam_user_policy_attachment.this,
    aws_iam_user_policy_attachment.infraclaw_worker,
    aws_iam_user_policy_attachment.aws_watch,
  ]
}

# No user here has an inline policy.
resource "aws_iam_user_policies_exclusive" "this" {
  for_each = local.users

  user_name    = aws_iam_user.this[each.key].name
  policy_names = []
}

# --- infraclaw-worker

# Two things: look, and log in to devnet and testnet hosts and the status
# console's host.
#
# Looking is a short list of describe and list calls, written out so that
# nothing with a secret in it is included: no instance user data
# (`ec2:DescribeInstanceAttribute`), no S3 objects, no parameters, no
# secrets, no function code or configuration. Do not replace the list with
# an AWS-managed read-only policy; those read S3 objects and more.
#
# Logging in is EC2 Instance Connect as `ubuntu`, on three kinds of host:
#   - instances whose `DashNetwork` tag starts with `devnet-`. The status
#     console puts that tag on every host of a devnet it creates.
#   - instances tagged `DashNetwork=testnet`: the whole testnet fleet,
#     the wallet node included (since 2026-11-26, the owner's decision:
#     the bot should be able to operate testnet without him, and testnet
#     funds are not to be gated strongly).
#   - the status console's host, by instance id (same date: so that the
#     bot can deploy the console). `ubuntu` has sudo there, so this is
#     everything the console can do, the testnet reset included.
# Mainnet hosts carry `DashNetwork=mainnet-support`, something else or
# nothing, so the call is refused there. This user cannot write tags.
#
# One mainnet host by id, since 2026-12-04 (the owner's decision, for
# "start/stop/debug"): the mainnet quorum list server
# (quorums.mainnet.networks.dash.org; stacks/quorum,
# mainnet-recovery-host.tf). On that instance and no other:
#   - console output, stop and start (its size is not the worker's to
#     change);
#   - shell commands through SSM (`AWS-RunShellScript`, which runs as
#     root). That is root on a mainnet host that clients depend on: it
#     could be made to hand out a wrong list.
#   - reading the result of a command needs `ssm:GetCommandInvocation`,
#     which cannot be limited to an instance. The worker gets it without
#     `ssm:ListCommands` and `ssm:ListCommandInvocations`, so it can read
#     the output of a command whose id it knows, which is its own.
# No SSH or Instance Connect there, no reboot, no terminate, no tags, no
# security groups, and no other mainnet host (the quorum list's Core
# backend and the DNS seeders among them).
#
# Mainnet Insight is not in this policy. From 2026-12-04 to December 2026
# the worker could stop, start and enlarge the Insight host and run
# commands on it (after the outage of 2026-12-03, when Core ran out of
# memory there). The statements named the host by id; that host was
# replaced on 2026-12-11 and is stopped (stacks/network-services,
# insight.tf), so they reached nothing that serves, and they are gone. If
# the worker is to repair Insight again, the serving host's id goes into
# statements like the two for the quorum server below.
#
# This policy is the outer limit of what the worker's key can do. What the
# worker is expected to do inside it is not written here.
#
# And the two Platform Explorer hosts (stacks/network-services,
# explorer.tf; since 2026-12-09, the owner's decision: "the worker VM
# needs access to both"). The worker keeps the Explorer sites updated with
# every network upgrade. It did that on two DigitalOcean droplets, where
# it had a login with sudo; these hosts replace them, and SSM is the only
# way in. So, on those two instances:
#   - shell commands through SSM, as root. One of the two is a mainnet
#     host: a full node that serves only the Explorer beside it, not a
#     masternode and nothing other services depend on;
#   - writing objects under `transfer/` in the Explorer's bucket, which is
#     how an image or a frontend build gets to a host (the host reads it
#     with its own role). Writing only: the worker cannot read the bucket,
#     and the database dumps under `dumps/` are the hosts' own.
# No stop or start, no instance type, no tags.
#
# And the host that serves www.dash.org (since 2026-12-29, the owner's
# decision, the evening the site moved to it: "if ... the server starts
# overloaded, add standing instructions to increase the size of the
# node"). It is made by dashpay/dash-platform-website, not here. On that
# one instance:
#   - stop and start;
#   - set its instance type to t4g.medium (the size it has today),
#     t4g.large or t4g.xlarge and to nothing else. `ec2:Attribute/InstanceType` is in the request only when the
#     call sets the instance type, so every other use of
#     ModifyInstanceAttribute (termination protection, security groups,
#     user data) is refused. Today's size is in the list so that a
#     host AWS has no capacity to start larger can be started as it was,
#     not left stopped; making a running host smaller again is not the
#     worker's, and its rules say so.
# No login there, no SSM, no reboot, no terminate. When the worker may use
# this is in its own rules; its alarms are in stacks/web
# (website-server-alarms.tf).
data "aws_iam_policy_document" "infraclaw_worker" {
  statement {
    sid = "Look"
    actions = [
      "autoscaling:DescribeAutoScalingGroups",
      "cloudfront:ListDistributions",
      "cloudwatch:DescribeAlarms",
      "cloudwatch:GetMetricData",
      "cloudwatch:GetMetricStatistics",
      "cloudwatch:ListMetrics",
      "ec2:DescribeAddresses",
      "ec2:DescribeAvailabilityZones",
      "ec2:DescribeImages",
      "ec2:DescribeInstanceStatus",
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeInstances",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeRegions",
      "ec2:DescribeRouteTables",
      "ec2:DescribeSecurityGroupRules",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeSnapshots",
      "ec2:DescribeSubnets",
      "ec2:DescribeTags",
      "ec2:DescribeVolumeStatus",
      "ec2:DescribeVolumes",
      "ec2:DescribeVpcs",
      "elasticloadbalancing:DescribeListeners",
      "elasticloadbalancing:DescribeLoadBalancers",
      "elasticloadbalancing:DescribeRules",
      "elasticloadbalancing:DescribeTargetGroups",
      "elasticloadbalancing:DescribeTargetHealth",
      "route53:ListHostedZones",
      "route53:ListResourceRecordSets",
      "s3:GetBucketLocation",
      "s3:ListAllMyBuckets",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "LogInToDevnetAndTestnetHosts"
    actions   = ["ec2-instance-connect:SendSSHPublicKey"]
    resources = ["arn:aws:ec2:*:854439639386:instance/*"]

    condition {
      test     = "StringLike"
      variable = "aws:ResourceTag/DashNetwork"
      values   = ["devnet-*", "testnet"]
    }

    condition {
      test     = "StringEquals"
      variable = "ec2:osuser"
      values   = ["ubuntu"]
    }
  }

  # The status console's host (stacks/console). It has no DashNetwork tag,
  # so it is named. If the host is replaced, its new id goes here.
  statement {
    sid       = "LogInToStatusHost"
    actions   = ["ec2-instance-connect:SendSSHPublicKey"]
    resources = ["arn:aws:ec2:us-west-2:854439639386:instance/i-0089435363e96c711"]

    condition {
      test     = "StringEquals"
      variable = "ec2:osuser"
      values   = ["ubuntu"]
    }
  }

  # The mainnet quorum list server (stacks/quorum). If the host is replaced,
  # its new id goes into both statements below.
  statement {
    sid = "StopAndStartMainnetQuorumServer"
    actions = [
      "ec2:GetConsoleOutput",
      "ec2:StartInstances",
      "ec2:StopInstances",
    ]
    resources = [
      "arn:aws:ec2:us-east-1:854439639386:instance/i-03b4a78195dd8b42e",
    ]
  }

  # SendCommand is authorised on the document and on the instance: both
  # have to be in the list.
  statement {
    sid     = "RunCommandsOnMainnetQuorumServer"
    actions = ["ssm:SendCommand"]
    resources = [
      "arn:aws:ssm:us-east-1::document/AWS-RunShellScript",
      "arn:aws:ec2:us-east-1:854439639386:instance/i-03b4a78195dd8b42e",
    ]
  }

  # The Platform Explorer hosts (stacks/network-services). If a host is
  # replaced, its new id goes here. The document is the same one as above;
  # it is named again so that this statement stands by itself.
  statement {
    sid     = "RunCommandsOnExplorerHosts"
    actions = ["ssm:SendCommand"]
    resources = [
      "arn:aws:ssm:us-west-2::document/AWS-RunShellScript",
      "arn:aws:ec2:us-west-2:854439639386:instance/i-04e1a11a3cc2be1db",
      "arn:aws:ec2:us-west-2:854439639386:instance/i-0b9b8a7e9df45cf5d",
    ]
  }

  statement {
    sid = "HandFilesToExplorerHosts"
    actions = [
      "s3:AbortMultipartUpload",
      "s3:PutObject",
    ]
    resources = ["arn:aws:s3:::dash-platform-explorer-backups-854439639386/transfer/*"]
  }

  # The host that serves www.dash.org. If it is replaced, its new id goes
  # into both statements, and into stacks/web/website-server-alarms.tf.
  statement {
    sid = "StopAndStartWebsiteServer"
    actions = [
      "ec2:StartInstances",
      "ec2:StopInstances",
    ]
    resources = ["arn:aws:ec2:us-west-2:854439639386:instance/i-04bb119eb325e3f73"]
  }

  statement {
    sid       = "EnlargeWebsiteServer"
    actions   = ["ec2:ModifyInstanceAttribute"]
    resources = ["arn:aws:ec2:us-west-2:854439639386:instance/i-04bb119eb325e3f73"]

    # 4 GB (today's size), 8 GB with the same two processors, 16 GB with four.
    condition {
      test     = "StringEquals"
      variable = "ec2:Attribute/InstanceType"
      values   = ["t4g.medium", "t4g.large", "t4g.xlarge"]
    }
  }

  statement {
    sid = "ReadCommandResults"
    actions = [
      "ssm:DescribeInstanceInformation",
      "ssm:GetCommandInvocation",
    ]
    resources = ["*"]
  }
}

# A policy of its own, attached, not an inline one: a user's inline policies
# may hold 2,048 characters in all, and this document is past that since
# the status host's statement (2026-11-26; until then it was the inline
# policy LookAndDevnetLogin).
resource "aws_iam_policy" "infraclaw_worker" {
  name = "infraclaw-worker-look-and-login"
  # The description cannot be changed without replacing the policy, and the
  # name says less than the policy does since 2026-12-04 (the mainnet
  # quorum list server, then the Explorer hosts).
  description = "The infraclaw bot's worker: describe and list calls, and Instance Connect logins on devnet hosts, testnet hosts and the status console's host"
  policy      = data.aws_iam_policy_document.infraclaw_worker.json
}

resource "aws_iam_user_policy_attachment" "infraclaw_worker" {
  user       = aws_iam_user.this["infraclaw-worker"].name
  policy_arn = aws_iam_policy.infraclaw_worker.arn
}

output "iam_users" {
  description = "The account's users, with the AWS-managed policies each holds."
  value       = { for name, u in local.users : name => u.aws_managed_policies }
}
