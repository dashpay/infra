#!/bin/bash
# Sets up the decisions service beside the PR Hygiene service. Run by
# decisions-setup.service on a new instance until it succeeds once; every
# step is safe to repeat.
#
# It runs after pr-hygiene-bootstrap, which installs the packages and mounts
# the data volume, and it is a unit of its own so that a failure here never
# holds up the PR Hygiene service. Everything of the decisions service that
# must survive the instance is under /srv/pr-hygiene/decisions on that
# volume: the database, the record of which image is deployed and the
# sign-in App's client secret. Its
# certificate is in /etc/letsencrypt, which already points at the volume.
set -euo pipefail

. /etc/decisions/host.env

mnt=/srv/pr-hygiene
if ! mountpoint -q "$mnt"; then
  echo "$mnt is not mounted yet (pr-hygiene-bootstrap has not finished)" >&2
  exit 1
fi

root="$mnt/decisions"
install -d -m 0755 "$root"
install -d -o "$DEC_SERVICE_UID" -g "$DEC_SERVICE_UID" -m 0700 "$root/data" "$root/backup"
# secrets/ holds the sign-in App's client secret (decisions-secret), for root
# only. It is not part of the backup.
install -d -m 0700 "$root/deploy" "$root/secrets"

# The plain-HTTP side: the certificate challenge and the redirect. A file
# nginx refuses is taken out again, so the PR Hygiene service keeps its proxy.
install -m 0644 /etc/decisions/nginx-http.conf /etc/nginx/conf.d/decisions-http.conf
if ! nginx -t; then
  rm -f /etc/nginx/conf.d/decisions-http.conf
  exit 1
fi
systemctl reload-or-restart nginx

systemctl enable --now decisions-backup.timer
systemctl enable decisions-tls.service
systemctl start --no-block decisions-tls.service

# Starts the last image that became ready. A new service has none until its
# first deploy, and the unit's condition then skips the start.
systemctl enable decisions.service
systemctl start --no-block decisions.service

# Follows releases from here on. Its first runs find the service still
# starting, or nothing deployed, and do nothing. The wake listener starts
# only when its token is on the data volume; without it the timer does the
# work alone.
id -u decisions-wake > /dev/null 2>&1 ||
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin decisions-wake
systemctl enable --now decisions-follow.timer decisions-follow.path
systemctl enable decisions-wake.service
systemctl start --no-block decisions-wake.service

install -d -m 0755 /var/lib/pr-hygiene
touch /var/lib/pr-hygiene/decisions-set-up
echo "decisions setup complete"
