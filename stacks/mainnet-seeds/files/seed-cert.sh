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
  ip=$(curl -fsS -m 5 -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/public-ipv4)
  if [ "$ip" != "$SEED_IP" ]; then
    echo "this host has $ip, not $SEED_IP: nothing to do"
    exit 0
  fi
fi

# Good: three more days (or $3 seconds), for the name and the address, a key
# that belongs to it, and not the self-signed one from seed-setup, whose
# issuer is the name itself.
good() {
  openssl x509 -in "$1" -noout -checkend "${3:-259200}" >/dev/null 2>&1 &&
    openssl x509 -in "$1" -noout -checkhost "$SEED_NAME" | grep -q "does match" &&
    openssl x509 -in "$1" -noout -checkip "$SEED_IP" | grep -q "does match" &&
    ! openssl x509 -in "$1" -noout -issuer | grep -qF "$SEED_NAME" &&
    [ "$(openssl x509 -in "$1" -noout -pubkey)" = "$(openssl pkey -in "$2" -pubout 2>/dev/null)" ]
}
fingerprint() { openssl x509 -noout -fingerprint -sha256 2>/dev/null || true; }

crt="$lego/certificates/$SEED_NAME.crt" key="$lego/certificates/$SEED_NAME.key"
if ! good "$ssl/bundle.crt" "$ssl/private.key"; then
  # An order that was fetched but not installed is used, not repeated.
  if ! good "$crt" "$key"; then
    install -d -m 700 "$lego"
    docker rm -f seed-cert >/dev/null 2>&1 || true
    docker run --rm --name seed-cert -p 80:80 -v "$lego:/data" \
      goacme/lego:v4.31.0@sha256:9b1cac84ffee7c9117cad9b18bf2a3e527a4eea0e439f852f56f63b351c8cb7b \
      --server "$ACME_SERVER" --accept-tos --path /data --key-type rsa2048 \
      --http --http.port :80 --disable-cn --domains "$SEED_NAME" --domains "$SEED_IP" \
      run --profile shortlived
    good "$crt" "$key" 3600
  fi
  # Written into the files that are there, which keep their owner and mode.
  cat "$crt" > "$ssl/bundle.crt"
  cat "$key" > "$ssl/private.key"
fi

# The gateway reads them when it starts: about three seconds. Compared with
# what it serves, so that a restart that did not happen is made up for.
served() {
  echo | timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$SEED_NAME" 2>/dev/null | fingerprint || true
}
want=$(fingerprint < "$ssl/bundle.crt")
if [ "$(served)" != "$want" ]; then
  gateway=$(docker ps -aq --filter label=com.docker.compose.service=gateway)
  docker update --restart unless-stopped "$gateway" >/dev/null
  docker restart "$gateway" >/dev/null
  echo "gateway restarted"
  for _ in $(seq 20); do
    [ "$(served)" = "$want" ] && break
    sleep 2
  done
  [ "$(served)" = "$want" ] || { echo "the gateway does not serve the certificate" >&2; exit 1; }
fi
echo "certificate until $(openssl x509 -in "$ssl/bundle.crt" -noout -enddate | cut -d= -f2)"
