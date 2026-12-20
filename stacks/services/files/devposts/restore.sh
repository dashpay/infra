#!/bin/bash
# Put the site back as a backup has it:
#   devposts-restore '<https URL of a backup archive>'
#
# The host cannot read its backup bucket, so whoever restores hands it a
# presigned URL of the archive (README, "Restore"). Everything published or
# changed after that backup is gone afterwards.
#
# Before anything is replaced, the archive is checked and unpacked and the
# database of now is dumped. That dump and the content folder of now are
# kept on the volume, for a person to go back to or delete.
set -euo pipefail

url=${1:-}
case "$url" in
  https://*) ;;
  *) echo "usage: devposts-restore '<https URL of a backup archive>'" >&2; exit 2 ;;
esac

. /etc/devposts/host.env
root=/srv/devposts
stamp=$(date -u +%Y%m%dT%H%M%SZ)
work="$root/backup/restore-$stamp"
staging="$root/ghost.restore-$stamp"
before_sql="$root/backup/before-restore-$stamp.sql"
before_content="$root/ghost.before-restore-$stamp"

# The lock devposts-update and devposts-backup take.
exec 9> /run/devposts.lock
flock -n 9 || { echo "an update, a backup or another restore is running" >&2; exit 1; }

stopped=no
finish() {
  local code=$?
  rm -rf "$work" "$staging"
  if [ "$code" != 0 ] && [ "$stopped" = yes ]; then
    {
      echo "THE RESTORE FAILED AFTER THE SITE WAS STOPPED. Caddy is stopped; Ghost may be."
      echo "The database of before: $before_sql"
      [ ! -d "$before_content" ] || echo "The content of before: $before_content"
      echo "README, \"Restore\", says how to go back to them."
    } >&2
  fi
}
trap finish EXIT

install -d -m 0700 "$work"
curl -fsS --max-time 900 -o "$work/backup.tar.gz" "$url"
tar -C "$work" -xzf "$work/backup.tar.gz"
sql=$(echo "$work"/devposts-*/ghost.sql)
content=$(echo "$work"/devposts-*/content.tar)
version_file=$(dirname "$sql")/version.env

# --- Checks, before anything is stopped or replaced --------------------

if [ ! -f "$sql" ] || [ ! -f "$content" ]; then
  echo "this is not a devposts backup: no ghost.sql or content.tar in it" >&2
  exit 1
fi
if ! tail -n 1 "$sql" | grep -q '^-- Dump completed'; then
  echo "the dump in this backup is not complete: nothing changed" >&2
  exit 1
fi
# Into a variable first: in a pipeline, a tar that fails or is cut short
# would make the test below pass.
listing=$(tar -tf "$content")
if grep -qv '^ghost\(/\|$\)' <<< "$listing"; then
  echo "content.tar holds paths outside ghost/: nothing changed" >&2
  exit 1
fi

# Ghost moves a database forward to its own version when it starts, and
# refuses one that is newer than itself.
running=$(sed -n 's/^DEVPOSTS_GHOST_VERSION=//p' "$root/deploy/version.env")
if [ -f "$version_file" ]; then
  theirs=$(sed -n 's/^DEVPOSTS_GHOST_VERSION=//p' "$version_file")
  newest=$(printf '%s\n%s\n' "$running" "$theirs" | sort -V | tail -n 1)
  if [ "$theirs" != "$running" ] && [ "$newest" = "$theirs" ]; then
    echo "this backup was taken on Ghost $theirs and the host runs $running: run 'devposts-update $theirs' first. Nothing changed" >&2
    exit 1
  fi
  echo "backup taken on Ghost $theirs; the host runs $running"
else
  echo "the backup does not say which Ghost took it; the host runs $running"
fi

# Room for the unpacked content, the dump of now and the import.
need=$(( ($(stat -c %s "$content") + 3 * $(stat -c %s "$sql")) / 1024 + 1048576 ))
avail=$(df --output=avail -k "$root" | tail -n 1)
if [ "$avail" -lt "$need" ]; then
  echo "not enough room on $root: $avail KB free, about $need KB needed. Nothing changed" >&2
  exit 1
fi

install -d -m 0755 "$staging"
tar -C "$staging" -xf "$content"
[ -d "$staging/ghost" ] || { echo "content.tar has no ghost folder: nothing changed" >&2; exit 1; }

# A mysql client in the database's container; the password is read there,
# from the container's own environment.
db() {
  if ! devposts-compose exec -T db sh -c "$1" 2> "$work/mysql.err"; then
    grep -v 'Using a password' "$work/mysql.err" >&2 || true
    return 1
  fi
}

ready() {
  local n
  for n in $(seq 1 120); do
    if curl -fs -o /dev/null --max-time 5 -H "Host: $DEVPOSTS_HOSTNAME" -H 'X-Forwarded-Proto: https' \
      http://127.0.0.1:2368/ghost/api/admin/site/; then
      return 0
    fi
    sleep 5
  done
  return 1
}

echo "backup of $(basename "$(dirname "$sql")" | sed 's/^devposts-//'), dump $(du -h "$sql" | cut -f1)"

# --- The replacement ---------------------------------------------------

echo "stopping Caddy and Ghost"
stopped=yes
devposts-compose stop caddy ghost

# The way back, taken with nothing writing to the database.
umask 077
db 'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --no-tablespaces ghost' \
  < /dev/null > "$before_sql"
umask 022
if ! tail -n 1 "$before_sql" | grep -q '^-- Dump completed'; then
  echo "could not dump the database of now: nothing replaced" >&2
  devposts-compose up -d
  stopped=no
  exit 1
fi

db 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS ghost; CREATE DATABASE ghost"' < /dev/null
db 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" ghost' < "$sql"
echo "database restored; the one of before is $before_sql"

mv "$root/ghost" "$before_content"
mv "$staging/ghost" "$root/ghost"
echo "content restored; the folder of before is $before_content"

devposts-compose up -d ghost
if ! ready; then
  echo "Ghost does not answer after the restore; its last lines:" >&2
  devposts-compose logs --tail 30 ghost >&2 || true
  exit 1
fi
devposts-compose up -d
stopped=no
echo "Ghost answers; the site is back as the backup has it"
