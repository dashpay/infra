# Hyphen, the block explorer that is to replace Insight, one host per
# network.
#
# Each host runs dashpay/hyphen's Docker Compose deployment kit
# (contrib/deploy in that repository) from a checkout in /opt/hyphen: a Core
# node with txindex, PostgreSQL, hyphend, the web UI and the kit's proxy,
# which holds ports 80 and 443 and gets its certificate from Let's Encrypt.
# hyphend serves its own API under /api/v1 and the Insight-compatible API
# under /insight-api and /socket.io.
#
# The testnet host exists to compare Hyphen's Insight-compatible API with
# Insight itself before any client is pointed at it. It holds nothing that
# cannot be rebuilt: the chain comes from the network and the index from the
# chain.
#
# There is no SSH: use SSM Session Manager.

locals {
  # instance_type: 8 GB, and not a burstable type, because the first sync
  # indexes the whole chain and would run a t3 out of credits.
  # disk: Hyphen's own figure for testnet is about 40 GB for the node and the
  # database; the rest is for the images, which are built on the host.
  hyphens = {
    testnet = {
      zone          = "us-west-2c"
      instance_type = "m7a.large"
      disk          = 100
    }
  }

  hyphen_tags = {
    Project = "hyphen"
  }
}

# The hosts' role: SSM only.
resource "aws_iam_role" "hyphen" {
  name        = "hyphen-host"
  description = "Hyphen hosts: SSM access"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.hyphen_tags
}

resource "aws_iam_role_policy_attachment" "hyphen_ssm" {
  role       = aws_iam_role.hyphen.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# The managed policy above would also let the hosts read every parameter in
# Parameter Store (see the module).
module "hyphen_no_parameter_reads" {
  source = "../../modules/no-parameter-reads"
  role   = aws_iam_role.hyphen.name
}

resource "aws_iam_instance_profile" "hyphen" {
  name = "hyphen-host"
  role = aws_iam_role.hyphen.name
}

resource "aws_security_group" "hyphen" {
  name        = "hyphen"
  description = "Hyphen hosts: web in, no SSH (use SSM)"
  vpc_id      = data.aws_vpc.default.id

  tags = merge(local.hyphen_tags, { Name = "hyphen" })
}

# Port 80 is needed too: Let's Encrypt validates over it, and the proxy
# redirects it to HTTPS.
resource "aws_vpc_security_group_ingress_rule" "hyphen_http" {
  security_group_id = aws_security_group.hyphen.id
  description       = "HTTP"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_ingress_rule" "hyphen_https" {
  security_group_id = aws_security_group.hyphen.id
  description       = "HTTPS"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# Out: everything. The node connects to its peers on whatever port they
# use, and two small containers ask outside services (exchange rates, DAPI).
# Nothing connects in to the node.
resource "aws_vpc_security_group_egress_rule" "hyphen" {
  security_group_id = aws_security_group.hyphen.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_instance" "hyphen" {
  for_each = local.hyphens

  ami                    = nonsensitive(data.aws_ssm_parameter.ubuntu_amd64.value)
  instance_type          = each.value.instance_type
  subnet_id              = data.aws_subnet.default[each.value.zone].id
  vpc_security_group_ids = [aws_security_group.hyphen.id]
  iam_instance_profile   = aws_iam_instance_profile.hyphen.name

  # First boot: Docker, git and a swap file. The deployment kit is set up on
  # the host afterwards (README, "Hyphen").
  user_data = file("${path.module}/files/hyphen-user-data.sh")

  # A hop limit of 1 keeps the containers from reaching the role's
  # credentials. The role holds nothing a container needs.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = each.value.disk
    encrypted   = true
    tags        = merge(local.hyphen_tags, { Name = "hyphen-${each.key}", Network = each.key })
  }

  tags = merge(local.hyphen_tags, { Name = "hyphen-${each.key}", Network = each.key })

  lifecycle {
    # ami: a newer Ubuntu image must not replace a running host as a side
    # effect of an unrelated apply.
    # user_data: read on first boot only. Changing it on a running host
    # stops the host and changes nothing on it.
    ignore_changes = [ami, user_data]
  }
}

resource "aws_eip" "hyphen" {
  for_each = local.hyphens

  domain       = "vpc"
  ipam_pool_id = data.aws_vpc_ipam_pool.owned.id

  tags = merge(local.hyphen_tags, { Name = "hyphen-${each.key}", Network = each.key })
}

resource "aws_eip_association" "hyphen" {
  for_each = local.hyphens

  allocation_id = aws_eip.hyphen[each.key].id
  instance_id   = aws_instance.hyphen[each.key].id
}

# hyphen.<network>.networks.dash.org is the explorer and both APIs.
resource "aws_route53_record" "hyphen" {
  for_each = local.hyphens

  zone_id = data.aws_route53_zone.networks.zone_id
  name    = "hyphen.${each.key}.networks.dash.org"
  type    = "A"
  ttl     = 300
  records = [aws_eip.hyphen[each.key].public_ip]
}

output "hyphen" {
  description = "The Hyphen hosts."
  value = {
    for network, host in aws_instance.hyphen : network => {
      instance_id = host.id
      public_ip   = aws_eip.hyphen[network].public_ip
      site        = "https://hyphen.${network}.networks.dash.org"
      insight_api = "https://hyphen.${network}.networks.dash.org/insight-api"
    }
  }
}
