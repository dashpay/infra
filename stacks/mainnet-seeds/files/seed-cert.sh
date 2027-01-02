#!/bin/bash
# Gets and renews the seed's certificate. Run by seed-cert.timer.
#
# It covers the name and the address, as the seeds' certificates always
# have: the SDKs connect by name, others by address. Let's Encrypt gives
# one for an address only under its six-day profile, and dashmate's own
# provider asks for the address alone, so this does it instead.
#
# Does nothing while the host does not have the seed's address, and nothing
# while the certificate is good for three more days.
set -euo pipefail
: "${SEED_NAME:?}" "${SEED_IP:?}"
ACME_SERVER=${ACME_SERVER:-https://acme-v02.api.letsencrypt.org/directory}
ssl=/home/dashmate/.dashmate/mainnet/platform/gateway/ssl
lego=/var/lib/seed/lego

if [ -z "${SEED_SKIP_ADDRESS_CHECK:-}" ]; then
  token=$(curl -fsS -m 5 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
  ip=$(curl -fsS -m 5 -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/public-ipv4 || true)
  if [ "$ip" != "$SEED_IP" ]; then
    echo "this host has ${ip:-no address}, not $SEED_IP: nothing to do"
    exit 0
  fi
fi

# Self-signed is what seed-setup made: its issuer is the name itself.
if openssl x509 -in "$ssl/bundle.crt" -noout -checkend 259200 >/dev/null &&
  ! openssl x509 -in "$ssl/bundle.crt" -noout -issuer | grep -qF "$SEED_NAME"; then
  echo "certificate is good for three more days"
  exit 0
fi

install -d -m 700 "$lego"
docker run --rm --name seed-cert -p 80:80 -v "$lego:/data" goacme/lego:v4.31.0 \
  --server "$ACME_SERVER" --accept-tos --path /data --key-type rsa2048 \
  --http --http.port :80 --disable-cn --domains "$SEED_NAME" --domains "$SEED_IP" \
  run --profile shortlived

crt="$lego/certificates/$SEED_NAME.crt" key="$lego/certificates/$SEED_NAME.key"
openssl x509 -in "$crt" -noout -checkend 259200 >/dev/null
[ "$(openssl x509 -in "$crt" -noout -pubkey)" = "$(openssl pkey -in "$key" -pubout)" ]

# Written into the files that are there, which keep their owner and mode.
cat "$crt" > "$ssl/bundle.crt"
cat "$key" > "$ssl/private.key"
# The gateway reads them when it starts: about three seconds.
docker restart "$(docker ps -q --filter label=com.docker.compose.service=gateway)" >/dev/null
echo "new certificate until $(openssl x509 -in "$crt" -noout -enddate | cut -d= -f2)"
