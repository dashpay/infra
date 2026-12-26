#!/bin/bash
# Sets up the dashmate full node on a new Platform Explorer host and starts it.
# Run once, as root, through SSM:   node-setup.sh testnet|mainnet
#
# dashmate's own `setup` is an interactive wizard. This does what the wizard
# does for a full node, with `dashmate config set`.
#
# Secrets (the database password and the Explorer's Core RPC password) are
# made here, kept in /opt/pe-prod/.secrets (root, 0600) and never printed.
set -euo pipefail

NET=${1:?usage: node-setup.sh testnet|mainnet}
case "$NET" in testnet | mainnet) ;; *) echo "unknown network $NET" >&2; exit 2 ;; esac

# The dashmate release to install. Later upgrades are done on the host.
DASHMATE_VERSION=${DASHMATE_VERSION:-5.1.1}

export DEBIAN_FRONTEND=noninteractive
cloud-init status --wait >/dev/null 2>&1 || true

# --- dashmate, from the release's package, checked against its SHA256SUMS ---
if ! dpkg -s dashmate >/dev/null 2>&1; then
  cd /root
  base="https://github.com/dashpay/platform/releases/download/v${DASHMATE_VERSION}"
  deb="dashmate_${DASHMATE_VERSION}-1_amd64.deb"
  curl -fsSL -o "$deb" "$base/$deb"
  curl -fsSL -o SHA256SUMS "$base/SHA256SUMS"
  want=$(awk -v f="$deb" '$2 == f || $2 == "*" f { print $1 }' SHA256SUMS)
  got=$(sha256sum "$deb" | awk '{ print $1 }')
  [ -n "$want" ] && [ "$want" = "$got" ] || { echo "checksum mismatch for $deb" >&2; exit 1; }
  apt-get install -y "./$deb" >/dev/null
fi

id dashmate >/dev/null 2>&1 || useradd -m -s /bin/bash dashmate
usermod -aG docker dashmate
dm() { sudo -u dashmate -H sh -c "cd ~ && dashmate $*"; }

# --- Secrets ---------------------------------------------------------------
install -d -m 0750 -o root -g root /opt/pe-prod
if [ ! -f /opt/pe-prod/.secrets ]; then
  (
    umask 077
    {
      echo "POSTGRES_PASS=$(openssl rand -hex 24)"
      echo "CORE_RPC_PASSWORD=$(openssl rand -hex 24)"
    } > /opt/pe-prod/.secrets
  )
fi

# --- The node's address ----------------------------------------------------
token=$(curl -s -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
ip=$(curl -s -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/public-ipv4)
[ -n "$ip" ] || { echo "no public address: is the Elastic IP associated?" >&2; exit 1; }

# --- Configuration ---------------------------------------------------------
dm "config default $NET" >/dev/null
# A full node, not a masternode. With this set, dashmate makes the node's
# Tenderdash key by itself.
dm "config set core.masternode.enable false" >/dev/null
dm "config set core.tor.enabled false" >/dev/null
# The mainnet preset has Platform off.
dm "config set platform.enable true" >/dev/null
dm "config set externalIp $ip" >/dev/null
# DAPI is for the Explorer on this host only, and not on 443 (the mainnet
# preset's port), which is Caddy's.
dm "config set platform.gateway.listeners.dapiAndDrive.host 127.0.0.1" >/dev/null
dm "config set platform.gateway.listeners.dapiAndDrive.port 1443" >/dev/null
# No rate limiter on that gateway. Its limit is per caller (150 requests a
# minute by default), and the only caller is the Explorer's API, so every
# visitor of the site would share one allowance: the API then answers
# 500 "rate limited" in any busy minute. The listener is on loopback, so the
# limiter protects nothing.
dm "config set platform.gateway.rateLimiter.enabled false" >/dev/null

# The gateway (envoy) does not start without a certificate and key, even
# with its listener on loopback. They must exist before the first start:
# Docker makes directories of that name in place of missing files.
ssl=/home/dashmate/.dashmate/$NET/platform/gateway/ssl
install -d -o dashmate -g dashmate "$ssl"
if [ ! -f "$ssl/private.key" ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$ssl/private.key" -out "$ssl/bundle.crt" \
    -subj "/CN=$ip" -addext "subjectAltName=IP:$ip" 2>/dev/null
  chown dashmate:dashmate "$ssl/private.key" "$ssl/bundle.crt"
  chmod 600 "$ssl/private.key"
  chmod 644 "$ssl/bundle.crt"
fi
dm "config set platform.gateway.ssl.provider self-signed" >/dev/null
dm "config set platform.gateway.ssl.enabled true" >/dev/null

# The Explorer's own user on Core's RPC. Written into dashmate's config file
# directly, so the password is never on a command line.
python3 - "$NET" <<'PY'
import json, os, sys
net = sys.argv[1]
password = [line.split('=', 1)[1].strip() for line in open('/opt/pe-prod/.secrets') if line.startswith('CORE_RPC_PASSWORD=')][0]
path = '/home/dashmate/.dashmate/config.json'
config = json.load(open(path))
config['configs'][net]['core']['rpc']['users']['explorer'] = {'password': password, 'whitelist': None, 'lowPriority': False}
tmp = path + '.tmp'
with open(tmp, 'w') as f:
    json.dump(config, f, indent=2)
st = os.stat(path)
os.chmod(tmp, st.st_mode)
os.chown(tmp, st.st_uid, st.st_gid)
os.replace(tmp, path)
PY

dm "start"
docker ps --format '{{.Names}}\t{{.Status}}'
