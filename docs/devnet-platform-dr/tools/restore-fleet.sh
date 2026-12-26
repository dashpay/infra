#!/usr/bin/env bash
# usage: restore-fleet.sh <label> platform|platform+llmq --yes <network> [watch-seconds]
#   Restores every validator from archives/<label>.<node>.tar.gz and starts Platform.
#   platform       Core keeps running with its live llmq directory
#   platform+llmq  Core is stopped on every validator and its llmq directory is replaced
#   --yes <network>   required: this wipes Platform data on every validator, so the command must
#                     name the devnet. It must equal $DRILL_NET and start with devnet-.
#   Stops at the first step that fails on any node, and then prints what state that leaves.
#   The archives are removed from the nodes however the script ends.
#   DRILL_SYNC_WAIT   seconds to wait for masternode sync after a Core restart (default 400; it took 80)
set -euo pipefail
usage() { echo "usage: restore-fleet.sh <label> platform|platform+llmq --yes <network> [watch-seconds]" >&2; exit 2; }
YES=; A=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --yes) YES=${2:-}; shift 2 || usage ;;
    *) A+=("$1"); shift ;;
  esac
done
[ "${#A[@]}" -ge 2 ] && [ "${#A[@]}" -le 3 ] || usage
L=${A[0]}; SCOPE=${A[1]}; W=${A[2]:-420}; SW=${DRILL_SYNC_WAIT:-400}
NET=${DRILL_NET:?set DRILL_NET to the name of the devnet, for example devnet-drill}
# The label becomes a file name and part of a root shell command on every node.
[[ "$L" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "label: only A-Z a-z 0-9 . _ - are allowed" >&2; exit 2; }
case "$SCOPE" in platform|platform+llmq) ;; *) usage ;; esac
[[ "$W" =~ ^[0-9]+$ ]] && [[ "$SW" =~ ^[0-9]+$ ]] || usage
case "$NET" in devnet-*) ;; *) echo "refusing: DRILL_NET is $NET, and its name does not start with devnet-" >&2; exit 2 ;; esac
[ "$YES" = "$NET" ] || { echo "this wipes Platform data on every validator of $NET: add --yes $NET to confirm" >&2; exit 2; }
cd "${DRILL_HOME:-$HOME/dr}"; D="python3 tools/drill.py"
ts() { echo "=== $(date -u +%T) $*"; }
stage=before   # before: nothing stopped yet.  down: Platform is stopped.  up: Platform was started again.
finish() {
  local rc=$?
  trap - EXIT
  if [ "$rc" -ne 0 ]; then
    echo "=== FAILED (exit $rc) in the step above. Nothing after it was run." >&2
    case "$stage" in
      before) echo "=== Nothing was stopped or changed on the validators." >&2 ;;
      up)     echo "=== Platform had been started on every validator before that." >&2 ;;
      down)
        echo "=== Platform is stopped on some or all validators. If the restore step ran, they may now differ:" >&2
        echo "=== restored on some, not on others (see the lines above). A partly restored fleet was not tested." >&2
        echo "=== Fix the cause and run this script again, or start what is on the nodes now, in this order" >&2
        echo "=== (each command is safe to run again on a node that is already up):" >&2
        if [ "$SCOPE" = platform+llmq ]; then
          echo "    $D node validators start-core" >&2
          echo "    $D wait-synced validators $SW 5    # the miner stays paused until this passes (rule 6)" >&2
          echo "    $D node wallet miner start" >&2
        fi
        echo "    $D node validators start-platform" >&2 ;;
    esac
  fi
  # The archives hold keys: they leave the nodes whether the restore worked or not.
  ts "remove archives from nodes"
  $D sh validators "rm -rf /var/tmp/dr/$L.tar.gz /var/tmp/dr/$L.manifest /tmp/dr-in && echo removed" | sort || {
    echo "=== could not remove /var/tmp/dr/$L.* and /tmp/dr-in on every node: remove them by hand" >&2
    [ "$rc" -ne 0 ] || rc=1
  }
  [ "$rc" -ne 0 ] || ts "done"
  exit "$rc"
}
trap finish EXIT
# push checks every archive against its manifest, here and on the node, before anything is stopped.
ts "push archives";           $D push validators "$L" | sort
stage=down
ts "stop Platform";           $D node validators stop-platform | sort
if [ "$SCOPE" = platform+llmq ]; then
  ts "pause miner";           $D node wallet miner stop
  ts "stop Core";             $D node validators stop-core | sort
fi
ts "restore ($SCOPE)";        $D node validators restore "/var/tmp/dr/$L.tar.gz" "$SCOPE" --yes "$NET" | sort
if [ "$SCOPE" = platform+llmq ]; then
  ts "start Core";            $D node validators start-core | sort
  # Fails when the time runs out: starting the miner and Platform anyway is the stall of rule 6.
  ts "wait for masternode sync on every Core (mining still paused)"
  $D wait-synced validators "$SW" 5
  ts "resume miner";          $D node wallet miner start
fi
ts "start Platform";          $D node validators start-platform | sort
stage=up
ts "watch";                   $D watch "$W" 30
