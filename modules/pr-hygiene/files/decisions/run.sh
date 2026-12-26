#!/bin/bash
# Runs the decisions service's container in the foreground, for
# decisions.service. What the service logs goes to the journal
# (journalctl -u decisions); Docker keeps no copy.
#
# The image is the one decisions-deploy is trying, if a deploy is under way,
# and otherwise the last one that became ready. Always a digest, never a tag.
#
# With sign-in configured, the sign-in App's client secret is a file on the
# data volume that only root can read, put there with decisions-secret. At
# every start it is copied into /run/decisions, which is in memory, for the
# container's user, and given to the container as a read-only file. It is
# never put onto a command line or into the environment. While the file is
# missing the service starts without sign-in and says so.
set -euo pipefail
umask 077

. /etc/decisions/host.env
export HOME=/root DOCKER_CONFIG=/root/.docker

root=/srv/pr-hygiene/decisions
image_file=/run/decisions-next-image
[ -s "$image_file" ] || image_file="$root/deploy/image"
image=$(cat "$image_file")
if [[ ! "$image" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[a-f0-9]{64}$ ]]; then
  echo "$image_file does not name an image by digest" >&2
  exit 1
fi

args=()
secret="$root/secrets/signin-client-secret"
if [ -n "${DEC_SIGNIN_CLIENT_ID:-}" ] && [ ! -s "$secret" ]; then
  echo "sign-in is switched on, but there is no client secret at $secret: starting without sign-in. Set it with: sudo decisions-secret" >&2
elif [ -n "${DEC_SIGNIN_CLIENT_ID:-}" ]; then
  # RuntimeDirectory=decisions in the unit makes this folder, for root only.
  dir=/run/decisions
  if [ "$(findmnt --noheadings --output FSTYPE --target "$dir")" != tmpfs ]; then
    echo "$dir is not in memory, so the secret is not copied there" >&2
    exit 1
  fi
  tmp=$(mktemp "$dir/.signin-client-secret.XXXXXX")
  if ! cat "$secret" > "$tmp"; then
    rm -f "$tmp"
    echo "could not read $secret" >&2
    exit 1
  fi
  chown "$DEC_SERVICE_UID:$DEC_SERVICE_UID" "$tmp"
  chmod 0400 "$tmp"
  mv -f "$tmp" "$dir/signin-client-secret"
  # The three settings go together: the service refuses to start with some
  # of them and not the others.
  args+=(
    --mount "type=bind,source=$dir/signin-client-secret,target=/run/secrets/signin-client-secret,readonly"
    --env "DECISIONS_PUBLIC_ORIGIN=https://$DEC_HOSTNAME"
    --env "DECISIONS_SIGNIN_CLIENT_ID=$DEC_SIGNIN_CLIENT_ID"
    --env DECISIONS_SIGNIN_CLIENT_SECRET_FILE=/run/secrets/signin-client-secret
  )
fi

# --read-only: nothing in the image can be changed; /data is the database, on
# the data volume; /tmp is in memory. Published on the loopback address only:
# nginx is the one way in, and it sets X-Forwarded-For itself, which is what
# DECISIONS_TRUSTED_PROXY lets the service believe.
exec docker run --rm --name decisions \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=64m \
  --cap-drop=ALL \
  --security-opt=no-new-privileges:true \
  --user="$DEC_SERVICE_UID:$DEC_SERVICE_UID" \
  --pids-limit=256 \
  --memory=512m \
  --publish="127.0.0.1:$DEC_PORT:8080" \
  --mount="type=bind,source=$root/data,target=/data" \
  --env DECISIONS_TRUSTED_PROXY=true \
  --log-driver=none \
  "${args[@]}" \
  "$image"
