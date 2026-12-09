# IAM users that are a person or CI, with what each may do.
#
# Managed here: the user, the AWS-managed policies attached to it, and its
# inline policies. Not managed here, on purpose: access keys, console
# passwords and MFA devices. They are secrets or belong to the person, and
# nothing secret may reach the state. They are made by hand (README).
#
# Service users (`backup-wp2021`, `backup-forum2023`, `wordpress-media`) are
# in the stacks of the things they serve.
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

    # Platform maintainer. Console password, no MFA device.
    quantum = {
      aws_managed_policies = ["AdministratorAccess"]
    }

    # Left the company on 2026-09-08. The user was kept, with no password
    # and no keys, and with one inline policy that denies everything
    # (below).
    vivek = {
      aws_managed_policies = []
    }

    # CI. Its access key is used to log in to ECR in eu-west-1. It holds
    # far more than that needs; adopted as it was found.
    gitlab-runner = {
      aws_managed_policies = [
        "AdministratorAccess",
        "AmazonEC2FullAccess",
        "AmazonS3FullAccess",
      ]
    }

    # The infraclaw worker: the virtual machine where requests made to the
    # infraclaw bot in Slack are carried out. It holds this user's access
    # key behind a broker that hands out one-hour sessions. What it may do
    # is the inline policy below, and nothing else.
    infraclaw-worker = {
      aws_managed_policies = []
    }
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

# --- vivek

data "aws_iam_policy_document" "vivek_offboarding_deny" {
  statement {
    sid       = "DenyAllDuringOffboarding"
    effect    = "Deny"
    actions   = ["*"]
    resources = ["*"]
  }
}

resource "aws_iam_user_policy" "vivek_offboarding_deny" {
  name   = "OffboardingDenyAll20260908"
  user   = aws_iam_user.this["vivek"].name
  policy = data.aws_iam_policy_document.vivek_offboarding_deny.json
}

# --- gitlab-runner

# Log in to ECR and push or pull any repository in eu-west-1. This is the
# only thing CI is known to use this user for.
data "aws_iam_policy_document" "gitlab_runner_ecr_login" {
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = ["arn:aws:ecr:eu-west-1:854439639386:repository/*"]
  }
}

resource "aws_iam_user_policy" "gitlab_runner_ecr_login" {
  name   = "ECR_login_policy"
  user   = aws_iam_user.this["gitlab-runner"].name
  policy = data.aws_iam_policy_document.gitlab_runner_ecr_login.json
}

# A build cache bucket. No bucket of this name exists in the account any
# more; the policy is kept as it was found.
data "aws_iam_policy_document" "gitlab_runner_s3_cache" {
  statement {
    actions = [
      "s3:DeleteObject",
      "s3:GetObject",
      "s3:ListBucket",
      "s3:PutObject",
    ]
    resources = [
      "arn:aws:s3:::dash-gitlab-runner-cache",
      "arn:aws:s3:::dash-gitlab-runner-cache/*",
    ]
  }
}

