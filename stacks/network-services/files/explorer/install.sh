#!/bin/bash
# Installs the Explorer's files on a Platform Explorer host. Run as root from
# a directory that holds this file's neighbours:   install.sh testnet|mainnet
#
# It writes /opt/pe-prod/{docker-compose.yml,Caddyfile,.env} and the dump job.
# It starts and restarts nothing: bring changes in with
#   cd /opt/pe-prod && docker compose up -d --no-deps <service>
# one service at a time.
set -euo pipefail

NET=${1:?usage: install.sh testnet|mainnet}
here=$(cd "$(dirname "$0")" && pwd)
[ -f "$here/env.$NET" ] || { echo "no env.$NET beside install.sh" >&2; exit 2; }
[ -f /opt/pe-prod/.secrets ] || { echo "/opt/pe-prod/.secrets is missing: run node-setup.sh first" >&2; exit 1; }

install -d -m 0750 -o root -g root /opt/pe-prod
install -m 0644 "$here/docker-compose.yml" /opt/pe-prod/docker-compose.yml
install -m 0644 "$here/Caddyfile" /opt/pe-prod/Caddyfile

# .env: the network's settings, then the host's two secrets.
(
  umask 077
  {
    grep -v '^#' "$here/env.$NET"
    cat /opt/pe-prod/.secrets
  } > /opt/pe-prod/.env.new
)
mv /opt/pe-prod/.env.new /opt/pe-prod/.env

# Moving a service to an image from the registry.
install -m 0755 "$here/pe-set-image" /usr/local/sbin/pe-set-image

# The nightly database dump.
install -m 0755 "$here/pe-db-backup" /usr/local/sbin/pe-db-backup
install -m 0755 "$here/pe-db-restore-test" /usr/local/sbin/pe-db-restore-test
install -m 0644 "$here/pe-db-backup.service" /etc/systemd/system/pe-db-backup.service
install -m 0644 "$here/pe-db-backup.timer" /etc/systemd/system/pe-db-backup.timer
systemctl daemon-reload
systemctl enable --now pe-db-backup.timer >/dev/null

(cd /opt/pe-prod && docker compose config --quiet) && echo "compose file and .env are valid for $NET"
