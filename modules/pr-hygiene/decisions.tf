# The decisions service (dashpay/pr-status-viewer, crates/decisions-service),
# as a second service on this host. Off unless var.decisions is set.
#
# It shares the instance, nginx, the Elastic IP, the data volume and the
# backup bucket with the PR Hygiene service, and nothing else: its own
# container on its own loopback port, its own host name and certificate, its
# own folder on the volume (/srv/pr-hygiene/decisions), its own prefix in the
# bucket (decisions/daily/), its own systemd units and its own deploy
# document. Its setup is a unit of its own that runs after the PR Hygiene
# bootstrap, so a failure in it does not hold that service up.
#
# The image is public, at var.decisions.image_repository, and always runs by
# digest. The host follows releases by itself: decisions-follow asks the
# registry which image the tag "stable" names and deploys it after a backup
# (files/decisions/follow.sh). It is started by a wake hook of the status
# console when GitHub announces the image (files/decisions/wake.sh), and by
# a timer every 15 minutes in case a wake was lost. The SSM document below
# deploys one digest by hand.

locals {
  decisions_on = var.decisions != null

  dec_hostname  = local.decisions_on ? var.decisions.hostname : ""
  dec_signin    = local.decisions_on ? var.decisions.signin_client_id != null : false
  dec_deploy_by = local.decisions_on ? var.decisions.github_repository : null

  # The loopback port nginx reaches it on. 8080 is the PR Hygiene service's.
  dec_port = 8081

  dec_host_env = join("\n", [
    "DEC_HOSTNAME=${local.dec_hostname}",
    "DEC_PORT=${local.dec_port}",
    "DEC_REGION=${local.region}",
    "DEC_IMAGE_REPOSITORY=${local.decisions_on ? var.decisions.image_repository : ""}",
    "DEC_BACKUP_BUCKET=${aws_s3_bucket.backup.bucket}",
    "DEC_SERVICE_UID=${local.service_uid}",
    # Empty while sign-in is off.
    "DEC_SIGNIN_CLIENT_ID=${local.dec_signin ? var.decisions.signin_client_id : ""}",
    # Empty while there is no wake hook: releases are then found by the timer.
    "DEC_WAKE_URL=${try(coalesce(var.decisions.wake_hook_url), "")}",
    "",
  ])

  dec_nginx_vars = { hostname = local.dec_hostname, port = local.dec_port }

  # Runs the setup script until it has succeeded once, like the bootstrap
  # unit. After the bootstrap, which mounts the volume; if that has failed,
  # the script stops at the missing mount and is tried again.
  dec_unit_setup = <<-EOT
    [Unit]
    Description=Set up the decisions service on the PR Hygiene host
    After=network-online.target pr-hygiene-bootstrap.service
    Wants=network-online.target
    ConditionPathExists=!/var/lib/pr-hygiene/decisions-set-up

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/usr/local/sbin/decisions-setup
    TimeoutStartSec=600
    Restart=on-failure
    RestartSec=60

    [Install]
    WantedBy=multi-user.target
  EOT

  # A systemd unit, not a container with a restart policy: the client secret
  # has to be copied into memory before every start, also after a reboot. The
  # conditions skip the start while no image has been deployed.
  #
  # Wants, not Requires, on Docker: a stop of Docker (a package update stops
  # and starts it) would stop a unit that requires it for good. This way the
  # container's end is a failure, and Restart brings it back once Docker is.
  dec_unit_service = <<-EOT
    [Unit]
    Description=Decisions service (container)
    After=docker.service network-online.target
    Wants=docker.service network-online.target
    RequiresMountsFor=/srv/pr-hygiene
    ConditionPathExists=|/srv/pr-hygiene/decisions/deploy/image
    ConditionPathExists=|/run/decisions-next-image
    # Keep trying, for example while Docker is not up yet after a boot.
    StartLimitIntervalSec=0

    [Service]
    Type=exec
    UMask=0077
    RuntimeDirectory=decisions
    RuntimeDirectoryMode=0700
    ExecStartPre=-/usr/bin/docker rm --force decisions
    ExecStart=/usr/local/sbin/decisions-run
    ExecStop=/usr/bin/docker stop -t 20 decisions
    Restart=always
    RestartSec=15
    TimeoutStartSec=180
    TimeoutStopSec=30

    [Install]
    WantedBy=multi-user.target
  EOT

  dec_unit_tls = <<-EOT
    [Unit]
    Description=Obtain the TLS certificate and turn on HTTPS for the decisions service
    After=network-online.target nginx.service
    Wants=network-online.target
    RequiresMountsFor=/srv/pr-hygiene

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/usr/local/sbin/decisions-tls
    # Let's Encrypt allows five failed validations an hour for a host name.
    Restart=on-failure
    RestartSec=900

    [Install]
    WantedBy=multi-user.target
  EOT

  dec_unit_backup = <<-EOT
    [Unit]
    Description=Back up the decisions register to S3
    Requires=docker.service
    After=docker.service
    RequiresMountsFor=/srv/pr-hygiene

    [Service]
    Type=oneshot
    ExecStart=/usr/local/sbin/decisions-backup
  EOT

  dec_timer_backup = <<-EOT
    [Unit]
    Description=Daily backup of the decisions register

    [Timer]
    OnCalendar=*-*-* 03:47:00 UTC
    Persistent=true

    [Install]
    WantedBy=timers.target
  EOT

  # The longest run: a backup, then decisions-deploy's 420 s, then putting
  # the database back.
  dec_unit_follow = <<-EOT
    [Unit]
    Description=Deploy a new release of the decisions service when there is one
    Requires=docker.service
    After=docker.service network-online.target
    Wants=network-online.target
    RequiresMountsFor=/srv/pr-hygiene

    [Service]
    Type=oneshot
    # The wake is taken off the spool before the look, so one that arrives
    # during a run starts another when this one ends.
    ExecStartPre=/bin/rm -f /run/decisions-wake/wake
    ExecStart=/usr/local/sbin/decisions-follow
    TimeoutStartSec=900
  EOT

  # The fallback: a wake makes a deploy prompt, this makes it certain.
  dec_timer_follow = <<-EOT
    [Unit]
    Description=Look for a new release of the decisions service every 15 minutes

    [Timer]
    OnCalendar=*:0/15
    RandomizedDelaySec=120

    [Install]
    WantedBy=timers.target
  EOT

  dec_path_follow = <<-EOT
    [Unit]
    Description=Look for a new release of the decisions service when the wake hook fires

    [Path]
    DirectoryNotEmpty=/run/decisions-wake
    Unit=decisions-follow.service

    [Install]
    WantedBy=multi-user.target
  EOT

  # The listener: one outbound HTTPS request at a time, as a user that can
  # do nothing else here. Its token is on the data volume, so a new instance
  # has it; while there is none the unit does not start and the timer does
  # the work alone. The spool is kept over a restart, so a wake that is
  # waiting is not lost with it.
  dec_unit_wake = <<-EOT
    [Unit]
    Description=Wake listener of the decisions service (asks the status console; GitHub does not reach this host through it)
    After=network-online.target
    Wants=network-online.target
    RequiresMountsFor=/srv/pr-hygiene
    ConditionPathExists=/srv/pr-hygiene/decisions/secrets/wake-token

    [Service]
    Type=exec
    User=decisions-wake
    Group=decisions-wake
    ExecStart=/usr/local/sbin/decisions-wake
    Restart=always
    RestartSec=15
    RuntimeDirectory=decisions-wake
    RuntimeDirectoryMode=0755
    RuntimeDirectoryPreserve=yes
    StateDirectory=decisions-wake
    StateDirectoryMode=0700
    LoadCredential=token:/srv/pr-hygiene/decisions/secrets/wake-token
    UMask=0022
    NoNewPrivileges=yes
    ProtectSystem=strict
    ProtectHome=yes
    PrivateTmp=yes
    PrivateDevices=yes
    CapabilityBoundingSet=
    MemoryMax=64M

    [Install]
    WantedBy=multi-user.target
  EOT

  dec_write_files = local.decisions_on ? [
    { path = "/etc/decisions/host.env", permissions = "0644", content = local.dec_host_env },
    { path = "/etc/decisions/nginx-http.conf", permissions = "0644", content = templatefile("${path.module}/files/decisions/nginx-http.conf.tftpl", local.dec_nginx_vars) },
    { path = "/etc/decisions/nginx-tls.conf", permissions = "0644", content = templatefile("${path.module}/files/decisions/nginx-tls.conf.tftpl", local.dec_nginx_vars) },
    { path = "/usr/local/sbin/decisions-setup", permissions = "0755", content = file("${path.module}/files/decisions/setup.sh") },
    { path = "/usr/local/sbin/decisions-run", permissions = "0755", content = file("${path.module}/files/decisions/run.sh") },
    { path = "/usr/local/sbin/decisions-deploy", permissions = "0755", content = file("${path.module}/files/decisions/deploy.sh") },
    { path = "/usr/local/sbin/decisions-tls", permissions = "0755", content = file("${path.module}/files/decisions/tls.sh") },
    { path = "/usr/local/sbin/decisions-backup", permissions = "0755", content = file("${path.module}/files/decisions/backup.sh") },
    { path = "/usr/local/sbin/decisions-secret", permissions = "0755", content = file("${path.module}/files/decisions/secret.sh") },
    { path = "/usr/local/sbin/decisions-follow", permissions = "0755", content = file("${path.module}/files/decisions/follow.sh") },
    { path = "/usr/local/sbin/decisions-wake", permissions = "0755", content = file("${path.module}/files/decisions/wake.sh") },
    { path = "/etc/systemd/system/decisions-setup.service", permissions = "0644", content = local.dec_unit_setup },
    { path = "/etc/systemd/system/decisions.service", permissions = "0644", content = local.dec_unit_service },
    { path = "/etc/systemd/system/decisions-tls.service", permissions = "0644", content = local.dec_unit_tls },
    { path = "/etc/systemd/system/decisions-backup.service", permissions = "0644", content = local.dec_unit_backup },
    { path = "/etc/systemd/system/decisions-backup.timer", permissions = "0644", content = local.dec_timer_backup },
    { path = "/etc/systemd/system/decisions-follow.service", permissions = "0644", content = local.dec_unit_follow },
    { path = "/etc/systemd/system/decisions-follow.timer", permissions = "0644", content = local.dec_timer_follow },
    { path = "/etc/systemd/system/decisions-follow.path", permissions = "0644", content = local.dec_path_follow },
    { path = "/etc/systemd/system/decisions-wake.service", permissions = "0644", content = local.dec_unit_wake },
  ] : []

  # After the bootstrap unit's own lines, which run daemon-reload first.
  dec_runcmd = local.decisions_on ? [
    ["systemctl", "enable", "decisions-setup.service"],
    ["systemctl", "start", "--no-block", "decisions-setup.service"],
  ] : []
}

