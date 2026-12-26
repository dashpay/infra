#!/usr/bin/env bash
# usage: coordinated-backup.sh <label>   -- fleet-wide cold backup in one window
#   Stops at the first step that fails on any node, and then prints what brings the devnet back.
#   DRILL_SYNC_WAIT   seconds to wait for masternode sync after the Core restart (default 400; it took 80)
set -euo pipefail
cd "${DRILL_HOME:-$HOME/dr}"; D="python3 tools/drill.py"; L=${1:?usage: coordinated-backup.sh <label>}; W=${DRILL_SYNC_WAIT:-400}
# The label becomes a file name and part of a root shell command on every node.
[[ "$L" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "label: only A-Z a-z 0-9 . _ - are allowed" >&2; exit 2; }
[[ "$W" =~ ^[0-9]+$ ]] || { echo "DRILL_SYNC_WAIT: a number of seconds" >&2; exit 2; }
ts() { echo "=== $(date -u +%T) $*"; }
stage=before   # before: no validator touched yet.  down: Platform may be stopped.  up: Platform was started again.
failed() {
  local rc=$?
  [ "$rc" -ne 0 ] || return 0
  echo "=== FAILED (exit $rc) in the step above. Nothing after it was run." >&2
  case "$stage" in
    before) echo "=== No validator was touched. If the miner is paused: $D node wallet miner start" >&2 ;;
    up)     echo "=== The devnet is running. A node with an error above has no archive $L left: back it up again." >&2 ;;
    down)
      echo "=== To bring the devnet back, in this order (each is safe to run again on a node that is already up):" >&2
      echo "    $D node validators start-core" >&2
      echo "    $D wait-synced validators $W 5    # the miner stays paused until this passes (rule 6)" >&2
      echo "    $D node wallet miner start" >&2
      echo "    $D node validators start-platform" >&2
      echo "    $D pull validators $L    # fetches the archives that were made, and removes them from the nodes" >&2 ;;
  esac
}
trap failed EXIT
ts "pause miner";            $D node wallet miner stop
stage=down
ts "quiesce Platform";       $D node validators quiesce | sort
ts "stop Core";              $D node validators stop-core | sort
ts "archive";                $D node validators backup cold "$L" | grep -E "tar_rc|bytes=|finished=|\[rc |STDERR" | sort
ts "start Core";             $D node validators start-core | sort
# On a devnet with 10 s blocks, masternode sync after a fleet-wide Core restart does not
# finish while blocks keep arriving, so mining stays paused until every Core reports synced.
# wait-synced counts the validators it finds, and fails when the time runs out: starting the
# miner and Platform anyway is the stall of rule 6.
ts "wait for masternode sync on every Core (mining still paused)"
$D wait-synced validators "$W" 5
ts "resume miner";           $D node wallet miner start
ts "start Platform";         $D node validators start-platform | sort
stage=up
ts "pull archives";          $D pull validators "$L" | sort
ts "done"; ls -l archives | awk -v p="$L." 'index($NF, p) == 1 {n++; s += $5} END {print n+0" files, "s+0" bytes"}'
