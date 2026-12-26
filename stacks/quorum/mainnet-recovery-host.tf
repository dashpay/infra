# The host that serves the mainnet quorum list today.
#
# On 2026-10-05 there was no working login to mainnet-quorum-server, which
# is in a private subnet. An image of it was launched as this host in a
# public subnet, with latte's SSH key put in by cloud-init. The server on it
# was then updated by hand to 0.7.0, and the target group was switched to
# it. The original still runs, registered nowhere, as the way back.
#
# It is a one-off beside module.mainnet, not part of the shape: it uses the
# module's quorum server security group (so the load balancer and Core let
# it in) plus an SSH group of its own. The tidy end state is one mainnet
# quorum server again. Getting there is a cutover, not a Terraform edit.

# The host's SSH group. It has no ingress rule of its own: the one it had,
# for the address the earlier operations agent's host had on 2026-10-05,
# named an address nobody here holds any more and is gone since December
# 2026. Whoever needs SSH for a moment adds a rule for their own address
# and takes it away again; the ordinary way in is SSM (the role below).
resource "aws_security_group" "mainnet_quorum_recovery_ssh" {
  region      = local.region
  name        = "mainnet-quorum-recovery-ssh-20261005"
  description = "Owner-authorized SSH access to mainnet quorum replacement only"
  vpc_id      = aws_vpc.main.id

  tags = {
    Name        = "mainnet-quorum-recovery-ssh-20261005"
    Environment = "mainnet"
  }
}

resource "aws_vpc_security_group_egress_rule" "mainnet_quorum_recovery_ssh" {
  region            = local.region
  security_group_id = aws_security_group.mainnet_quorum_recovery_ssh.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# The host's role allows SSM and nothing else (since 2026-12-04). The image
# already runs the SSM agent (it is Canonical's Ubuntu 22.04), which had no
# credentials and said so in the console output. With the role, a command
# can be run on the host without an SSH rule for anybody's address.
resource "aws_iam_role" "mainnet_quorum_recovery" {
  name        = "mainnet-quorum-ssm"
  description = "Mainnet quorum list server: SSM access only"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = {
    Environment = "mainnet"
  }
}

resource "aws_iam_role_policy_attachment" "mainnet_quorum_recovery_ssm" {
  role       = aws_iam_role.mainnet_quorum_recovery.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# The managed policy above would also let the host read every parameter in
# Parameter Store (see the module).
module "mainnet_quorum_recovery_no_parameter_reads" {
  source = "../../modules/no-parameter-reads"
  role   = aws_iam_role.mainnet_quorum_recovery.name
}

resource "aws_iam_instance_profile" "mainnet_quorum_recovery" {
  name = "mainnet-quorum-ssm"
  role = aws_iam_role.mainnet_quorum_recovery.name
}

resource "aws_instance" "mainnet_quorum_recovery" {
  region = local.region

  # Attached to the running host; that needs no stop.
  iam_instance_profile = aws_iam_instance_profile.mainnet_quorum_recovery.name

  # The image taken of mainnet-quorum-server on 2026-10-05
  # (mainnet-quorum-access-recovery-20261005), owned by this account. It
  # holds the server as it was before the update to 0.7.0. On this host that
  # old binary answered /health but returned no quorums, and the target
  # group checks only /health. So the order for any host launched from this
  # image is: launch it, update its server and check that /quorums returns
  # the current lists, and only then point serving_instance_id
  # (mainnet.tf) at it, which registers it with the load balancer. Never
  # launch and register in the same apply. The README has the steps.
  ami = "ami-01e626ed8a026c719"

  instance_type = "t3.micro"
  subnet_id     = aws_subnet.public["1"].id

  # No key pair: the image's authorized_keys and the first-boot file below
  # are the only way in.
  vpc_security_group_ids = [
    aws_security_group.mainnet_quorum_recovery_ssh.id,
    module.mainnet.quorum_server_security_group_id,
  ]

  # First boot only: turns password login off, makes new host keys and adds
  # latte's public key for the ubuntu user.
  user_data = file("${path.module}/files/mainnet-quorum-recovery-user-data.yaml")

  # This host serves the mainnet quorum list and holds a role: the API must
  # refuse to terminate it, and the metadata service answers version 2
  # requests only (a version 1 request needs no token, so a request the
  # server could be tricked into making would be enough to read the role's
  # credentials).
  disable_api_termination = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # The server's log is on this disk and is not rotated. It filled the disk
  # on 2026-10-30.
  root_block_device {
    volume_type = "gp2"
    volume_size = 8

    tags = {
      Name        = "mainnet-quorum-server-recovery-20261005"
      Environment = "mainnet"
    }
  }

  tags = {
    Name           = "mainnet-quorum-server-recovery-20261005"
    Environment    = "mainnet"
    SourceInstance = "i-094434fbc0847aac7"
  }

  lifecycle {
    # This is the mainnet quorum list. Remove this line on purpose, never in
    # passing.
    prevent_destroy = true

    # user_data: read at first boot only, and changing it would stop the
    # instance. The host was launched with a longer file that also carried a
    # temporary key, which has since expired and been removed from the host.
    ignore_changes = [user_data]
  }
}