resource "aws_iam_user_policy" "gitlab_runner_s3_cache" {
  name   = "s3_cache_Access"
  user   = aws_iam_user.this["gitlab-runner"].name
  policy = data.aws_iam_policy_document.gitlab_runner_s3_cache.json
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
#     everything the console can do, the testnet reset included; the
#     worker's rules and its kill switch on the console API are what
#     stand in front of that, not this policy.
# Mainnet hosts carry `DashNetwork=mainnet-support`, something else or
# nothing, so the call is refused there. This user cannot write tags.
#
# And one repair (since 2026-12-04, the owner's decision): bringing mainnet
# Insight back when it is down, with more memory if it ran out of memory.
# On 2026-12-03 a dust-spam attack on mainnet made Core on that host run out
# of memory; the host hung at 18:11 UTC, the worker saw it within a quarter
# of an hour and had nothing it could do, and the site stayed down for
# twelve hours until the owner woke up. The repair is stop, change the
# instance type, start. So, on that one instance, named by id:
#   - read its console output (that is where the kernel says it killed a
#     process for memory), stop it and start it;
#   - set its instance type, to the ordinary size and the two above it and
#     to nothing else. `ec2:Attribute/InstanceType` is in the request only
#     when the call sets the instance type, so every other use of
#     ModifyInstanceAttribute (termination protection, security groups,
#     user data, the shutdown behaviour) is refused. The ordinary size is
#     in the list so that a host AWS has no capacity to start larger can be
#     started as it was, not left stopped; making a running host smaller
#     again is not the worker's, and its rules and its tool
#     (`mainnet_host.py` in the infraclaw knowledge base) say so.
#
# The same day the owner added the mainnet quorum list server
# (quorums.mainnet.networks.dash.org; stacks/quorum,
# mainnet-recovery-host.tf) for "start/stop/debug", and debugging for
# Insight. So, on those two instances and no others:
#   - console output, stop and start for the quorum server as well (its
#     size is not the worker's to change);
#   - shell commands through SSM (`AWS-RunShellScript`, which runs as root)
#     on both. That is root on two mainnet hosts that clients depend on:
#     the worker could make Insight answer wrongly or the quorum server
#     hand out a wrong list. The owner chose it so that the worker can find
#     and repair a fault there at night; the worker's rules are what stand
#     in front of misuse, not this policy.
#   - reading the result of a command needs `ssm:GetCommandInvocation`,
#     which cannot be limited to an instance. The worker gets it without
#     `ssm:ListCommands` and `ssm:ListCommandInvocations`, so it can read
#     the output of a command whose id it knows, which is its own.
# No SSH or Instance Connect there, no reboot, no terminate, no tags, no
# security groups, and no other mainnet host (the quorum list's Core
# backend and the DNS seeders among them). Tested from the worker on
# 2026-12-04, with dry runs for everything that would change something.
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

  # Mainnet Insight (stacks/network-services) and the mainnet quorum list
  # server (stacks/quorum). If a host is replaced, its new id goes into
  # every statement below that names the old one.
  statement {
    sid = "StopAndStartTwoMainnetHosts"
    actions = [
      "ec2:GetConsoleOutput",
      "ec2:StartInstances",
      "ec2:StopInstances",
    ]
    resources = [
      "arn:aws:ec2:us-west-2:854439639386:instance/i-073cce4ac3c49b6f6",
      "arn:aws:ec2:us-east-1:854439639386:instance/i-03b4a78195dd8b42e",
    ]
  }

  # SendCommand is authorised on the document and on the instance: both
  # have to be in the list.
  statement {
    sid     = "RunCommandsOnTwoMainnetHosts"
    actions = ["ssm:SendCommand"]
    resources = [
      "arn:aws:ssm:us-west-2::document/AWS-RunShellScript",
      "arn:aws:ssm:us-east-1::document/AWS-RunShellScript",
      "arn:aws:ec2:us-west-2:854439639386:instance/i-073cce4ac3c49b6f6",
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

  statement {
    sid = "ReadCommandResults"
    actions = [
      "ssm:DescribeInstanceInformation",
      "ssm:GetCommandInvocation",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "GiveMainnetInsightMoreMemory"
    actions   = ["ec2:ModifyInstanceAttribute"]
    resources = ["arn:aws:ec2:us-west-2:854439639386:instance/i-073cce4ac3c49b6f6"]

    # 8 GB (the ordinary size), 16 and 32 GB.
    condition {
      test     = "StringEquals"
      variable = "ec2:Attribute/InstanceType"
      values   = ["m7a.large", "m7a.xlarge", "m7a.2xlarge"]
    }
  }
}

# A policy of its own, attached, not an inline one: a user's inline policies
# may hold 2,048 characters in all, and this document is past that since
# the status host's statement (2026-11-26; until then it was the inline
# policy LookAndDevnetLogin).
resource "aws_iam_policy" "infraclaw_worker" {
  name = "infraclaw-worker-look-and-login"
  # The description cannot be changed without replacing the policy, and the
  # name says less than the policy does since 2026-12-04 (mainnet Insight).
  description = "The infraclaw bot's worker: describe and list calls, and Instance Connect logins on devnet hosts, testnet hosts and the status console's host"
  policy      = data.aws_iam_policy_document.infraclaw_worker.json
}

resource "aws_iam_user_policy_attachment" "infraclaw_worker" {
  user       = aws_iam_user.this["infraclaw-worker"].name
  policy_arn = aws_iam_policy.infraclaw_worker.arn
}

output "iam_users" {
  description = "People and CI users, with the AWS-managed policies each holds."
  value       = { for name, u in local.users : name => u.aws_managed_policies }
}
