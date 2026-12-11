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
#   DEAD     anything else: `WATCH DEAD <name> last=<age>s|unreadable|clock-skew|process-gone: re-arm it`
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
# a live watch process: its script argument (argv[1]) is lane-watch.sh or pr-watch.sh exactly (a reused pid, or a command
# line that only mentions one, is not); without /proc, kill -0, where "not permitted" means alive
alive_watch() {
  if [ -r "/proc/$1/cmdline" ]; then tr '\0' '\n' < "/proc/$1/cmdline" | sed -n 2p | grep -qE '(^|/)(lane|pr)-watch\.sh$'
  else local e; e="$(kill -0 "$1" 2>&1)" && return 0; grep -qi 'not permitted' <<<"$e"; fi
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
  elif ! alive_watch "$pid"; then echo "WATCH DEAD $name last=process-gone (pid $pid): re-arm it"; bad=1
  fi
done
exit "$bad"
