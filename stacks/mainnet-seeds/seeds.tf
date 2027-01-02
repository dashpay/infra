# The mainnet seeds: seed-1, seed-2 and seed-3.mainnet.networks.dash.org.
#
# The Dash SDKs have these names built in and take their first masternode
# list from them. Each host is a dashmate full node with Platform (not a
# masternode) that serves DAPI on 443 and takes peers on Core's and
# Tenderdash's P2P ports. It sets itself up on first boot
# (files/seed-setup.sh) and holds nothing that cannot be synced again.
#
# There is no SSH: use SSM Session Manager.

locals {
  # Which instance has each seed's address: `seed-1 = "i-..."`. Written by
  # hand once that instance has synced (README), so that no apply moves an
  # address to a host that is not ready, a recreated one included.
  # Change an entry, never remove one: removing it takes the address off its
  # host and leaves it on none.
  serving = {
    seed-1 = "i-0a3596a58bcd0590e"
    seed-2 = "i-0ad5951bcd280d8d0"
    seed-3 = "i-0aa1d6794767ed734"
  }

  # zone: where the seed has always been.
  # allocation: the address the name points at. It was there before this
  # stack and outlives every host behind it.
  seeds = {
    seed-1 = {
      region     = "us-west-2"
      zone       = "us-west-2d"
      allocation = "eipalloc-085f4973c70a58423"
    }
    seed-2 = {
      region     = "eu-central-1"
      zone       = "eu-central-1b"
      allocation = "eipalloc-0d2df38f499c16675"
    }
    seed-3 = {
      region     = "ap-southeast-1"
      zone       = "ap-southeast-1c"
      allocation = "eipalloc-0371b57e64309481e"
    }
  }

  # The open ports. 80 is for Let's Encrypt, which validates over it; only
  # seed-cert listens there, for the seconds an order takes.
  ports = {
    http       = 80
    dapi       = 443
    core       = 9999
    tenderdash = 26656
  }

  seed_ports = merge([
    for seed, _ in local.seeds : {
      for name, port in local.ports : "${seed}/${name}" => { seed = seed, name = name, port = port }
    }
  ]...)

  tags = {
    Project = "mainnet-seeds"
    Network = "mainnet"
  }
}

# --- Where the hosts go: the default VPC of each region --------------------

data "aws_vpc" "default" {
  for_each = local.seeds

  region  = each.value.region
  default = true
}

data "aws_subnet" "default" {
  for_each = local.seeds

  region            = each.value.region
  vpc_id            = data.aws_vpc.default[each.key].id
  availability_zone = each.value.zone
  default_for_az    = true
}

# Canonical's current Ubuntu 24.04 ARM64 image. Read when a host is created
# only (see ignore_changes below).
data "aws_ssm_parameter" "ubuntu_arm64" {
  for_each = local.seeds

  region = each.value.region
  name   = "/aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id"
}

# --- Role: SSM and nothing else --------------------------------------------

resource "aws_iam_role" "seed" {
  name        = "mainnet-seed-host"
  description = "Mainnet seed hosts: SSM access, nothing else"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.tags
}

