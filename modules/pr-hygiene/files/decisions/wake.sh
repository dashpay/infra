#!/bin/bash
# Listens on the status console's wake hook for this service, so that a new
# release is deployed when GitHub announces it and not at the next timer.
#
# GitHub delivers its webhook to the status console, which checks who sent
# it. This holds a request to the console open from here (dashpay/status,
# deploy/WAKE-HOOKS.md):
#
#   GET <DEC_WAKE_URL>/wait?after=<the count it has>
#
# The console answers at once when the count has changed, and otherwise
# after 50 seconds with the count as it was. On a change this creates the
# file /run/decisions-wake/wake, and decisions-follow.path starts
# decisions-follow, which looks at the registry itself. A wake is "something
# happened" and nothing more: nothing GitHub sent reaches this host, and
# this script can do nothing but create that file.
#
# A wake can be lost, so decisions-follow.timer stays as a slow fallback.
#
#   decisions-wake          the service (decisions-wake.service)
#   decisions-wake --once   ask once and act on the answer, then stop
#
# The token is the listener's own, from $CREDENTIALS_DIRECTORY/token: the
# unit reads it from the data volume. The count is kept in $STATE_DIRECTORY.
set -u

. /etc/decisions/host.env

url="${DEC_WAKE_URL:-}"
if [[ ! "$url" =~ ^https://[A-Za-z0-9.-]+/api/hooks/[a-z][a-z0-9-]{0,39}$ ]]; then
  echo "DEC_WAKE_URL in /etc/decisions/host.env is not a wake hook's address" >&2
  exit 2
fi
token=$(cat "${CREDENTIALS_DIRECTORY:-/nonexistent}/token" 2> /dev/null) || true
if [[ ! "$token" =~ ^[A-Za-z0-9_-]{32,128}$ ]]; then
  echo "no listener token: this runs from decisions-wake.service, which hands it over" >&2
  exit 2
fi
state="${STATE_DIRECTORY:-/var/lib/decisions-wake}/seq"
spool=/run/decisions-wake

seq=$(cat "$state" 2> /dev/null) || true
[[ "$seq" =~ ^[0-9]{1,15}$ ]] || seq=
said=
echo "listening on $url, count ${seq:-none yet}"

while :; do
  # The token goes to curl on standard input, not on its command line.
  out=$(curl -sS --proto '=https' --max-time 80 -K - -w '\n%{http_code}' \
    "$url/wait${seq:+?after=$seq}" <<< "header = \"Authorization: Bearer $token\"" 2> /dev/null) || true
  code="${out##*$'\n'}"
  got=$(sed -n 's/.*"seq"[[:space:]]*:[[:space:]]*\([0-9]\{1,15\}\)[,}[:space:]].*/\1/p' <<< "$out" | head -n 1)

  if [ "$code" = 200 ] && [ -n "$got" ]; then
    if [ -n "$said" ]; then echo "the console answers again"; fi
    said=
    # Different, not greater: the console's count starts again if it is lost.
    if [ "$got" != "$seq" ]; then
      echo "$got" > "$spool/wake"
      echo "$got" > "$state"
      echo "wake: count ${seq:-none} -> $got"
      seq="$got"
    fi
    wait=1
  else
    [[ "$code" =~ ^[0-9]{3}$ ]] || code="no answer"
    # Said once for each outage, not once for each try.
    if [ "$said" != "$code" ]; then
      case "$code" in
        400 | 401 | 403 | 404) echo "REFUSED ($code): the token on this host or the hook's name does not match the console; trying again every 5 minutes" ;;
        *) echo "no wake can arrive for now: the console answered $code" ;;
      esac
    fi
    said="$code"
    case "$code" in 400 | 401 | 403 | 404) wait=300 ;; *) wait=30 ;; esac
  fi
  if [ "${1:-}" = --once ]; then
    [ -z "$said" ]
    exit
  fi
  sleep "$wait"
done
