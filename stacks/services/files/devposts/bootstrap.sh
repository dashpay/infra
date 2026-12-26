#!/bin/bash
# Sets up the devposts host. Run by devposts-bootstrap.service on a new
# instance until it succeeds once; every step is safe to repeat.
#
# Mounts the data volume, which outlives the instance, and keeps everything
# that must survive a replacement on it: Ghost's content, the database, the
# TLS certificate, the database passwords and which Ghost version runs. On a
# volume that already has those, the site comes back as it was.
set -euo pipefail

. /etc/devposts/host.env

mnt=/srv/devposts
dev="/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${DEVPOSTS_VOLUME_ID/-/}"

retry() {
  local tries=$1 pause=$2 n
  shift 2
  for n in $(seq 1 "$tries"); do
    "$@" && return 0
    echo "attempt $n of $tries failed: $*" >&2
    sleep "$pause"
  done
  return 1
}

# --- Packages ----------------------------------------------------------

# The Elastic IP is attached after launch, and until then the host has no
# way out. Wait for it rather than let a package step fail for good.
retry 120 5 curl -fsS -o /dev/null --max-time 5 http://connectivity-check.ubuntu.com/

export DEBIAN_FRONTEND=noninteractive
dpkg --configure -a
retry 5 20 apt-get update -q -o APT::Update::Error-Mode=any
retry 3 20 apt-get install -y -q docker-compose-v2 docker.io
[ -x /snap/bin/aws ] || retry 3 20 snap install aws-cli --classic

# Ghost and MySQL fit in 2 GB, with little to spare while Ghost resizes an
# uploaded image.
if [ ! -f /swapfile ]; then
  fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
swapon -a

# --- The data volume ---------------------------------------------------

# It is attached after the instance starts.
for _ in $(seq 1 120); do
  [ -b "$dev" ] && break
  sleep 5
done
if [ ! -b "$dev" ]; then
  echo "data volume $DEVPOSTS_VOLUME_ID did not appear" >&2
  exit 1
fi
udevadm settle

# Formatting is the one step here that can destroy the site, and nothing on
# the device can prove a volume is new: "no signature found" is also what a
# failed probe reports. So the proof is kept elsewhere, as on the PR Hygiene
# host: a volume is formatted only if the backup bucket has no record of it;
# the record is written right after, and from then on this script never
# formats that volume again. Failing to read the bucket is a stop, and the
# unit retries later.
initialised=$(/snap/bin/aws s3api list-objects-v2 --region "$DEVPOSTS_REGION" \
  --bucket "$DEVPOSTS_BACKUP_BUCKET" --prefix "volumes/$DEVPOSTS_VOLUME_ID" \
  --no-paginate --max-keys 1 --query KeyCount --output text)
case "$initialised" in
  0 | 1) ;;
  *) echo "unexpected answer about the volume's record: '$initialised'" >&2; exit 1 ;;
esac
record() {
  date -u +%Y-%m-%dT%H:%M:%SZ | /snap/bin/aws s3 cp --only-show-errors \
    --region "$DEVPOSTS_REGION" - "s3://$DEVPOSTS_BACKUP_BUCKET/volumes/$DEVPOSTS_VOLUME_ID"
}

set +e
fstype=$(blkid -p -o value -s TYPE "$dev" 2> /dev/null)
probe=$?
set -e

if [ "$probe" = 0 ] && [ "$fstype" = ext4 ]; then
  echo "data volume has a file system"
  # Formatted, but the record was not written (an interrupted first run).
  [ "$initialised" != 0 ] || record
elif [ "$probe" = 0 ]; then
  echo "data volume holds $fstype, not ext4: not touching it" >&2
  exit 1
elif [ "$initialised" != 0 ]; then
  echo "data volume was initialised before but shows no file system now (blkid exit $probe): not touching it" >&2
  exit 1
elif [ "$probe" = 2 ] && [ -z "$(lsblk -dno FSTYPE "$dev")" ] && [ -z "$(wipefs -n "$dev")" ]; then
  echo "data volume has never been initialised and holds no signature: formatting"
  mkfs.ext4 -q -L devposts "$dev"
  udevadm settle
  record
else
  echo "could not probe the data volume (blkid exit $probe): not touching it" >&2
  exit 1
fi

# nofail keeps the host bootable (and reachable through SSM) if the volume is
# ever missing. Docker has RequiresMountsFor on it instead (see the drop-in),
# so no container starts on an empty directory.
mkdir -p "$mnt"
if ! grep -q "[[:space:]]$mnt[[:space:]]" /etc/fstab; then
  uuid=$(blkid -o value -s UUID "$dev")
  echo "UUID=$uuid $mnt ext4 defaults,nofail,x-systemd.device-timeout=60 0 2" >> /etc/fstab
fi
systemctl daemon-reload
mountpoint -q "$mnt" || mount "$mnt"

# The images' own entrypoints give ghost/ and mysql/ to the users they run as.
install -d -m 0755 "$mnt/ghost" "$mnt/mysql" "$mnt/caddy" "$mnt/caddy/data" "$mnt/caddy/config"
install -d -m 0700 "$mnt/deploy" "$mnt/backup"

# The database passwords are made here once and never leave the volume.
if [ ! -s "$mnt/deploy/secrets.env" ]; then
  umask 077
  {
    printf 'DEVPOSTS_DB_ROOT_PASSWORD=%s\n' "$(openssl rand -hex 32)"
    printf 'DEVPOSTS_DB_PASSWORD=%s\n' "$(openssl rand -hex 32)"
  } > "$mnt/deploy/secrets.env.new"
  mv "$mnt/deploy/secrets.env.new" "$mnt/deploy/secrets.env"
  umask 022
fi

# Which Ghost runs is the volume's to say (devposts-update writes it); a new
# volume starts with the version this host was built with.
if [ ! -s "$mnt/deploy/version.env" ]; then
  printf 'DEVPOSTS_GHOST_VERSION=%s\n' "$DEVPOSTS_GHOST_VERSION_INITIAL" > "$mnt/deploy/version.env"
fi

# --- The site ----------------------------------------------------------

# Docker was started by its package before the volume was in fstab, so its
# requirement on the mount (the drop-in) had nothing to hold on to.
systemctl restart docker

# Ghost and its database first, on loopback only. On a new volume Ghost has
# no owner yet and would give the site to the first visitor of /ghost, so
# the owner is made here before Caddy opens the door.
devposts-compose up -d --quiet-pull db ghost
devposts-setup
devposts-compose up -d --quiet-pull

systemctl enable --now devposts-backup.timer

install -d -m 0755 /var/lib/devposts
touch /var/lib/devposts/bootstrapped
echo "bootstrap complete"