resource "aws_iam_role_policy_attachment" "seed_ssm" {
  role       = aws_iam_role.seed.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

module "seed_no_parameter_reads" {
  source = "../../modules/no-parameter-reads"
  role   = aws_iam_role.seed.name
}

resource "aws_iam_instance_profile" "seed" {
  name = "mainnet-seed-host"
  role = aws_iam_role.seed.name

  depends_on = [
    aws_iam_role_policy_attachment.seed_ssm,
    module.seed_no_parameter_reads,
  ]
}

# --- Firewall --------------------------------------------------------------

resource "aws_security_group" "seed" {
  for_each = local.seeds

  region      = each.value.region
  name        = "mainnet-${each.key}"
  description = "Mainnet seed: DAPI and P2P in, no SSH (use SSM)"
  vpc_id      = data.aws_vpc.default[each.key].id

  tags = merge(local.tags, { Name = "mainnet-${each.key}" })
}

resource "aws_vpc_security_group_ingress_rule" "seed" {
  for_each = local.seed_ports

  region            = local.seeds[each.value.seed].region
  security_group_id = aws_security_group.seed[each.value.seed].id
  description       = each.value.name
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
}

resource "aws_vpc_security_group_egress_rule" "seed" {
  for_each = local.seeds

  region            = each.value.region
  security_group_id = aws_security_group.seed[each.key].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# --- Hosts -----------------------------------------------------------------

resource "aws_instance" "seed" {
  for_each = local.seeds

  region                 = each.value.region
  ami                    = nonsensitive(data.aws_ssm_parameter.ubuntu_arm64[each.key].value)
  instance_type          = "t4g.large"
  subnet_id              = data.aws_subnet.default[each.key].id
  vpc_security_group_ids = [aws_security_group.seed[each.key].id]
  iam_instance_profile   = aws_iam_instance_profile.seed.name

  # Until the seed's own address is moved to it, the host syncs on one that
  # AWS gives it.
  associate_public_ip_address = true

  disable_api_termination = true

  user_data = templatefile("${path.module}/files/user-data.sh.tftpl", {
    name  = "${each.key}.mainnet.networks.dash.org"
    ip    = aws_eip.seed[each.key].public_ip
    setup = file("${path.module}/files/seed-setup.sh")
    cert  = file("${path.module}/files/seed-cert.sh")
  })

  # A hop limit of 1 keeps the containers, which answer the internet, from
  # the role's credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # Read on a mainnet node on 2027-01-02: Core's data 59 GB, Platform's 3.
  root_block_device {
    volume_type = "gp3"
    volume_size = 150
    encrypted   = true
    tags        = merge(local.tags, { Name = "mainnet-${each.key}" })
  }

  tags = merge(local.tags, { Name = "mainnet-${each.key}" })

  lifecycle {
    # ami: a newer Ubuntu image must not replace a running host as a side
    # effect of an unrelated apply.
    # user_data: read on first boot only.
    # associate_public_ip_address: reads differently once the Elastic IP is
    # on the host, and a difference would replace it.
    ignore_changes = [ami, user_data, associate_public_ip_address]

    # A host is replaced by building the new one beside it (README).
    prevent_destroy = true
  }

  # The first boot downloads everything it needs.
  depends_on = [aws_vpc_security_group_egress_rule.seed]
}

# --- Addresses and names ---------------------------------------------------

resource "aws_eip" "seed" {
  for_each = local.seeds

  region = each.value.region
  domain = "vpc"

  tags = merge(local.tags, { Name = "mainnet-${each.key}" })

  # Clients and nodes know the seeds by these addresses too.
  lifecycle {
    prevent_destroy = true
  }
}

# Takes the address from whichever host has it, in one step: the new
# association is made before the old one is given up.
resource "aws_eip_association" "seed" {
  for_each = local.serving

  region              = local.seeds[each.key].region
  allocation_id       = aws_eip.seed[each.key].id
  instance_id         = each.value
  allow_reassociation = true

  lifecycle {
    create_before_destroy = true
  }
}

data "aws_route53_zone" "networks" {
  name = "networks.dash.org"
}

resource "aws_route53_record" "seed" {
  for_each = local.seeds

  zone_id = data.aws_route53_zone.networks.zone_id
  name    = "${each.key}.mainnet.networks.dash.org"
  type    = "A"
  ttl     = 300
  records = [aws_eip.seed[each.key].public_ip]
}

output "seeds" {
  description = "The seeds: host, region and address."
  value = {
    for seed, host in aws_instance.seed : seed => {
      instance_id = host.id
      region      = local.seeds[seed].region
      address     = aws_eip.seed[seed].public_ip
      name        = aws_route53_record.seed[seed].name
    }
  }
}
