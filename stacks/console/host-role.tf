# The status host's role, `dash-status-server`.
#
# The console's agent container is the process that is meant to use it.
# Nothing enforces that: the instance allows two metadata hops (host.tf), so
# every container on the host, the public web container included, can reach
# the metadata service and read this role's credentials (checked 2026-11-21:
# all five containers get an IMDSv2 token). The host has no firewall rule
# against it and the containers' network is defined in `dashpay/status`, not
# here. Until that is fixed there, treat a compromise of any container on the
# host as a compromise of this role. The role is what lets the agent find
# hosts, get its SSH key onto them, keep the engine's records, and build and
# remove console devnets. It is the console's whole reach into AWS, so it is
# written out in full here, exactly as it was found on 2026-11-20.
#
# The two policies come from `dashpay/status`: `status-agent` was put on the
# role by hand as the console grew, and `status-inventory` is
# `deploy/iam/status-inventory.json` there (the live copy has the same
# actions split over three statements). Neither is applied by the console's
# deploy; a change in that repository has to be made here too.

resource "aws_iam_role" "status_server" {
  name        = "dash-status-server"
  description = "status.testnet.networks.dash.org agent: discovery, SSH key provisioning, dashnet journal"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_instance_profile" "status_server" {
  name = "dash-status-server"
  role = aws_iam_role.status_server.name
}

locals {
  # Shorthand for the ARNs the agent's policy is scoped to.
  ec2_arn = "arn:aws:ec2:${local.region}:${local.account_id}"

  # The engine keys its table by "<account>/<region>/<network>".
  journal_key_prefix = "${local.account_id}/${local.region}"

  # Everything dash-network-go creates carries this tag, and the agent may
  # only stop, change or delete what carries it.
  devnet_owned = {
    StringEquals = { "aws:ResourceTag/dashnet:managed-by" = "dash-network-go" }
  }
}

