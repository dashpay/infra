#!/bin/bash
# Daily backup: a dump of Ghost's database, a copy of its content folder
# (uploaded images and files, themes) and the Ghost version that wrote
# them, in one archive, sent to S3.
#
# The bucket's lifecycle rule deletes each copy after the retention period.
# Nothing is kept on the host.
set -euo pipefail

. /etc/devposts/host.env

# Not during an update or a restore: a dump of a half-loaded database would
# look complete. devposts-update holds the lock itself and says so.
if [ -z "${DEVPOSTS_LOCK_HELD:-}" ]; then
  exec 9> /run/devposts.lock
  flock -w 1800 9 || { echo "an update or a restore has been running for 30 minutes: no backup taken" >&2; exit 1; }
fi

dir=/srv/devposts/backup
name="devposts-$(date -u +%Y-%m-%dT%H%MZ)"
work="$dir/$name"

rm -rf "$dir"/devposts-*
trap 'rm -rf "$dir"/devposts-*' EXIT
install -d -m 0700 "$work"

# The password is read inside the container, from its own environment.
devposts-compose exec -T db sh -c \
  'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --no-tablespaces ghost' \
  < /dev/null > "$work/ghost.sql" 2> "$work/mysqldump.err" || {
  grep -v 'Using a password' "$work/mysqldump.err" >&2 || true
  echo "mysqldump failed: not uploading" >&2
  exit 1
}
rm -f "$work/mysqldump.err"

# mysqldump writes this line last, and only when it got to the end.
if ! tail -n 1 "$work/ghost.sql" | grep -q '^-- Dump completed'; then
  echo "the dump is not complete: not uploading" >&2
  exit 1
fi

# Uploads can change while they are read (tar then exits 1); the database
# is the part that has to be consistent, and it is.
tar -C /srv/devposts --exclude=ghost/logs --warning=no-file-changed -cf "$work/content.tar" ghost || [ $? = 1 ]

# A restore needs a Ghost at least as new as the one that wrote the dump.
cp /srv/devposts/deploy/version.env "$work/version.env"

tar -C "$dir" -czf "$work.tar.gz" "$name"
/snap/bin/aws s3 cp --only-show-errors --region "$DEVPOSTS_REGION" \
  "$work.tar.gz" "s3://$DEVPOSTS_BACKUP_BUCKET/daily/$name.tar.gz"
echo "backed up to s3://$DEVPOSTS_BACKUP_BUCKET/daily/$name.tar.gz ($(du -h "$work.tar.gz" | cut -f1))"
