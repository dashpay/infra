# devposts.dash.org: a Ghost site where developers' posts are published
# through Ghost's Admin API, without the main site's editorial workflow.
#
# One ARM64 host runs Ghost, MySQL and Caddy as a Compose project. The
# instance is disposable: everything that must survive it is on the data
# volume (Ghost's content, the database, the certificate, the database
# passwords, which Ghost version runs), and the address is an Elastic IP.
# Changing the host's files below replaces the instance; the new one mounts
# the volume and starts the same site. Expect a few minutes of downtime.
#
# The name is a record in the Cloudflare zone dash.org, which is not managed
# here: an A record for the address in the output, not proxied (README).
#
# There is no SSH: use SSM Session Manager.

locals {
  devposts = {
    name     = "devposts"
    hostname = "devposts.dash.org"

    instance_type    = "t4g.small"
    data_volume_size = 20

    # The Ghost version a new data volume starts with. After that the volume
    # says which version runs (devposts-update). Changing this replaces the
    # instance, like every change to the host's files, and changes nothing
    # about the site on a volume that has one.
    ghost_version_initial = "6.85.0"

    backup_retention_days = 90

    # What the first-run setup gives a new site. All of it can be changed in
    # Ghost afterwards. Changing it here replaces the instance and changes
    # nothing about a site that exists.
    setup = {
      title            = "Dash Dev Posts"
      owner_name       = "Dash Core Group"
      owner_email      = "infrastructure@dash.org"
      integration_name = "Publisher"
      settings = {
        description = "Development posts from Dash Core Group."
        # No sign-ups: they need mail, and the site has none (README, "Mail").
        members_signup_access = "none"
        # Ghost's ActivityPub feature needs a service behind
        # /.ghost/activitypub/ that this host does not run.
        social_web = false
      }
    }
  }

  devposts_tags = {
    Name    = local.devposts.name
    Service = local.devposts.name
  }
}

# Canonical's current Ubuntu 24.04 ARM64 image. Read at creation only (see
# ignore_changes below).
data "aws_ssm_parameter" "devposts_ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id"
}

data "aws_caller_identity" "devposts" {}

# --- Network -----------------------------------------------------------

resource "aws_security_group" "devposts" {
  name        = local.devposts.name
  description = "devposts: HTTP and HTTPS in, no SSH"
  vpc_id      = aws_vpc.services.id

  tags = local.devposts_tags
}

# Port 80 is needed too: Let's Encrypt validates over it, and Caddy
# redirects it to HTTPS.
resource "aws_vpc_security_group_ingress_rule" "devposts" {
  for_each = { http = 80, https = 443 }

  security_group_id = aws_security_group.devposts.id
  description       = "${each.key} from anywhere"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = each.value
  to_port           = each.value
}

# Out: HTTPS (Docker Hub, AWS, Let's Encrypt, the snap store) and HTTP
# (Ubuntu's package mirrors). Mail, when the site gets it, needs its
# provider's port added here.
resource "aws_vpc_security_group_egress_rule" "devposts" {
  for_each = { http = 80, https = 443 }

  security_group_id = aws_security_group.devposts.id
  description       = "${each.key} out"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = each.value
  to_port           = each.value
}

resource "aws_eip" "devposts" {
  domain       = "vpc"
  ipam_pool_id = data.aws_vpc_ipam_pool.owned.id

  tags = local.devposts_tags

  # The Cloudflare record for the name is this address.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_eip_association" "devposts" {
  allocation_id = aws_eip.devposts.id
  instance_id   = aws_instance.devposts.id
}

# --- Storage -----------------------------------------------------------

resource "aws_ebs_volume" "devposts_data" {
  availability_zone = aws_subnet.services["b"].availability_zone
  size              = local.devposts.data_volume_size
  type              = "gp3"
  encrypted         = true

  tags = merge(local.devposts_tags, { Name = "${local.devposts.name}-data" })

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_volume_attachment" "devposts_data" {
  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.devposts_data.id
  instance_id = aws_instance.devposts.id

  # Detach from a stopped instance, so the file system is never pulled out
  # from under a running database.
  stop_instance_before_detaching = true
}

resource "aws_s3_bucket" "devposts_backup" {
  bucket = "${local.devposts.name}-backups-${data.aws_caller_identity.devposts.account_id}"

  tags = local.devposts_tags
}

