#!/bin/bash
# Builds the host side of platform-sync. Run as root from this directory.
# Safe to run again: it keeps the filesystem, the dashmate home and all data.
#
# Assembled from the commands used to build ubuntu-server-2 on 2026-11-20.
# Those commands were run step by step; this script as a whole has not been
# run on an empty host yet. What was added on 2026-12-26 (the checksum, the
# root-only request spool, the nightly timer) was tried against scratch files
# only, not on a host.
set -euo pipefail

S=/srv/platform-sync
SIZE=${SIZE:-120G}
# The dashmate tarball and its sha256. What is in it is unpacked and run as root below, so a
# download that does not have this sum is not unpacked. The sum is the one GitHub publishes
# beside the asset on the release page (and as "digest" in its API), read on 2026-12-26; the
# release carries no checksum file of its own for dashmate. Another DASHMATE_URL needs its
# own DASHMATE_SHA256.
DASHMATE_PINNED_URL=https://github.com/dashpay/platform/releases/download/v5.1.0-dev.2/dashmate-v5.1.0-dev.2-3a5da22021-linux-x64.tar.gz
DASHMATE_PINNED_SHA256=b20e27539aa7b8bb698e10d643c284eaa99dbe804895c8aed549f7cd46a23bbe
DASHMATE_URL=${DASHMATE_URL:-$DASHMATE_PINNED_URL}
if [ "$DASHMATE_URL" = "$DASHMATE_PINNED_URL" ]; then DASHMATE_SHA256=${DASHMATE_SHA256:-$DASHMATE_PINNED_SHA256}; fi
# The mainnet observer on this host: the only peer the mainnet stack talks to.
OBSERVER_TD_RPC=${OBSERVER_TD_RPC:-http://127.0.0.1:26657}
TESTNET_SUBNET=172.30.24.0/24
MAINNET_SUBNET=172.30.25.0/24
MAINNET_GATEWAY=172.30.25.1
# The mounts are "nofail", which also means boot does not wait for them. Docker must:
# a container that starts first would bind the empty directory underneath instead.
BEFORE_DOCKER=x-systemd.before=docker.service
here=$(cd "$(dirname "$0")" && pwd)

dm() { DASHMATE_HOME_DIR=$S/home "$S/dashmate/bin/dashmate" "$@"; }

# 1. A filesystem of fixed size, so the sync can never fill the root disk.
if ! mountpoint -q "$S"; then
  if [ ! -e "$S.img" ]; then
    fallocate -l "$SIZE" "$S.img"
    chmod 600 "$S.img"
    mkfs.ext4 -q -m 0 -L platform-sync "$S.img"
  fi
  mkdir -p "$S"
  grep -q "^$S.img " /etc/fstab || echo "$S.img $S ext4 loop,nofail,noatime,$BEFORE_DOCKER 0 2" >> /etc/fstab
  systemctl daemon-reload
  mount "$S"
fi
mkdir -p "$S"/{dashmate,home,data,state,runs,bin,dl} "$S"/spool/{requests,status/results} "$S"/ram/{testnet,mainnet}
# Drive and Tenderdash state in memory, with a fixed size per network (see README, "Disk and memory").
for line in "tmpfs $S/ram/testnet tmpfs size=${TESTNET_STATE:-16g},mode=0700,noatime,nofail,$BEFORE_DOCKER 0 0" \
            "tmpfs $S/ram/mainnet tmpfs size=${MAINNET_STATE:-8g},mode=0700,noatime,nofail,$BEFORE_DOCKER 0 0"; do
  grep -q "^tmpfs $(echo "$line" | cut -d' ' -f2) " /etc/fstab || echo "$line" >> /etc/fstab
done
# The request spool: 1 MiB of memory and 64 files, root's alone. Only root asks for a replay
# (the release watcher, the nightly timer, the command line). A host built before 2026-12-26
# has this line with the GitHub runner's uid as owner: there the line is replaced, and the
# mounted directory is re-owned below, because tmpfs takes no owner or mode on a remount.
spool="tmpfs $S/spool/requests tmpfs size=1m,nr_inodes=64,uid=0,gid=0,mode=0700,noatime,nodev,nosuid,noexec,nofail,$BEFORE_DOCKER 0 0"
if ! grep -q "^tmpfs $S/spool/requests " /etc/fstab; then
  echo "$spool" >> /etc/fstab
elif ! grep -qxF "$spool" /etc/fstab; then
  sed -i "s|^tmpfs $S/spool/requests .*|$spool|" /etc/fstab
fi
systemctl daemon-reload
for m in ram/testnet ram/mainnet spool/requests; do mountpoint -q "$S/$m" || mount "$S/$m"; done
chown root:root "$S/spool/requests"
chmod 700 "$S/spool/requests"
chmod 755 "$S" "$S/spool" "$S/spool/status" "$S/spool/status/results"
chmod 700 "$S"/{home,data,state,runs}

# 2. dashmate, as a renderer of configuration. It is never used to start or stop anything.
if [ ! -x "$S/dashmate/bin/dashmate" ] || [ "$(cat "$S/dl/url" 2>/dev/null)" != "$DASHMATE_URL" ]; then
  if [ -z "${DASHMATE_SHA256:-}" ]; then
    echo "DASHMATE_URL is not the tarball this script pins: set DASHMATE_SHA256 to its sha256 too." >&2
    exit 2
  fi
  curl -fsSL -o "$S/dl/dashmate.tgz" "$DASHMATE_URL"
  # Checked before anything of it is unpacked. The dashmate that is installed stays as it is.
  if ! echo "$DASHMATE_SHA256  $S/dl/dashmate.tgz" | sha256sum -c --quiet -; then
    echo "$DASHMATE_URL does not have the sha256 $DASHMATE_SHA256: not unpacked. It is left in $S/dl/dashmate.tgz to be looked at." >&2
    exit 1
  fi
  rm -rf "$S/dashmate" && mkdir -p "$S/dashmate"
  tar -xzf "$S/dl/dashmate.tgz" -C "$S/dashmate" --strip-components=1
  echo "$DASHMATE_URL" > "$S/dl/url"
fi
dm --version

# 3. Two configurations: full nodes with Platform, no masternode, nothing shared with other stacks.
for c in testnet mainnet; do
  dm config set core.masternode.enable false --config=$c
  dm config set platform.enable true --config=$c
  dm config set platform.drive.tenderdash.mode full --config=$c
  dm config set platform.drive.tenderdash.metrics.enabled true --config=$c
done
dm config set docker.network.subnet "$TESTNET_SUBNET" --config=testnet
dm config set docker.network.subnet "$MAINNET_SUBNET" --config=mainnet
dm config set core.docker.commandArgs '["-dbcache=2048"]' --config=testnet
# testnet has no local source. Each Tenderdash peer costs about 100 MB up and 35 MB down a day
# while the node follows the tip (measured 2026-11-21 with dashmate's default of 30), so keep few.
dm config set platform.drive.tenderdash.p2p.maxOutgoingConnections 4 --config=testnet
dm config set platform.drive.tenderdash.p2p.maxConnections 8 --config=testnet
# mainnet takes both chains from the observer on this host and from nowhere else.
observer_id=$(curl -fsS "$OBSERVER_TD_RPC/status" | python3 -c 'import sys,json; r=json.load(sys.stdin); r=r.get("result",r); print(r["node_info"]["id"])')
dm config set core.docker.commandArgs "[\"-connect=$MAINNET_GATEWAY:9999\",\"-dbcache=4096\"]" --config=mainnet
dm config set platform.drive.tenderdash.p2p.seeds '[]' --config=mainnet
dm config set platform.drive.tenderdash.p2p.persistentPeers "[{\"id\":\"$observer_id\",\"host\":\"$MAINNET_GATEWAY\",\"port\":26656}]" --config=mainnet
dm config set platform.drive.tenderdash.p2p.allowlistOnly true --config=mainnet
chmod 600 "$S/home/config.json"

install -m 644 "$here/compose.override.yml" "$S/compose.override.yml"
install -m 755 "$here/pscompose" "$S/bin/pscompose"
for c in testnet mainnet; do
  dm config render --config=$c
  (umask 077; dm config envs --config=$c > "$S/state/$c.env")
  mkdir -p "$S/data/$c/core" "$S/ram/$c"/{drive,tenderdash}
done
# Host ports for Tenderdash RPC and metrics (loopback). Kept if already there: they also hold the current images.
[ -e "$S/state/testnet.sync.env" ] || printf 'SYNC_TD_RPC_HOSTPORT=36657\nSYNC_TD_METRICS_HOSTPORT=36660\n' > "$S/state/testnet.sync.env"
[ -e "$S/state/mainnet.sync.env" ] || printf 'SYNC_TD_RPC_HOSTPORT=46657\nSYNC_TD_METRICS_HOSTPORT=46660\n' > "$S/state/mainnet.sync.env"

# 4. Core for both networks. The first sync takes hours; runs are refused until it is done.
for c in testnet mainnet; do "$S/bin/pscompose" $c up -d --no-deps core; done

# 5. The daemons.
install -d -m 755 /opt/platform-sync /etc/platform-sync
install -m 644 "$here/platform_sync.py" "$here/test_platform_sync.py" \
  "$here/release_watch.py" "$here/test_release_watch.py" /opt/platform-sync/
install -m 644 "$here/systemd/platform-sync@.service" /etc/systemd/system/platform-sync@.service
# The release watcher: asks for a replay of every new dev and rc release (README, "Releases").
install -m 644 "$here/systemd/platform-sync-release-watch.service" "$here/systemd/platform-sync-release-watch.timer" \
  "$here/systemd/platform-sync-release-watch.path" /etc/systemd/system/
# The nightly: asks for a replay of the newest release on both networks at 00:30 UTC.
install -m 644 "$here/systemd/platform-sync-nightly.service" "$here/systemd/platform-sync-nightly.timer" \
  /etc/systemd/system/
# The firewall unit carries both subnets, and platform_sync.py the same rules: change them together.
install -m 644 "$here/systemd/platform-sync-firewall.service" /etc/systemd/system/platform-sync-firewall.service
systemctl daemon-reload
systemctl enable --now platform-sync-firewall.service
systemctl enable --now platform-sync@testnet.service platform-sync@mainnet.service
systemctl enable --now platform-sync-release-watch.timer platform-sync-release-watch.path
systemctl enable --now platform-sync-nightly.timer

# 6. On a host that already ran: what this script leaves to a person.
# Units that were running keep the code they started with, and the GitHub runner of the
# layout before 2026-12-26 is not removed here.
if [ -e /opt/platform-sync-runner ] || [ -e "$S/runner" ] || [ -e /opt/platform-sync/request.py ]; then
  echo "This host still has the GitHub runner of the old layout: see README, \"Moving a host that still has the runner\"." >&2
fi
echo "Units that were already running keep their old code until restarted:"
echo "  systemctl restart platform-sync-firewall platform-sync@testnet platform-sync@mainnet"
echo "done. Core sync: $S/bin/pscompose <network> exec core dash-cli getblockchaininfo"
