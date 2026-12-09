# What this stack uses and does not own, and the IPv6 it adds to it.
#
# Every host here is in the account's default VPC, in the default subnet of
# its zone. The VPC belongs to nobody's Terraform: it is looked up, not
# adopted. So are its subnets, except the two that carry IPv6 (below).

data "aws_vpc" "default" {
  default = true
}

data "aws_subnet" "default" {
  for_each = toset(["us-west-2a", "us-west-2b", "us-west-2c", "us-west-2d"])

  vpc_id            = data.aws_vpc.default.id
  availability_zone = each.key
  default_for_az    = true
}

# The owned address range (68.67.122.0/24) as it is offered in us-west-2.
# The pool belongs to the account stack. An IPAM is read in its home region.
data "aws_vpc_ipam_pool" "owned" {
  region = "us-east-1"

  filter {
    name   = "description"
    values = ["byoip-us-west-2"]
  }
}

# dashevo.org belongs to the dns stack.
data "aws_route53_zone" "dashevo" {
  name = "dashevo.org"
}

# --- IPv6 ------------------------------------------------------------------
#
# The default VPC had no IPv6 until December 2026. The Explorer hosts need
# it: the dashhq.org names they took over had AAAA records.
#
# The block is Amazon's and is the VPC's for as long as this association
# exists. Every IPv6 address of a host here, and every AAAA record that
# names one (four of them in a zone that is not ours), is inside it.
# Removing the association gives the block back to Amazon, and it cannot be
# asked for again.
resource "aws_vpc_ipv6_cidr_block_association" "default" {
  vpc_id                           = data.aws_vpc.default.id
  assign_generated_ipv6_cidr_block = true

  lifecycle {
    prevent_destroy = true
  }
}

locals {
  # The subnets that carry IPv6, and which /64 of the VPC's /56 each has.
  # Never change a number: it moves the subnet to another /64 and every
  # address in it is lost. To give another zone IPv6, add it here and add
  # its import to imports.tf.
  ipv6_subnets = {
    "us-west-2a" = 0
    "us-west-2b" = 1
  }
}

# A subnet's /64 is an argument of the subnet, so these two default subnets
# are adopted. They are the same subnets `data.aws_subnet.default` finds.
# Nothing else about them is changed. A host gets an IPv6 address only when
# it asks for one (`ipv6_address_count`, `ipv6_addresses`): the subnets do
# not hand one to every new instance.
resource "aws_default_subnet" "ipv6" {
  for_each = local.ipv6_subnets

  availability_zone = each.key
  ipv6_cidr_block   = cidrsubnet(aws_vpc_ipv6_cidr_block_association.default.ipv6_cidr_block, 8, each.value)

  assign_ipv6_address_on_creation = false

  lifecycle {
    prevent_destroy = true
  }
}

data "aws_internet_gateway" "default" {
  filter {
    name   = "attachment.vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# The VPC has one route table, its main one, for all four subnets. This is
# the IPv6 twin of the 0.0.0.0/0 route it has always had.
resource "aws_route" "default_ipv6" {
  route_table_id              = data.aws_vpc.default.main_route_table_id
  destination_ipv6_cidr_block = "::/0"
  gateway_id                  = data.aws_internet_gateway.default.id

  depends_on = [aws_vpc_ipv6_cidr_block_association.default]
}

# The VPC's default network ACL, which all four subnets use. It is looked
# up, not adopted: `aws_default_network_acl` would take over every rule in
# it, and the rules it has are nobody's Terraform.
data "aws_network_acls" "default" {
  vpc_id = data.aws_vpc.default.id

  filter {
    name   = "default"
    values = ["true"]
  }
}

# AWS adds these two rules itself when a VPC is given an IPv6 block, but
# only to a default ACL whose rules were never changed. This one was (rule
# 10 in each direction denies one IPv4 address; read on 2026-12-09), so
# without them the ACL's last rule drops every IPv6 packet to and from the
# subnets: a host would hold an address it can neither be reached on nor
# reach out over. 101 is the number AWS uses for them. They are the IPv6
# twins of rule 100; what a host accepts is its security group's business.
resource "aws_network_acl_rule" "default_ipv6" {
  for_each = { ingress = false, egress = true }

  network_acl_id  = one(data.aws_network_acls.default.ids)
  rule_number     = 101
  egress          = each.value
  protocol        = "-1"
  rule_action     = "allow"
  ipv6_cidr_block = "::/0"

  depends_on = [aws_vpc_ipv6_cidr_block_association.default]
}
