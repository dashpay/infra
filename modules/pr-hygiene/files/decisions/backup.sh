#!/bin/bash
# Daily backup of the decisions register: a consistent copy made by the
# service's own `backup` command while the service keeps running, compressed
# and sent to S3.
#
# The copy is made in a one-off container of the deployed image, with no
# network, so it is written by the same version of SQLite that the service
# uses. The host's role can add a copy to the bucket and cannot read one
# back. The bucket's lifecycle rule deletes each copy after the retention
# period. Nothing is kept on the host.
set -euo pipefail
umask 077

. /etc/decisions/host.env
export HOME=/root DOCKER_CONFIG=/root/.docker

root=/srv/pr-hygiene/decisions
dir="$root/backup"

if [ ! -f "$root/data/decisions.sqlite3" ]; then
  echo "no database yet: nothing to back up"
  exit 0
fi
if [ ! -s "$root/deploy/image" ]; then
  echo "no deployed image to make the copy with" >&2
  exit 1
fi
image=$(cat "$root/deploy/image")

rm -f "$dir"/decisions-*.sqlite3 "$dir"/decisions-*.sqlite3.gz
trap 'rm -f "$dir"/decisions-*.sqlite3 "$dir"/decisions-*.sqlite3.gz' EXIT

name="decisions-$(date -u +%Y-%m-%dT%H%MZ).sqlite3"

docker run --rm \
  --network=none \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=64m \
  --cap-drop=ALL \
  --security-opt=no-new-privileges:true \
  --user="$DEC_SERVICE_UID:$DEC_SERVICE_UID" \
  --log-driver=none \
  --mount="type=bind,source=$root/data,target=/data" \
  --mount="type=bind,source=$dir,target=/backup" \
  "$image" backup "/backup/$name"

if [ ! -s "$dir/$name" ]; then
  echo "the backup command wrote nothing: not uploading" >&2
  exit 1
fi

gzip "$dir/$name"
/snap/bin/aws s3 cp --only-show-errors --region "$DEC_REGION" \
  "$dir/$name.gz" "s3://$DEC_BACKUP_BUCKET/decisions/daily/$name.gz"
echo "backed up to s3://$DEC_BACKUP_BUCKET/decisions/daily/$name.gz"