resource "aws_s3_bucket_public_access_block" "devposts_backup" {
  bucket = aws_s3_bucket.devposts_backup.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "devposts_backup" {
  bucket = aws_s3_bucket.devposts_backup.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Versioned, because the host's role can write under daily/ and a backup's
# name is predictable: writing over one then leaves the copy of before, and
# the host cannot delete or read a version.
resource "aws_s3_bucket_versioning" "devposts_backup" {
  bucket = aws_s3_bucket.devposts_backup.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "devposts_backup" {
  bucket = aws_s3_bucket.devposts_backup.id

  # After the retention period a backup becomes a noncurrent version, and
  # the same number of days later it is gone.
  rule {
    id     = "expire-backups"
    status = "Enabled"

    filter {
      prefix = "daily/"
    }

    expiration {
      days = local.devposts.backup_retention_days
    }

    noncurrent_version_expiration {
      noncurrent_days = local.devposts.backup_retention_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  # A lone delete marker is what is left of a backup when its last version
  # has expired.
  rule {
    id     = "remove-delete-markers"
    status = "Enabled"

    filter {
      prefix = "daily/"
    }

    expiration {
      expired_object_delete_marker = true
    }
  }

  depends_on = [aws_s3_bucket_versioning.devposts_backup]
}

# --- The host's role ---------------------------------------------------

data "aws_iam_policy_document" "devposts_host_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "devposts_host" {
  # The host can add a backup and cannot read or delete one. Writing over
  # one leaves the copy of before: the bucket is versioned.
  statement {
    sid       = "WriteBackups"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.devposts_backup.arn}/daily/*"]
  }

  # See bootstrap.sh: the record that a data volume was formatted once.
  statement {
    sid       = "RecordInitialisedVolumes"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.devposts_backup.arn}/volumes/*"]
  }

  statement {
    sid       = "LookUpInitialisedVolumes"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.devposts_backup.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["volumes/*"]
    }
  }

  # See setup.py: a new site hands its owner's password and its Admin API
  # key to whoever built it, who deletes the parameters.
  statement {
    sid       = "HandOverFirstCredentials"
    actions   = ["ssm:PutParameter"]
    resources = ["arn:aws:ssm:us-west-2:${data.aws_caller_identity.devposts.account_id}:parameter/devposts/handoff/*"]
  }
}

resource "aws_iam_role" "devposts_host" {
  name               = "${local.devposts.name}-host"
  description        = "The devposts host: SSM access, its backups, its first credentials"
  assume_role_policy = data.aws_iam_policy_document.devposts_host_trust.json

  tags = local.devposts_tags
}

resource "aws_iam_role_policy" "devposts_host" {
  name   = "${local.devposts.name}-host"
  role   = aws_iam_role.devposts_host.id
  policy = data.aws_iam_policy_document.devposts_host.json
}

resource "aws_iam_role_policy_attachment" "devposts_host_ssm" {
  role       = aws_iam_role.devposts_host.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# The managed policy above would also let the host read every parameter in
# Parameter Store (see the module). The host writes its first credentials
# there (above) and never reads one.
module "devposts_host_no_parameter_reads" {
  source = "../../modules/no-parameter-reads"
  role   = aws_iam_role.devposts_host.name
}

resource "aws_iam_instance_profile" "devposts_host" {
  name = "${local.devposts.name}-host"
  role = aws_iam_role.devposts_host.name
}

# --- Host --------------------------------------------------------------

locals {
  # Read by the host's scripts and by Compose: plain values, no quotes.
  devposts_host_env = <<-EOT
    DEVPOSTS_HOSTNAME=${local.devposts.hostname}
    DEVPOSTS_REGION=us-west-2
    DEVPOSTS_VOLUME_ID=${aws_ebs_volume.devposts_data.id}
    DEVPOSTS_BACKUP_BUCKET=${aws_s3_bucket.devposts_backup.bucket}
    DEVPOSTS_GHOST_VERSION_INITIAL=${local.devposts.ghost_version_initial}
  EOT

  # Runs the bootstrap script until it has succeeded once. A unit, not a
  # cloud-init command, so a step that fails for a passing reason (no way
  # out yet, a mirror down) is tried again, on this boot and on later ones.
  devposts_unit_bootstrap = <<-EOT
    [Unit]
    Description=Set up the devposts host
    After=network-online.target
    Wants=network-online.target
    ConditionPathExists=!/var/lib/devposts/bootstrapped

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/usr/local/sbin/devposts-bootstrap
    TimeoutStartSec=2700
    Restart=on-failure
    RestartSec=60

    [Install]
    WantedBy=multi-user.target
  EOT

  # The volume is mounted with nofail so the host always boots, which means
  # nothing else stops Docker starting without it: it would bring the
  # containers back on empty directories. With this, it waits for the mount
  # and does not start if it fails.
  devposts_dropin_mount = <<-EOT
    [Unit]
    RequiresMountsFor=/srv/devposts
  EOT

  devposts_unit_backup = <<-EOT
    [Unit]
    Description=Back up the devposts site to S3
    RequiresMountsFor=/srv/devposts
    Requires=docker.service
    After=docker.service

    [Service]
    Type=oneshot
    ExecStart=/usr/local/sbin/devposts-backup
  EOT

  devposts_timer_backup = <<-EOT
    [Unit]
    Description=Daily backup of the devposts site

    [Timer]
    OnCalendar=*-*-* 03:27:00 UTC
    Persistent=true

    [Install]
    WantedBy=timers.target
  EOT

  devposts_docker_daemon = jsonencode({
    "log-driver" = "json-file"
    "log-opts"   = { "max-size" = "10m", "max-file" = "5" }
  })

  devposts_files = "${path.module}/files/devposts"

  # Packages are installed by the bootstrap script, not here: the Elastic IP
  # arrives after launch, and cloud-init does not retry a package step that
  # ran before the host had a way out.
  devposts_cloud_config = {
    write_files = [
      { path = "/etc/devposts/host.env", permissions = "0644", content = local.devposts_host_env },
      { path = "/etc/devposts/setup.json", permissions = "0644", content = jsonencode(local.devposts.setup) },
      { path = "/etc/devposts/compose.yaml", permissions = "0644", content = file("${local.devposts_files}/compose.yaml") },
      { path = "/etc/devposts/Caddyfile", permissions = "0644", content = file("${local.devposts_files}/Caddyfile") },
      { path = "/etc/docker/daemon.json", permissions = "0644", content = local.devposts_docker_daemon },
      { path = "/usr/local/sbin/devposts-bootstrap", permissions = "0755", content = file("${local.devposts_files}/bootstrap.sh") },
      { path = "/usr/local/sbin/devposts-compose", permissions = "0755", content = file("${local.devposts_files}/compose.sh") },
      { path = "/usr/local/sbin/devposts-setup", permissions = "0755", content = file("${local.devposts_files}/setup.py") },
      { path = "/usr/local/sbin/devposts-backup", permissions = "0755", content = file("${local.devposts_files}/backup.sh") },
      { path = "/usr/local/sbin/devposts-update", permissions = "0755", content = file("${local.devposts_files}/update.sh") },
      { path = "/usr/local/sbin/devposts-restore", permissions = "0755", content = file("${local.devposts_files}/restore.sh") },
      { path = "/etc/systemd/system/devposts-bootstrap.service", permissions = "0644", content = local.devposts_unit_bootstrap },
      { path = "/etc/systemd/system/docker.service.d/devposts-mount.conf", permissions = "0644", content = local.devposts_dropin_mount },
      { path = "/etc/systemd/system/devposts-backup.service", permissions = "0644", content = local.devposts_unit_backup },
      { path = "/etc/systemd/system/devposts-backup.timer", permissions = "0644", content = local.devposts_timer_backup },
    ]
    runcmd = [
      ["systemctl", "daemon-reload"],
      ["systemctl", "enable", "devposts-bootstrap.service"],
      ["systemctl", "start", "--no-block", "devposts-bootstrap.service"],
    ]
  }

  devposts_user_data = "#cloud-config\n${yamlencode(local.devposts_cloud_config)}"
}

resource "aws_instance" "devposts" {
  ami                    = nonsensitive(data.aws_ssm_parameter.devposts_ubuntu.value)
  instance_type          = local.devposts.instance_type
  subnet_id              = aws_subnet.services["b"].id
  vpc_security_group_ids = [aws_security_group.devposts.id]
  iam_instance_profile   = aws_iam_instance_profile.devposts_host.name

  user_data_base64            = base64gzip(local.devposts_user_data)
  user_data_replace_on_change = true

  # IMDSv2 only, and a hop limit of 1 keeps the containers from reaching the
  # instance role's credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  maintenance_options {
    auto_recovery = "default"
  }

  # Tagged here, not with volume_tags: that argument claims every volume
  # attached to the instance, the data volume included.
  root_block_device {
    volume_type = "gp3"
    volume_size = 20
    encrypted   = true
    tags        = merge(local.devposts_tags, { Name = "${local.devposts.name}-root" })
  }

  tags = local.devposts_tags

  lifecycle {
    ignore_changes = [ami]

    # EC2 takes 16 KB of user data, counted before its base64 encoding. The
    # host's files are sent gzipped; this stops a plan, not a launch, when
    # they outgrow it.
    precondition {
      condition     = length(base64gzip(local.devposts_user_data)) * 3 / 4 <= 16384
      error_message = "The host's files no longer fit in 16 KB of user data, gzipped. Shorten them, or deliver them another way."
    }
  }
}

output "devposts" {
  description = "The devposts site. The Cloudflare record for the name must be an A record for public_ip, not proxied."
  value = {
    url            = "https://${local.devposts.hostname}"
    admin_api      = "https://${local.devposts.hostname}/ghost/api/admin/"
    public_ip      = aws_eip.devposts.public_ip
    instance_id    = aws_instance.devposts.id
    backup_bucket  = aws_s3_bucket.devposts_backup.bucket
    data_volume_id = aws_ebs_volume.devposts_data.id
  }
}
