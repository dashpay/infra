#!/bin/bash
# Move the site to another Ghost version:
#   devposts-update 6.86.0
#
# Pulls that version's image and takes a backup before anything changes,
# then starts it and waits for it to answer. If it does not, the version of
# before is started again. That way back works as long as the new version
# did not change the database; if it did, the way back is the backup this
# script took (README, "Restore").
set -euo pipefail

new=${1:-}
if ! [[ "$new" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "usage: devposts-update <Ghost version, like 6.86.0>" >&2
  exit 2
fi

. /etc/devposts/host.env
file=/srv/devposts/deploy/version.env
old=$(sed -n 's/^DEVPOSTS_GHOST_VERSION=//p' "$file")
if ! [[ "$old" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "$file does not name the running version: not touching it" >&2
  exit 1
fi

# The lock devposts-backup and devposts-restore take.
exec 9> /run/devposts.lock
flock -n 9 || { echo "a backup, a restore or another update is running" >&2; exit 1; }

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

# version.env is what a replacement instance starts, so it names a version
# only once that version's image is on the host.
start() {
  printf 'DEVPOSTS_GHOST_VERSION=%s\n' "$1" > "$file.new" &&
    mv "$file.new" "$file" &&
    devposts-compose up -d ghost
}

echo "Ghost $old -> $new"
# A version that does not exist stops here, with nothing changed.
docker pull --quiet "ghost:$new-alpine"
DEVPOSTS_LOCK_HELD=1 devposts-backup

if start "$new" && ready; then
  echo "Ghost $new answers"
  # Old Ghost images would fill the root volume in a year of updates.
  docker image prune -af > /dev/null || true
  exit 0
fi

echo "Ghost $new did not start or did not answer in 10 minutes; its last lines:" >&2
devposts-compose logs --tail 30 ghost >&2 || true
echo "going back to $old" >&2
if start "$old" && ready; then
  echo "Ghost $old answers again" >&2
else
  echo "Ghost $old does not answer either: the database may have been changed. Restore the backup taken above." >&2
fi
exit 1