# The same address as the PR Hygiene service: nginx tells the two apart by
# name.
resource "aws_route53_record" "decisions" {
  count = local.decisions_on ? 1 : 0

  zone_id = var.zone_id
  name    = local.dec_hostname
  type    = "A"
  ttl     = 300
  records = [aws_eip.this.public_ip]
}

# --- The host's part ---------------------------------------------------

# Added to the host's role: write this service's backups. The sign-in App's
# client secret is not in AWS at all: it is a file on the host's data volume
# (files/decisions/secret.sh), so it is in no Terraform state and no
# parameter.
data "aws_iam_policy_document" "host_decisions" {
  count = local.decisions_on ? 1 : 0

  statement {
    sid       = "WriteDecisionsBackups"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.backup.arn}/decisions/daily/*"]
  }
}

resource "aws_iam_role_policy" "host_decisions" {
  count = local.decisions_on ? 1 : 0

  name   = "${var.name}-host-decisions"
  role   = aws_iam_role.host.id
  policy = data.aws_iam_policy_document.host_decisions[0].json
}

# --- Deploys -----------------------------------------------------------

resource "aws_ssm_document" "decisions_deploy" {
  count = local.decisions_on ? 1 : 0

  name            = "decisions-deploy"
  document_type   = "Command"
  document_format = "YAML"

  content = yamlencode({
    schemaVersion = "2.2"
    description   = "Deploy one image of the decisions service, by digest. Goes back to the previous image if the new one does not answer."
    parameters = {
      digest = {
        type           = "String"
        description    = "Digest of an image in ${var.decisions.image_repository}."
        allowedPattern = "^sha256:[a-f0-9]{64}$"
      }
    }
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "deploy"
      inputs = {
        # The script's own worst case is 420 s, rollback included (its
        # header has the sum).
        timeoutSeconds = "600"
        # The pattern above admits hex and a colon only; the script checks
        # it again.
        runCommand = ["/usr/local/sbin/decisions-deploy '{{ digest }}'"]
      }
    }]
  })

  tags = merge(local.tags, { Name = "decisions-deploy" })
}

# A role for a job in the service's own repository, so that publishing a
# release can deploy it. Off until var.decisions.github_repository is set,
# and set it only once that repository has the environment, restricted to
# release tags or the protected branch: GitHub creates an environment that a
# workflow names and that does not exist, with no restriction at all, so a
# role that trusts a missing environment trusts every branch.
#
# The role can run the one document on this host and read the result. It has
# no shell on the host and pushes nothing here: the image comes from the
# repository's own package.
data "aws_iam_policy_document" "decisions_deploy" {
  count = local.dec_deploy_by != null ? 1 : 0

  statement {
    sid       = "RunTheDeployDocument"
    actions   = ["ssm:SendCommand"]
    resources = [aws_ssm_document.decisions_deploy[0].arn]
  }

  statement {
    sid       = "OnThisHostOnly"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:aws:ec2:${local.region}:${local.account_id}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Service"
      values   = [var.name]
    }
  }

  # As for the PR Hygiene deploy role: these actions take no resource, so
  # the role can read the output of other Run Command invocations in this
  # account and region.
  statement {
    sid = "ReadTheResult"
    actions = [
      "ssm:ListCommandInvocations",
      "ssm:ListCommands",
    ]
    resources = ["*"]
  }
}

module "decisions_deploy_role" {
  count  = local.dec_deploy_by != null ? 1 : 0
  source = "../github-oidc-role"

  name              = "decisions-deploy"
  oidc_provider_arn = var.github_oidc_provider_arn
  subjects          = ["repo:${var.decisions.github_repository}:environment:${var.decisions.github_environment}"]
  policy_json       = data.aws_iam_policy_document.decisions_deploy[0].json
}
