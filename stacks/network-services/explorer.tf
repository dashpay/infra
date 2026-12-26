# The Platform Explorer, one host per network.
#
# Each host runs a dashmate full node with Platform (not a masternode) and,
# beside it, the Explorer: Postgres, the indexer, the API, the frontend and
# Caddy, as the compose project `pe` in /opt/pe-prod. The indexer and the
# API read the node on the same host. Caddy holds ports 80 and 443 and gets
# its certificates from Let's Encrypt.
#
# Until December 2026 these were two DigitalOcean droplets under
# dashhq.org. The dashhq.org names (pe.dashhq.org, api.pe.dashhq.org,
# testnet.pe.dashhq.org, api.testnet.pe.dashhq.org) are records in a zone
# that is not ours: they are A records for the addresses below, so the
# addresses must not change.
#
# There is no SSH: use SSM Session Manager.
#
# IPv6: each host has one IPv6 address beside its Elastic IP. There is no
# Elastic IP for IPv6. An address belongs to the host's network interface
# and stays through a stop and a start; `ipv6` below is what gives the same
# address to a host that is rebuilt.

locals {
  # zone: the two hosts are in different zones on purpose.
  # disk: the node's chain data, the database, its dumps and the images.
  # Read on the droplets on 2026-12-08: 40 GB used on testnet, 82 GB on
  # mainnet, of which Core's chain is 6.5 GB and 59 GB.
  # ipv6: the host's IPv6 address, written here once AWS has chosen it.
  # While it is null the host is given one address from its subnet and no
  # AAAA record is published. The address cannot be chosen here beforehand:
  # the provider replaces a running instance whose `ipv6_addresses` is
  # changed, and only adds one in place through `ipv6_address_count`. Read
  # the address from the output `explorer` after that apply, check that the
  # host answers on it, and write it here: the plan must then show the two
  # AAAA records of that network and no change to the instance. Never
  # change an address that is written here: that replaces the host.
  # Both were written on 2026-12-09, after each host answered on its
  # address from outside under all four of its names.
  explorers = {
    testnet = {
      zone          = "us-west-2a"
      instance_type = "t3.large"
      disk          = 100
      ipv6          = "2600:1f14:89f:9f00:d147:1db7:12af:8f16"
    }
    mainnet = {
      zone          = "us-west-2b"
      instance_type = "t3.xlarge"
      disk          = 200
      ipv6          = "2600:1f14:89f:9f01:c8b5:246b:26bb:7f6b"
    }
  }

  # explorer.<network>.networks.dash.org is the site,
  # api.explorer.<network>.networks.dash.org its API.
  explorer_names = merge(
    { for network, _ in local.explorers : "explorer.${network}" => network },
    { for network, _ in local.explorers : "api.explorer.${network}" => network },
  )

  explorer_tags = {
    Project = "platform-explorer"
  }
}

# Canonical's current Ubuntu 24.04 x86-64 image. Read when a host is created
# only (see ignore_changes below). x86-64 because the Explorer images that
# are not upstream's are built for it.
data "aws_ssm_parameter" "ubuntu_amd64" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

data "aws_route53_zone" "networks" {
  name = "networks.dash.org"
}

data "aws_caller_identity" "current" {}

# --- Database dumps --------------------------------------------------------

# Each host dumps its Explorer database every night and copies the dump
# here, under its network's name. `transfer/<network>/` is where an image
# or a file is handed to a host: the worker or an operator writes it, the
# host only reads it.
resource "aws_s3_bucket" "explorer_backups" {
  bucket = "dash-platform-explorer-backups-${data.aws_caller_identity.current.account_id}"

  tags = local.explorer_tags
}

