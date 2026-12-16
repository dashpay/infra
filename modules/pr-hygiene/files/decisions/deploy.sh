#!/bin/bash
# Deploys one image of the decisions service, by digest, and goes back to the
# previous one if the new one does not start or does not answer.
#
# Run by the SSM document "decisions-deploy". What this prints can end up in
# a public job log: image references and outcomes only, never the service's
# own logs.
#
# Time budget, worst case: pull 120 s + restart 60 s + health 90 s for the
# new image, then restart 60 s + health 90 s for the old one: 420 s. The SSM
# document allows 600 s, so a rollback is never cut off.
set -euo pipefail

. /etc/decisions/host.env
export HOME=/root DOCKER_CONFIG=/root/.docker

digest="${1:-}"
if [[ ! "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]; then
  echo "usage: decisions-deploy sha256:<64 hex digits>" >&2
  exit 2
fi

exec 9> /run/decisions-deploy.lock
if ! flock -n 9; then
  echo "another deploy is running" >&2
  exit 1
fi

# deploy/image names the last image that became ready, and nothing else. It
# is what a rollback returns to and what a replacement host starts.
# /run/decisions-next-image names the one being tried: decisions-run prefers
# it while it exists, and a restart of the host forgets it.
state=/srv/pr-hygiene/decisions/deploy
next=/run/decisions-next-image
new="$DEC_IMAGE_REPOSITORY@$digest"

if [ ! -d "$state" ]; then
  echo "the host is not set up yet (decisions-setup has not finished)" >&2
  exit 1
fi

restart() {
  timeout 60 systemctl restart decisions.service
}

# The one call that needs no sign-in: the service is up and its database
# answers.
healthy() {
  for _ in $(seq 1 30); do
    if curl -fsS -o /dev/null --max-time 2 "http://127.0.0.1:$DEC_PORT/api/v1/health"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# Nothing has changed yet if the pull fails: the old image keeps running.
if ! timeout 120 docker pull --quiet "$new" > /dev/null; then
  echo "could not pull $new within 120 s; nothing was changed" >&2
  exit 1
fi

printf '%s\n' "$new" > "$next"
if restart && healthy; then
  printf '%s\n' "$new" > "$state/image.tmp"
  mv "$state/image.tmp" "$state/image"
  rm -f "$next"
  echo "deployed $new"
  # Local copies no container uses and that are over a week old go, as in
  # pr-hygiene-deploy. A rollback to one of them pulls it again.
  docker image prune -af --filter until=168h > /dev/null || true
  exit 0
fi

echo "did not start or did not answer within 90 s: $new" >&2
echo "its logs are on the host: journalctl -u decisions" >&2
rm -f "$next"
if [ -s "$state/image" ]; then
  old=$(cat "$state/image")
  if restart && healthy; then
    echo "rolled back to $old" >&2
  else
    echo "rolled back to $old, which did not start or does not answer either" >&2
  fi
else
  # Nothing to run: stop, so the unit does not keep restarting the image
  # that failed.
  systemctl stop decisions.service || true
  echo "there was no earlier image to go back to; the service is stopped" >&2
fi
exit 1
