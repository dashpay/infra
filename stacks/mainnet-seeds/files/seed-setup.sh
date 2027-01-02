#!/bin/bash
# Sets up the dashmate full node of a mainnet seed and starts it. Run by
# seed-setup.service until it has succeeded once; safe to run again.
#
# dashmate's own `setup` is an interactive wizard. This does what it does
# for a full node, with `dashmate config set`.
set -euo pipefail
: "${SEED_NAME:?}" "${SEED_IP:?}"

# The release a new host starts with. Later upgrades are done on the host.
# The checksum is that of its ARM64 package; change the two together.
DASHMATE_VERSION=${DASHMATE_VERSION:-5.1.3}
DASHMATE_SHA256=${DASHMATE_SHA256:-fcd6451b37f26b593e126d039cc5991ff8eb0bcfd664cc831d9c60dc466c4aac}
NET=mainnet
HOME_DIR=/home/dashmate/.dashmate
export DEBIAN_FRONTEND=noninteractive

# Core takes memory in bursts, most of all while it syncs.
if ! swapon --show=NAME --noheadings | grep -qx /swapfile; then
  if [ "$(blkid -p -s TYPE -o value /swapfile 2>/dev/null)" != swap ]; then
    rm -f /swapfile
    fallocate -l 8G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile
  fi
  swapon /swapfile
fi
grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab

# Keep container logs from filling the disk, and the node running while
# Docker itself is updated.
mkdir -p /etc/docker
echo '{ "log-driver": "json-file", "log-opts": { "max-size": "100m", "max-file": "5" }, "live-restore": true }' > /etc/docker/daemon.json
# A run that was cut off in the middle of an install is put right first.
# `configure` alone passes over a package that is only half installed.
installed() { [ "$(dpkg-query -W -f='${Status}' dashmate 2>/dev/null)" = 'install ok installed' ]; }
installed || dpkg --remove --force-remove-reinstreq dashmate || true
dpkg --configure -a || true
apt-get -o DPkg::Lock::Timeout=600 update
apt-get -o DPkg::Lock::Timeout=600 install -y openssl
docker compose version >/dev/null 2>&1 || apt-get -o DPkg::Lock::Timeout=600 install -y docker.io docker-compose-v2

# dashmate, from the release's package. Its checksum is written down here,
# because whoever could replace the package could replace the SHA256SUMS
# beside it.
if ! installed; then
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  deb="dashmate_${DASHMATE_VERSION}-1_$(dpkg --print-architecture).deb"
  curl -fsSL --retry 5 -o "$dir/$deb" "https://github.com/dashpay/platform/releases/download/v${DASHMATE_VERSION}/$deb"
  echo "$DASHMATE_SHA256  $dir/$deb" | sha256sum -c --strict -
  chmod 755 "$dir"
  apt-get -o DPkg::Lock::Timeout=600 install -y "$dir/$deb"
fi

id dashmate >/dev/null 2>&1 || useradd -m -s /bin/bash dashmate
usermod -aG docker dashmate
dm() { (cd /home/dashmate && sudo -u dashmate -H dashmate "$@"); }

dm config default "$NET" >/dev/null
# A full node, not a masternode. dashmate then makes the node's Tenderdash
# key by itself.
dm config set core.masternode.enable false >/dev/null
dm config set core.tor.enabled false >/dev/null
# The mainnet preset has Platform off.
dm config set platform.enable true >/dev/null
# The seed's own address from the start, also while the host still syncs on
# another one: nothing has to be changed or restarted when it gets it.
dm config set externalIp "$SEED_IP" >/dev/null
# `file`: dashmate leaves the certificate to seed-cert. With `self-signed`
# its gateway also takes unencrypted connections on 443.
dm config set platform.gateway.ssl.provider file >/dev/null
dm config set platform.gateway.ssl.enabled true >/dev/null

# The gateway does not start without a certificate. This one is replaced by
# seed-cert once the host has the seed's address. It has to be there before
# the first start: Docker makes directories in place of missing files.
ssl=$HOME_DIR/$NET/platform/gateway/ssl
install -d -o dashmate -g dashmate "$ssl"
if [ ! -s "$ssl/private.key" ] || [ ! -s "$ssl/bundle.crt" ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$ssl/private.key" -out "$ssl/bundle.crt" -subj "/CN=$SEED_NAME" \
    -addext "subjectAltName=DNS:$SEED_NAME,IP:$SEED_IP" 2>/dev/null
  chown dashmate:dashmate "$ssl/private.key" "$ssl/bundle.crt"
  chmod 600 "$ssl/private.key"
fi

# Passwords of its own for Core's RPC, in place of the preset's. Written to
# the file directly, so that none is ever on a command line.
python3 - "$HOME_DIR/config.json" "$NET" <<'PY'
import json, os, secrets, sys
path, net = sys.argv[1:]
config = json.load(open(path))
for user in config['configs'][net]['core']['rpc']['users'].values():
    if user['password'] == 'rpcpassword':
        user['password'] = secrets.token_hex(24)
st = os.stat(path)
with open(path + '.tmp', 'w') as f:
    json.dump(config, f, indent=2)
os.chmod(path + '.tmp', 0o600)
os.chown(path + '.tmp', st.st_uid, st.st_gid)
os.replace(path + '.tmp', path)
PY
dm config render >/dev/null

# seed-cert's image, now rather than while clients wait for the certificate.
docker pull -q goacme/lego:v4.31.0@sha256:9b1cac84ffee7c9117cad9b18bf2a3e527a4eea0e439f852f56f63b351c8cb7b

# dashmate does not start a node of which something runs already, which is
# how a run that was cut off here leaves it. Stop it; the next run starts it.
dm start || { dm stop --force; exit 1; }
install -d /var/lib/seed
touch /var/lib/seed/done
