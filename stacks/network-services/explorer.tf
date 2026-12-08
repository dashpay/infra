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

locals {
  # zone: the two hosts are in different zones on purpose.
  # disk: the node's chain data, the database, its dumps and the images.
  # Read on the droplets on 2026-12-08: 40 GB used on testnet, 82 GB on
  # mainnet, of which Core's chain is 6.5 GB and 59 GB.
  explorers = {
    testnet = {
      zone          = "us-west-2a"
      instance_type = "t3.large"
      disk          = 100
    }
    mainnet = {
      zone          = "us-west-2b"
      instance_type = "t3.xlarge"
      disk          = 200
    }
  }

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
# here, under its network's name. `transfer/` is scratch space for moving
# images and dumps between hosts.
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

# --- Shared by both hosts --------------------------------------------------

# The hosts' role: SSM, and the dump bucket.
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

# --- One host per network --------------------------------------------------

resource "aws_instance" "explorer" {
  for_each = local.explorers

  ami                    = nonsensitive(data.aws_ssm_parameter.ubuntu_amd64.value)
  instance_type          = each.value.instance_type
  subnet_id              = data.aws_subnet.default[each.value.zone].id
  vpc_security_group_ids = [aws_security_group.explorer.id]
  iam_instance_profile   = aws_iam_instance_profile.explorer.name

  disable_api_termination = true

  # First boot: Docker, the AWS CLI and a swap file. The node and the
  # Explorer are set up on the host afterwards (README, "Platform
  # Explorer").
  user_data = file("${path.module}/files/explorer-user-data.sh")

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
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

# explorer.<network>.networks.dash.org is the site,
# api.explorer.<network>.networks.dash.org its API.
resource "aws_route53_record" "explorer" {
  for_each = merge(
    { for network, _ in local.explorers : "explorer.${network}" => network },
    { for network, _ in local.explorers : "api.explorer.${network}" => network },
  )

  zone_id = data.aws_route53_zone.networks.zone_id
  name    = "${each.key}.networks.dash.org"
  type    = "A"
  ttl     = 300
  records = [aws_eip.explorer[each.value].public_ip]
}

output "explorer" {
  description = "The Platform Explorer hosts. The dashhq.org names must be A records for public_ip."
  value = {
    for network, host in aws_instance.explorer : network => {
      instance_id = host.id
      public_ip   = aws_eip.explorer[network].public_ip
      site        = "https://explorer.${network}.networks.dash.org"
      api         = "https://api.explorer.${network}.networks.dash.org"
    }
  }
}

output "explorer_backups" {
  description = "Where the Explorer hosts copy their database dumps."
  value       = aws_s3_bucket.explorer_backups.bucket
}
