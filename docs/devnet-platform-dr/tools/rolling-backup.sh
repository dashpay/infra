#!/usr/bin/env bash
# usage: rolling-backup.sh <label> live|cold [gap-seconds]
#   One validator at a time, the rest of the network keeps running.
#   live: copy while the node runs.   cold: stop Platform and Core on that node, copy, start again.
#   cold takes each node out for about two minutes. A DKG that falls inside that time can bring
#   the node a PoSe penalty or a ban: see ../README.md, rule 7.
#   Stops at the first step that fails, so that no second node goes down while one is not back.
#   DRILL_SYNC_WAIT   seconds to wait for a node's masternode sync after its Core restart (default 240; it took 65)
set -euo pipefail
cd "${DRILL_HOME:-$HOME/dr}"; D="python3 tools/drill.py"
L=${1:?usage: rolling-backup.sh <label> live|cold [gap-seconds]}; MODE=${2:?usage: rolling-backup.sh <label> live|cold [gap-seconds]}; GAP=${3:-45}; W=${DRILL_SYNC_WAIT:-240}
# The label becomes a file name and part of a root shell command on every node.
[[ "$L" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "label: only A-Z a-z 0-9 . _ - are allowed" >&2; exit 2; }
case "$MODE" in live|cold) ;; *) echo "mode is live or cold" >&2; exit 2 ;; esac
[[ "$GAP" =~ ^[0-9]+$ ]] && [[ "$W" =~ ^[0-9]+$ ]] || { echo "gap-seconds and DRILL_SYNC_WAIT: a number of seconds" >&2; exit 2; }
ts() { echo "=== $(date -u +%T) $*"; }
n=
failed() {
  local rc=$?
  [ "$rc" -ne 0 ] || return 0
  echo   # the line of the failed step may be unfinished
  echo "=== FAILED (exit $rc) on ${n:-the list of validators}. No later node was touched." >&2
  [ -n "$n" ] || return 0
  if [ "$MODE" = cold ]; then
    echo "=== To bring $n back, in this order (each is safe to run again on a node that is already up):" >&2
    echo "    $D node $n start-core" >&2
    echo "    $D wait-synced $n $W 5" >&2
    echo "    $D node $n start-platform" >&2
  fi
  echo "=== If an archive was made: $D pull $n $L    (it also removes it from the node)" >&2
}
trap failed EXIT
nodes=$($D hosts | awk '$4=="validator"{print $1}')
[ -n "$nodes" ] || { echo "no validator found in ${DRILL_NET:-}" >&2; exit 1; }
for n in $nodes; do
  ts "$n"
  if [ "$MODE" = cold ]; then
    $D node "$n" quiesce | grep -E "td_height|td_app_hash|platform stopped|\[rc |STDERR" | tr '\n' ' '; echo
    $D node "$n" stop-core
  fi
  $D node "$n" backup "$MODE" "$L" | grep -E "td_height|td_app_hash|tar_rc|tar_warnings|bytes=|\[rc |STDERR" | tr '\n' ' '; echo
  if [ "$MODE" = cold ]; then
    $D node "$n" start-core
    # Fails when the time runs out. Platform is not started on a Core that is not synced, and
    # the next node is not taken down while this one is out.
    $D wait-synced "$n" "$W" 5
    $D node "$n" start-platform
  fi
  $D pull "$n" "$L"
  sleep "$GAP"
done
n=
ts "done"
