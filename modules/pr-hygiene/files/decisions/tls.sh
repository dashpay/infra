#!/bin/bash
# Obtains the decisions service's certificate from Let's Encrypt if the data
# volume does not already hold one, then turns on its HTTPS side in nginx.
#
# Run by decisions-tls.service, which retries every 15 minutes until this
# succeeds: on a new host the DNS record and the Elastic IP may arrive a
# little after the first boot. Renewal runs from certbot's own timer, as for
# the PR Hygiene service's certificate.
set -euo pipefail

. /etc/decisions/host.env

live="/etc/letsencrypt/live/$DEC_HOSTNAME"
if [ ! -s "$live/fullchain.pem" ]; then
  certbot certonly --non-interactive --agree-tos --register-unsafely-without-email \
    --webroot -w /var/www/acme -d "$DEC_HOSTNAME" \
    --deploy-hook 'systemctl reload-or-restart nginx'
fi

# A file nginx refuses is taken out again, so the PR Hygiene service keeps
# its proxy.
install -m 0644 /etc/decisions/nginx-tls.conf /etc/nginx/conf.d/decisions-tls.conf
if ! nginx -t; then
  rm -f /etc/nginx/conf.d/decisions-tls.conf
  exit 1
fi
systemctl reload-or-restart nginx