resource "aws_iam_role_policy" "status_agent" {
  name = "status-agent"
  role = aws_iam_role.status_server.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # --- Every network: find the hosts and reach them ---------------------

      {
        Sid       = "Discover"
        Effect    = "Allow"
        Action    = ["ec2:DescribeInstances", "ec2:GetConsoleOutput"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:RequestedRegion" = local.region } }
      },

      # The agent pushes its SSH key through EC2 Instance Connect to a host
      # that does not have it yet. Console devnets are not in this list:
      # their hosts are launched with the key pair `dash-status-agent`.
      #
      # No mainnet host is in it either. Until December 2026 the role could
      # also push a key to the hosts tagged `mainnet-support` and to
      # dn-mainnet-support-seed-1, which made every container on the status
      # host (see the note at the top of this file) a way on to mainnet
      # hosts as `ubuntu`. In the 90 days to 2026-12-26 the agent used that
      # on one day, 2026-09-28, the first of those 90, and its key has been
      # on those hosts since. A person puts the agent's key on such a host
      # by hand when the agent gets a new key, or when one of those hosts is
      # rebuilt or another is added.
      {
        Sid      = "InstanceConnect"
        Effect   = "Allow"
        Action   = "ec2-instance-connect:SendSSHPublicKey"
        Resource = "${local.ec2_arn}:instance/*"
        Condition = {
          StringEquals = { "ec2:osuser" = "ubuntu" }
          "ForAnyValue:StringEquals" = {
            "aws:ResourceTag/DashNetwork" = ["testnet", "devnet-moutai"]
          }
        }
      },

      # --- The engine's records (state-table.tf) ----------------------------

      {
        Sid      = "JournalTable"
        Effect   = "Allow"
        Action   = ["dynamodb:DescribeTable"]
        Resource = aws_dynamodb_table.managed_state.arn
      },
      {
        Sid      = "JournalItems"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem"]
        Resource = aws_dynamodb_table.managed_state.arn
        Condition = {
          "ForAllValues:StringEquals" = {
            "dynamodb:LeadingKeys" = [
              "${local.journal_key_prefix}/testnet",
              "${local.journal_key_prefix}/devnet-moutai",
            ]
          }
        }
      },
      {
        Sid      = "DevnetJournal"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem"]
        Resource = aws_dynamodb_table.managed_state.arn
        Condition = {
          "ForAllValues:StringLike" = {
            "dynamodb:LeadingKeys" = ["${local.journal_key_prefix}/devnet-*"]
          }
        }
      },

      # --- Console devnets: build ------------------------------------------

      {
        Sid    = "DevnetDescribe"
        Effect = "Allow"
        Action = [
          "ec2:DescribeSubnets",
          "ec2:DescribeSecurityGroups",
          "ec2:DescribeKeyPairs",
          "ec2:DescribeImages",
          "ec2:DescribeInstanceTypes",
          "ec2:DescribeAddresses",
          "ec2:DescribeIpamPools",
          "ec2:DescribeVolumes",
          "ec2:DescribeVpcs",
        ]
        Resource  = "*"
        Condition = { StringEquals = { "aws:RequestedRegion" = local.region } }
      },
      {
        Sid      = "UbuntuAmiLookup"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter"]
        Resource = "arn:aws:ssm:${local.region}::parameter/aws/service/canonical/ubuntu/server/*"
      },

      # Instances may be launched only into the devnet subnet and with the
      # devnet security group (devnets.tf). This is what keeps the console
      # from launching anything anywhere else. The key pair is limited only
      # when the request names one: the agent's key pair is the only one
      # allowed, but a launch with no KeyName passes this statement too.
      {
        Sid    = "DevnetLaunchPlacement"
        Effect = "Allow"
        Action = "ec2:RunInstances"
        Resource = [
          aws_subnet.devnets.arn,
          aws_security_group.devnet_nodes.arn,
          aws_key_pair.status_agent.arn,
          "arn:aws:ec2:${local.region}::image/*",
          "${local.ec2_arn}:network-interface/*",
        ]
      },
      # The instance and its volume are two statements, because the size
      # limit is a condition only the instance has: EC2 authorises a launch
      # once for each resource, and a condition on a key that a resource
      # does not carry refuses that resource.
      #
      # Sizes: the burstable general-purpose families and nothing else. In
      # the 90 days to 2026-12-26 the console launched t4g.medium and
      # t3.large only. Without the limit, whoever holds this role could
      # launch the largest GPU instances the account's quota allows, in any
      # number, on the account's bill. A devnet that needs another family
      # needs it added here first.
      {
        Sid      = "DevnetLaunchOwnedInstance"
        Effect   = "Allow"
        Action   = "ec2:RunInstances"
        Resource = ["${local.ec2_arn}:instance/*"]
        Condition = {
          StringEquals = { "aws:RequestTag/dashnet:managed-by" = "dash-network-go" }
          StringLike   = { "ec2:InstanceType" = ["t3.*", "t3a.*", "t4g.*"] }
        }
      },
      {
        Sid       = "DevnetLaunchOwnedVolume"
        Effect    = "Allow"
        Action    = "ec2:RunInstances"
        Resource  = ["${local.ec2_arn}:volume/*"]
        Condition = { StringEquals = { "aws:RequestTag/dashnet:managed-by" = "dash-network-go" } }
      },
      {
        Sid    = "DevnetTagOnCreate"
        Effect = "Allow"
        Action = "ec2:CreateTags"
        Resource = [
          "${local.ec2_arn}:instance/*",
          "${local.ec2_arn}:volume/*",
          "${local.ec2_arn}:network-interface/*",
          "${local.ec2_arn}:elastic-ip/*",
        ]
        Condition = { StringEquals = { "ec2:CreateAction" = ["RunInstances", "AllocateAddress"] } }
      },
      {
        Sid    = "DevnetTagOwned"
        Effect = "Allow"
        Action = "ec2:CreateTags"
        Resource = [
          "${local.ec2_arn}:instance/*",
          "${local.ec2_arn}:volume/*",
          "${local.ec2_arn}:elastic-ip/*",
        ]
        Condition = local.devnet_owned
      },

      # --- Console devnets: addresses from the owned pool -------------------

      {
        Sid      = "DevnetIpamAllocation"
        Effect   = "Allow"
        Action   = ["ec2:AllocateIpamPoolCidr", "ec2:ReleaseIpamPoolAllocation", "ec2:GetIpamPoolAllocations"]
        Resource = data.aws_vpc_ipam_pool.owned.arn
      },
      # An address must carry the ownership tag from the moment it exists, so
      # the agent can always release what it allocated. dash-network-go sends
      # the tags in AllocateAddress itself (internal/provision/ipam.go), as an
      # elastic-ip tag specification.
      #
      # AllocateAddress with IpamPoolId is authorised twice: on the new
      # elastic-ip and on the IPAM pool it comes from. EC2 puts the request's
      # tags in the context only for the resource being tagged, so a tag
      # condition never matches the pool. Like RunInstances above: the address
      # is limited by tag, the pool by ARN. With the tag condition on "*"
      # (2026-11-21 to now) the pool half was refused and console devnet
      # creation stopped at its first IPAM address (devnet-humid, 2026-11-26).
      #
      # The pool is not limited here: AllocateAddress could also take an
      # address from Amazon's pool, which involves no pool resource.
      # dash-network-go only ever asks the owned IPAM pool (IpamPoolId); the
      # statements above are what limit the pool calls to that pool.
      {
        Sid       = "DevnetAddresses"
        Effect    = "Allow"
        Action    = ["ec2:AllocateAddress"]
        Resource  = ["${local.ec2_arn}:elastic-ip/*"]
        Condition = { StringEquals = { "aws:RequestTag/dashnet:managed-by" = "dash-network-go" } }
      },
      {
        Sid      = "DevnetAddressPool"
        Effect   = "Allow"
        Action   = ["ec2:AllocateAddress"]
        Resource = data.aws_vpc_ipam_pool.owned.arn
      },
      {
        Sid       = "DevnetAddressesOwned"
        Effect    = "Allow"
        Action    = ["ec2:AssociateAddress", "ec2:DisassociateAddress", "ec2:ReleaseAddress"]
        Resource  = "*"
        Condition = local.devnet_owned
      },
      # The instance an owned address goes to must be a console devnet node,
      # so the agent cannot move an address onto anything else. dash-network-go
      # associates by instance id with AllowReassociation false.
      {
        Sid       = "DevnetAssociateTarget"
        Effect    = "Allow"
        Action    = ["ec2:AssociateAddress"]
        Resource  = ["${local.ec2_arn}:instance/*"]
        Condition = local.devnet_owned
      },
      # The instance's network interface is part of the same request. The
      # engine does not tag interfaces, so they cannot be limited by tag; an
      # association by interface id alone is therefore still possible.
      {
        Sid      = "DevnetAssociateInterface"
        Effect   = "Allow"
        Action   = ["ec2:AssociateAddress"]
        Resource = ["${local.ec2_arn}:network-interface/*"]
      },

      # --- Console devnets: remove -----------------------------------------

      {
        Sid       = "DevnetTeardownOwned"
        Effect    = "Allow"
        Action    = ["ec2:TerminateInstances", "ec2:StopInstances", "ec2:StartInstances", "ec2:DeleteVolume"]
        Resource  = ["${local.ec2_arn}:instance/*", "${local.ec2_arn}:volume/*"]
        Condition = local.devnet_owned
      },

      # --- Console devnets: names in networks.dash.org ----------------------

      {
        Sid      = "DevnetDnsRead"
        Effect   = "Allow"
        Action   = ["route53:GetChange", "route53:ListResourceRecordSets", "route53:GetHostedZone"]
        Resource = [data.aws_route53_zone.networks.arn, "arn:aws:route53:::change/*"]
      },

      # A records for a devnet's service names, and nothing else in the zone.
      {
        Sid      = "DevnetDnsWrite"
        Effect   = "Allow"
        Action   = "route53:ChangeResourceRecordSets"
        Resource = data.aws_route53_zone.networks.arn
        Condition = {
          "ForAllValues:StringLike" = {
            "route53:ChangeResourceRecordSetsNormalizedRecordNames" = [
              "insight.*.networks.dash.org",
              "quorums.*.networks.dash.org",
              "explorer.*.networks.dash.org",
              "faucet.*.networks.dash.org",
              "dapi.*.networks.dash.org",
              "seed-*.*.networks.dash.org",
            ]
          }
          "ForAllValues:StringEquals" = {
            "route53:ChangeResourceRecordSetsRecordTypes" = ["A"]
          }
        }
      },

      # Whatever the statement above would allow, the names of testnet,
      # mainnet and Moutai stay out of the console's reach. This also covers
      # the console's own name, status.testnet.networks.dash.org (dns.tf).
      {
        Sid      = "DevnetDnsProtectExisting"
        Effect   = "Deny"
        Action   = "route53:ChangeResourceRecordSets"
        Resource = "*"
        Condition = {
          "ForAnyValue:StringLike" = {
            "route53:ChangeResourceRecordSetsNormalizedRecordNames" = [
              "*.testnet.networks.dash.org",
              "*.mainnet.networks.dash.org",
              "*.mainnet-support.networks.dash.org",
              "*.moutai.networks.dash.org",
              "*.*.*.networks.dash.org",
            ]
          }
        }
      },
    ]
  })
}

