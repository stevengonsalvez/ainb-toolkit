#!/usr/bin/env bash
# watch-check.sh: is every watch the concertmaster relies on still alive? A tick runner step. A watch ends silently
# (its bound ran out, the session that armed it restarted, the host rebooted), and a dead watch looks exactly like a
# quiet fleet: nothing wakes the concertmaster until the next tick.
#
#   scripts/watch-check.sh            # one line per dead or missing watch; nothing when all are alive
#
# Each watch writes $CM_HOME/watch/<name>.alive as `<epoch> <interval seconds> <pid>` on every pass
# (scripts/lane-watch.sh, scripts/pr-watch.sh). A watch is
#   alive    its stamp parses (three whole numbers: epoch, interval over 0, pid), is younger than 2 x its interval plus
#            60 s, is not more than 60 s in the future, and its pid is a live process on this host
#   DEAD     anything else: `WATCH DEAD <name> last=<age>s|unreadable|clock-skew|process-gone: re-arm it`, or
#            `last=unjudgeable` when the pid lives but neither /proc nor ps shows its command line
#   MISSING  lane-watch has never written a stamp: `WATCH MISSING lane-watch: arm it`
# A pr-<n> watch removes its own stamp when it ends on a terminal state (merged, closed, head moved, ready, review
# posted, error), so a finished PR is never reported; a pr watch that timed out leaves its stamp, which ages into DEAD
# (re-arm it). Which PRs should have a watch is not known here: a pr watch that was never armed is not reported. The check only reads; arming a watch is the concertmaster's own act (a background shell in
# its session, so that the watch's exit wakes that session; cron cannot do that).
# Exit: 0 all alive; 1 a watch is dead or missing; 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
[ $# -eq 0 ] || { case "$1" in -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;; *) cm_warn "watch-check.sh: no arguments"; exit 2 ;; esac; }
DIR="$CM_HOME/watch"; now="${CM_NOW_EPOCH:-$(date +%s)}"; bad=0
# alive_watch <pid>: 0 a live watch process, 1 not one, 2 cannot tell. Its script argument (the first argument after the
# interpreter that is not an option) ends in lane-watch.sh or pr-watch.sh (a reused pid, or a command line that only
# mentions one, is not). Arguments NUL-split from /proc, else from `ps -o args=`; with neither, a pid kill -0 finds is 2.
alive_watch() {
  local -a a=(); local i=1 args e
  if [ -r "${CM_PROC:-/proc}/$1/cmdline" ]; then mapfile -d '' -t a < "${CM_PROC:-/proc}/$1/cmdline" 2>/dev/null
  elif args="$(ps -o args= -p "$1" 2>/dev/null)" && [ -n "$args" ]; then read -r -a a <<<"$args"
  else e="$(kill -0 "$1" 2>&1)" && return 2; grep -qi 'not permitted' <<<"$e" && return 2; return 1; fi
  while [ "$i" -lt "${#a[@]}" ] && [[ "${a[i]}" == -* ]]; do i=$((i + 1)); done
  [[ "${a[i]:-}" =~ (^|/)(lane|pr)-watch\.sh$ ]]
}
if [ ! -s "$DIR/lane-watch.alive" ]; then echo "WATCH MISSING lane-watch: arm it (scripts/lane-watch.sh in a background shell)"; bad=1; fi
for f in "$DIR"/*.alive; do
  [ -e "$f" ] || continue
  name="$(basename "$f" .alive)"
  at=""; iv=""; pid=""; extra=""
  read -r at iv pid extra < "$f" 2>/dev/null || true
  if ! [[ "$at" =~ ^[0-9]+$ && "$iv" =~ ^[1-9][0-9]*$ && "$pid" =~ ^[1-9][0-9]*$ && -z "$extra" ]]; then
    echo "WATCH DEAD $name last=unreadable: re-arm it"; bad=1; continue
  fi
  at=$((10#$at)); iv=$((10#$iv)); age=$((now - at))   # 10#: a leading zero is decimal, never octal
  if [ "$age" -lt -60 ]; then echo "WATCH DEAD $name last=clock-skew (stamp $(( -age ))s in the future): re-arm it"; bad=1
  elif [ "$age" -gt $((2 * iv + 60)) ]; then echo "WATCH DEAD $name last=${age}s: re-arm it"; bad=1
  else alive_watch "$pid"; case $? in
    0) ;;
    2) echo "WATCH DEAD $name last=unjudgeable (pid $pid lives, no /proc entry or ps line shows what it runs): look"; bad=1 ;;
    *) echo "WATCH DEAD $name last=process-gone (pid $pid): re-arm it"; bad=1 ;;
  esac
  fi
done
exit "$bad"