resource "aws_s3_bucket_public_access_block" "explorer_backups" {
  bucket = aws_s3_bucket.explorer_backups.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "explorer_backups" {
  bucket = aws_s3_bucket.explorer_backups.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "explorer_backups" {
  bucket = aws_s3_bucket.explorer_backups.id

  rule {
    id     = "dumps"
    status = "Enabled"

    filter {
      prefix = "dumps/"
    }

    expiration {
      days = 60
    }
  }

  rule {
    id     = "transfer"
    status = "Enabled"

    filter {
      prefix = "transfer/"
    }

    expiration {
      days = 7
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

# --- The role both hosts shared, kept for one step -------------------------

# Until December 2026 both hosts ran on this one role, which could read and
# write the whole bucket. The bucket then also held the code of the image
# build (explorer-images.tf), so code running on the testnet host, in one
# of its public containers for instance, could have changed what the next
# build made for mainnet, the files an operator fetches from transfer/ to
# run as root, and the dump a rebuilt mainnet host restores.
#
# The hosts are on a role each now (below). This role, its profile and its
# three policies are deliberately left exactly as they were, in this change
# only: Terraform deletes what leaves the code before it updates what used
# it, so taking them out in the same apply would have left both hosts,
# which have no other way in than SSM, on a deleted role until the apply
# reached them. They are also the way back: a host that does not come up on
# its new role gets this profile again from outside. Remove all five in a
# change of their own once both hosts show online in SSM and a night's dump
# has arrived from each.
resource "aws_iam_role" "explorer" {
  name        = "platform-explorer-host"
  description = "Platform Explorer hosts: SSM access and their database dumps"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.explorer_tags
}

resource "aws_iam_role_policy_attachment" "explorer_ssm" {
  role       = aws_iam_role.explorer.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "explorer_backups" {
  name = "database-dumps"
  role = aws_iam_role.explorer.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.explorer_backups.arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload"]
        Resource = "${aws_s3_bucket.explorer_backups.arn}/*"
      },
    ]
  })
}

resource "aws_iam_instance_profile" "explorer" {
  name = "platform-explorer-host"
  role = aws_iam_role.explorer.name
}

# --- The hosts' roles ------------------------------------------------------

# One role per host: SSM, and in the bucket only what is its own network's.
# A host writes its dumps under dumps/<network>/ and reads them back, and
# reads what was handed to it under transfer/<network>/. It cannot write
# under transfer/ and sees nothing of the other network.
#
# What that changes for someone working on a host: `aws s3 ls` answers for
# dumps/<network>/ and transfer/<network>/ (with the closing slash) and is
# refused for the bucket's root, and asking for an object that is not there
# is answered "403", not "404".
resource "aws_iam_role" "explorer_host" {
  for_each = local.explorers

  name        = "platform-explorer-host-${each.key}"
  description = "Platform Explorer host, ${each.key}: SSM access, its own database dumps, the Explorer's images"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = merge(local.explorer_tags, { Network = each.key })
}

resource "aws_iam_role_policy_attachment" "explorer_host_ssm" {
  for_each = local.explorers

  role       = aws_iam_role.explorer_host[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# The managed policy above would also let the hosts read every parameter in
# Parameter Store (see the module).
module "explorer_host_no_parameter_reads" {
  for_each = local.explorers

  source = "../../modules/no-parameter-reads"
  role   = aws_iam_role.explorer_host[each.key].name
}

resource "aws_iam_role_policy" "explorer_host_bucket" {
  for_each = local.explorers

  name = "database-dumps"
  role = aws_iam_role.explorer_host[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListItsOwnPrefixes"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.explorer_backups.arn
        Condition = {
          StringLike = { "s3:prefix" = ["dumps/${each.key}/*", "transfer/${each.key}/*"] }
        }
      },
      {
        Sid      = "WriteItsDumpsAndReadThemBack"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload"]
        Resource = "${aws_s3_bucket.explorer_backups.arn}/dumps/${each.key}/*"
      },
      {
        Sid      = "ReadWhatWasHandedToIt"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.explorer_backups.arn}/transfer/${each.key}/*"
      },
    ]
  })
}

# The profile waits for everything the role needs: a host must never be
# moved on to a role that cannot yet answer SSM, which is its only way in.
resource "aws_iam_instance_profile" "explorer_host" {
  for_each = local.explorers

  name = "platform-explorer-host-${each.key}"
  role = aws_iam_role.explorer_host[each.key].name

  depends_on = [
    aws_iam_role_policy_attachment.explorer_host_ssm,
    aws_iam_role_policy.explorer_host_bucket,
    aws_iam_role_policy.explorer_host_pull,
    module.explorer_host_no_parameter_reads,
  ]
}

resource "aws_security_group" "explorer" {
  name        = "platform-explorer"
  description = "Platform Explorer hosts: web in, no SSH (use SSM)"
  vpc_id      = data.aws_vpc.default.id

  tags = merge(local.explorer_tags, { Name = "platform-explorer" })
}

# Port 80 is needed too: Let's Encrypt validates over it, and Caddy
# redirects it to HTTPS.
resource "aws_vpc_security_group_ingress_rule" "explorer_http" {
  security_group_id = aws_security_group.explorer.id
  description       = "HTTP"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_ingress_rule" "explorer_https" {
  security_group_id = aws_security_group.explorer.id
  description       = "HTTPS"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "explorer_http3" {
  security_group_id = aws_security_group.explorer.id
  description       = "HTTP/3"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "udp"
  from_port         = 443
  to_port           = 443
}

# Out: everything. The node connects to its peers on whatever port they
# use. Nothing connects in to the node: it is not a masternode and serves
# only the Explorer beside it.
resource "aws_vpc_security_group_egress_rule" "explorer" {
  security_group_id = aws_security_group.explorer.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# The same four rules for IPv6. The egress rule is not optional: a host
# with an IPv6 address prefers it for its own connections (packages,
# images, SSM), and without the rule those hang until they fall back.
resource "aws_vpc_security_group_ingress_rule" "explorer_http_ipv6" {
  security_group_id = aws_security_group.explorer.id
  description       = "HTTP"
  cidr_ipv6         = "::/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_ingress_rule" "explorer_https_ipv6" {
  security_group_id = aws_security_group.explorer.id
  description       = "HTTPS"
  cidr_ipv6         = "::/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "explorer_http3_ipv6" {
  security_group_id = aws_security_group.explorer.id
  description       = "HTTP/3"
  cidr_ipv6         = "::/0"
  ip_protocol       = "udp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "explorer_ipv6" {
  security_group_id = aws_security_group.explorer.id
  cidr_ipv6         = "::/0"
  ip_protocol       = "-1"
}

# --- One host per network --------------------------------------------------

resource "aws_instance" "explorer" {
  for_each = local.explorers

  ami                    = nonsensitive(data.aws_ssm_parameter.ubuntu_amd64.value)
  instance_type          = each.value.instance_type
  subnet_id              = data.aws_subnet.default[each.value.zone].id
  vpc_security_group_ids = [aws_security_group.explorer.id]
  iam_instance_profile   = aws_iam_instance_profile.explorer_host[each.key].name

  # One IPv6 address: AWS's choice until it is written into
  # `local.explorers`, that one from then on (see there).
  ipv6_address_count = each.value.ipv6 == null ? 1 : null
  ipv6_addresses     = each.value.ipv6 == null ? null : [each.value.ipv6]

  disable_api_termination = true

  # First boot: Docker, the AWS CLI and a swap file. The node and the
  # Explorer are set up on the host afterwards (README, "Platform
  # Explorer").
  user_data = file("${path.module}/files/explorer-user-data.sh")

  # A hop limit of 1 keeps the containers (the frontend, the API and Caddy
  # answer the internet) from reaching the role's credentials. What uses
  # the role runs on the host itself: pe-db-backup and pe-set-image.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = each.value.disk
    encrypted   = true
    tags        = merge(local.explorer_tags, { Name = "explorer-${each.key}", Network = each.key })
  }

  tags = merge(local.explorer_tags, { Name = "explorer-${each.key}", Network = each.key })

  lifecycle {
    # ami: a newer Ubuntu image must not replace a running host as a side
    # effect of an unrelated apply.
    # user_data: read on first boot only. Changing it on a running host
    # stops the host and changes nothing on it.
    ignore_changes = [ami, user_data]
  }

  # The subnet must have its /64 before a host can be given an address
  # from it. `subnet_id` stays the looked-up id on purpose: the adopted
  # subnet is the same one, and its id here could show as unknown in a
  # plan, which would read as a new host.
  #
  # The rest is the path the address needs: the route, the network ACL's
  # rules and the group's egress rule. A host starts to use an address the
  # moment it holds one, so the address comes last.
  depends_on = [
    aws_default_subnet.ipv6,
    aws_route.default_ipv6,
    aws_network_acl_rule.default_ipv6,
    aws_vpc_security_group_egress_rule.explorer_ipv6,
  ]
}

resource "aws_eip" "explorer" {
  for_each = local.explorers

  domain       = "vpc"
  ipam_pool_id = data.aws_vpc_ipam_pool.owned.id

  tags = merge(local.explorer_tags, { Name = "explorer-${each.key}", Network = each.key })

  # The dashhq.org names, in a zone that is not ours, are these addresses.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_eip_association" "explorer" {
  for_each = local.explorers

  allocation_id = aws_eip.explorer[each.key].id
  instance_id   = aws_instance.explorer[each.key].id
}

# --- Names -----------------------------------------------------------------

resource "aws_route53_record" "explorer" {
  for_each = local.explorer_names

  zone_id = data.aws_route53_zone.networks.zone_id
  name    = "${each.key}.networks.dash.org"
  type    = "A"
  ttl     = 300
  records = [aws_eip.explorer[each.value].public_ip]
}

# Published for a network only once its host's address is written into
# `local.explorers`, that is, after somebody saw the host answer on it.
# Let's Encrypt validates over IPv6 when a name has an AAAA record, so a
# record for an address that does not answer puts the certificate at risk.
resource "aws_route53_record" "explorer_ipv6" {
  for_each = {
    for name, network in local.explorer_names : name => network
    if local.explorers[network].ipv6 != null
  }

  zone_id = data.aws_route53_zone.networks.zone_id
  name    = "${each.key}.networks.dash.org"
  type    = "AAAA"
  ttl     = 300
  records = [local.explorers[each.value].ipv6]
}

output "explorer" {
  description = "The Platform Explorer hosts. The dashhq.org names must be A records for public_ip and, once the address is written into local.explorers, AAAA records for ipv6."
  value = {
    for network, host in aws_instance.explorer : network => {
      instance_id = host.id
      public_ip   = aws_eip.explorer[network].public_ip
      ipv6        = one(host.ipv6_addresses)
      site        = "https://explorer.${network}.networks.dash.org"
      api         = "https://api.explorer.${network}.networks.dash.org"
    }
  }
}

output "explorer_backups" {
  description = "Where the Explorer hosts copy their database dumps."
  value       = aws_s3_bucket.explorer_backups.bucket
}