# What the console's AWS page (`/aws`) and its incident checks read, in every
# region. Read-only. Cost Explorer is billed per request ($0.01); the agent
# asks twice a day.
resource "aws_iam_role_policy" "status_inventory" {
  name = "status-inventory"
  role = aws_iam_role.status_server.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "InventoryReadOnly"
        Effect = "Allow"
        Action = [
          "ec2:DescribeRegions",
          "ec2:DescribeInstances",
          "ec2:DescribeInstanceTypes",
          "ec2:DescribeVolumes",
          "ec2:DescribeAddresses",
          "ec2:DescribeNatGateways",
          "ec2:DescribeSnapshots",
          "elasticloadbalancing:DescribeLoadBalancers",
          "cloudfront:ListDistributions",
          "lambda:ListFunctions",
          "dynamodb:ListTables",
          "ecr:DescribeRepositories",
          "ecr:DescribeImages",
          "s3:ListAllMyBuckets",
          "ce:GetCostAndUsage",
          "ce:GetCostForecast",
        ]
        Resource = "*"
      },
      {
        Sid      = "IncidentRuntimeHealthReadOnly"
        Effect   = "Allow"
        Action   = ["ec2:DescribeInstanceStatus", "cloudwatch:DescribeAlarms"]
        Resource = "*"
      },
      # Data transfer out against its baseline (`dashpay/status` #100): the
      # agent reads NetworkOut per instance, by the hour, every 30 minutes.
      # Billed per metric asked for ($0.01 per 1,000): a few cents a day.
      {
        Sid      = "EgressBaselineReadOnly"
        Effect   = "Allow"
        Action   = ["cloudwatch:GetMetricData"]
        Resource = "*"
      },
      {
        Sid      = "IncidentScalingSemanticsReadOnly"
        Effect   = "Allow"
        Action   = ["application-autoscaling:DescribeScalingPolicies"]
        Resource = "*"
      },
    ]
  })
}

