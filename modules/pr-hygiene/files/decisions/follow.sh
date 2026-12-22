#!/bin/bash
# Follows releases of the decisions service. Asks the registry which image
# the tag "stable" names, and when that is not the image deployed here: takes
# a backup, then deploys it with decisions-deploy. Started by
# decisions-follow.path when the wake hook fires (decisions-wake), and every
# 15 minutes by decisions-follow.timer in case a wake was lost. Nothing
# outside the host reaches it and it holds no credential: the image is
# public.
#
#   decisions-follow          what the timer runs
#   decisions-follow 0.5.0    by hand: deploy another tag the same way
#
# To stay on a version, for example after going back to an older one by
# hand: touch /srv/pr-hygiene/decisions/deploy/hold. The timer's runs then
# do nothing until the file is removed.
#
# A release that does not start is not tried again until the tag names
# another image (deploy/follow-failed has its digest; remove the file to try
# again). decisions-deploy has put the previous image back by then. If that
# does not answer either, the new one has changed the database and the old
# one refuses it: the copy taken before the deploy is put back, and what the
# failed release left is kept beside it in backup/.
set -euo pipefail

. /etc/decisions/host.env
export HOME=/root DOCKER_CONFIG=/root/.docker

tag="${1:-stable}"
if [[ ! "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
  echo "usage: decisions-follow [tag]" >&2
  exit 2
fi

root=/srv/pr-hygiene/decisions
state="$root/deploy"
db="$root/data/decisions.sqlite3"
copy="$root/backup/pre-deploy.sqlite3"

if [ $# -eq 0 ] && [ -e "$state/hold" ]; then
  exit 0
fi
if [ ! -s "$state/image" ]; then
  echo "nothing is deployed yet: the first deploy is by hand (decisions-deploy)"
  exit 0
fi
current=$(cat "$state/image")

# The registry's own answer for the tag, without pulling anything.
registry="${DEC_IMAGE_REPOSITORY%%/*}"
name="${DEC_IMAGE_REPOSITORY#*/}"
accept="application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json"
token=$(curl -fsS --max-time 20 "https://$registry/token?scope=repository:$name:pull" |
  sed -n 's/.*"token":"\([^"]*\)".*/\1/p') || true
digest=$(curl -fsS --max-time 20 -o /dev/null -D - \
  -H "Authorization: Bearer $token" -H "Accept: $accept" \
  "https://$registry/v2/$name/manifests/$tag" |
  tr -d '\r' | sed -n 's/^docker-content-digest: *//Ip') || true
if [[ ! "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]; then
  echo "could not read which image $DEC_IMAGE_REPOSITORY:$tag names; nothing was changed" >&2
  exit 1
fi

new="$DEC_IMAGE_REPOSITORY@$digest"
if [ "$new" = "$current" ]; then
  exit 0
fi
if [ "$(cat "$state/follow-failed" 2> /dev/null)" = "$new" ]; then
  exit 0
fi
# A stop by hand stays a stop.
if ! systemctl is-active --quiet decisions.service; then
  echo "decisions.service is not running: not deploying $new into a stop"
  exit 0
fi

healthy() {
  for _ in $(seq 1 30); do
    if curl -fsS -o /dev/null --max-time 2 "http://127.0.0.1:$DEC_PORT/api/v1/health"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

echo "$tag names $new; deployed is $current"

# Before anything changes: one copy to S3, and one that stays on the host
# until the next deploy, made by the image that is running. An older build
# refuses a database a newer one has changed, so this copy is the way back.
/usr/local/sbin/decisions-backup
rm -f "$copy" "$root/backup/pre-deploy.image"
docker run --rm \
  --network=none \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=64m \
  --cap-drop=ALL \
  --security-opt=no-new-privileges:true \
  --user="$DEC_SERVICE_UID:$DEC_SERVICE_UID" \
  --log-driver=none \
  --mount="type=bind,source=$root/data,target=/data" \
  --mount="type=bind,source=$root/backup,target=/backup" \
  "$current" backup /backup/pre-deploy.sqlite3 > /dev/null
if [ ! -s "$copy" ]; then
  echo "the backup command wrote nothing: not deploying" >&2
  exit 1
fi
printf '%s\n' "$current" > "$root/backup/pre-deploy.image"

if /usr/local/sbin/decisions-deploy "$digest"; then
  rm -f "$state/follow-failed"
  echo "now answering: $(curl -fsS --max-time 3 "http://127.0.0.1:$DEC_PORT/api/v1/health" || true)"
  exit 0
fi

printf '%s\n' "$new" > "$state/follow-failed"
if healthy; then
  echo "$new did not start; $current is back and answers. Not tried again until $tag names another image." >&2
  exit 1
fi

echo "$current does not answer either: putting the database back to the copy taken before the deploy" >&2
systemctl stop decisions.service
for suffix in "" -wal -shm; do
  if [ -e "$db$suffix" ]; then
    mv -f "$db$suffix" "$root/backup/after-failed-deploy.sqlite3$suffix"
  fi
done
install -o "$DEC_SERVICE_UID" -g "$DEC_SERVICE_UID" -m 0600 "$copy" "$db"
systemctl start decisions.service
if healthy; then
  echo "$current answers again, with the database of before the deploy" >&2
else
  echo "$current still does not answer: this needs a person (journalctl -u decisions)" >&2
fi
exit 1
