#!/bin/bash
# Sets the client secret of the decisions service's sign-in GitHub App:
#
#   sudo decisions-secret
#
# It asks for the secret and does not show what is typed or pasted. With
# standard input that is not a terminal it reads one line from it. The secret
# is never taken as an argument, so it is in no command line, no shell
# history and no command record.
#
# The secret is kept in one file on the data volume that only root can read,
# so it outlives the instance. decisions-run copies it into memory for the
# container at every start. Run this again to replace it.
set -euo pipefail
umask 077

. /etc/decisions/host.env

dir=/srv/pr-hygiene/decisions/secrets
file="$dir/signin-client-secret"

if [ "$(id -u)" != 0 ]; then
  echo "run it as root: sudo decisions-secret" >&2
  exit 2
fi
if [ $# -ne 0 ]; then
  echo "usage: sudo decisions-secret   (no arguments: the secret is asked for)" >&2
  exit 2
fi
if [ ! -d "$dir" ]; then
  echo "the host is not set up yet (decisions-setup has not finished)" >&2
  exit 1
fi

secret=
if [ -t 0 ]; then
  IFS= read -r -s -p "Client secret of the sign-in GitHub App (not shown): " secret || true
  echo
else
  IFS= read -r secret || true
fi
secret=${secret//[$' \t\r\n']/}
if [[ ! "$secret" =~ ^[A-Za-z0-9_-]{20,200}$ ]]; then
  echo "that is not a client secret (20 to 200 letters, digits, - or _): nothing was changed" >&2
  exit 1
fi

tmp=$(mktemp "$dir/.signin-client-secret.XXXXXX")
trap 'rm -f "$tmp"' EXIT
printf '%s' "$secret" > "$tmp"
unset secret
chmod 0400 "$tmp"
mv -f "$tmp" "$file"
echo "saved in $file, which only root can read"

if [ -z "${DEC_SIGNIN_CLIENT_ID:-}" ]; then
  echo "sign-in is not switched on yet: set signin_client_id for the decisions service in Terraform and apply"
elif systemctl is-active --quiet decisions.service; then
  systemctl restart decisions.service
  echo "restarted decisions.service, which now starts with sign-in"
else
  echo "decisions.service is not running; it reads the secret when it starts"
fi