# The console's block list (`dashpay/status` #101): the agent denies an outside
# address at the network ACLs, one entry inbound and one outbound for each
# address on its list. It may write only to a network ACL that carries the tag
# `DashStatusBlocklist` = `managed`; which ACLs carry it is decided by whoever
# tags them, not here and not by the console (the role cannot tag a network
# ACL). Without the tag on any ACL this policy lets it change nothing. Reading
# cannot be scoped by tag. This is `deploy/iam/status-blocklist.json` there,
# narrowed to this account.
#
# Read the note at the top of this file first: every container on the status
# host can reach this role. With this policy that includes the entries of the
# tagged ACLs.
resource "aws_iam_role_policy" "status_blocklist" {
  name = "status-blocklist"
  role = aws_iam_role.status_server.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "BlockListReadNetworkAcls"
        Effect   = "Allow"
        Action   = ["ec2:DescribeNetworkAcls"]
        Resource = "*"
      },
      {
        Sid      = "BlockListEntriesOnTaggedNetworkAcls"
        Effect   = "Allow"
        Action   = ["ec2:CreateNetworkAclEntry", "ec2:DeleteNetworkAclEntry"]
        Resource = "arn:aws:ec2:*:${local.account_id}:network-acl/*"
        Condition = {
          StringEquals = { "aws:ResourceTag/DashStatusBlocklist" = "managed" }
        }
      },
    ]
  })
}
