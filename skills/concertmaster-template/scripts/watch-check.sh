#!/usr/bin/env bash
# watch-check.sh: is every watch the concertmaster relies on still alive? A tick runner step. A watch ends silently
# (its bound ran out, the session that armed it restarted, the host rebooted), and a dead watch looks exactly like a
# quiet fleet: nothing wakes the concertmaster until the next tick.
#
#   scripts/watch-check.sh            # one line per dead or missing watch; nothing when all are alive
#
# Each watch writes $CM_HOME/watch/<name>.alive as `<epoch> <interval seconds> <pid>` on every pass
# (scripts/lane-watch.sh, scripts/pr-watch.sh). A watch is
#   alive    its stamp is younger than 2 x its interval plus 60 s
#   DEAD     its stamp is older: `WATCH DEAD <name> last=<age>s: re-arm it`
#   MISSING  lane-watch has never written a stamp: `WATCH MISSING lane-watch: arm it`
# A pr-<n> watch whose PR is finished removes nothing here: the watch itself exits on a merge or close and its stamp
# ages out after one report. The check only reads; arming a watch is the concertmaster's own act (a background shell in
# its session, so that the watch's exit wakes that session; cron cannot do that).
# Exit: 0 all alive; 1 a watch is dead or missing; 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
[ $# -eq 0 ] || { case "$1" in -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;; *) cm_warn "watch-check.sh: no arguments"; exit 2 ;; esac; }
DIR="$CM_HOME/watch"; now="${CM_NOW_EPOCH:-$(date +%s)}"; bad=0
if [ ! -s "$DIR/lane-watch.alive" ]; then echo "WATCH MISSING lane-watch: arm it (scripts/lane-watch.sh in a background shell)"; bad=1; fi
for f in "$DIR"/*.alive; do
  [ -e "$f" ] || continue
  name="$(basename "$f" .alive)"
  read -r at iv _ < "$f" 2>/dev/null || { at=""; iv=""; }
  case "$at$iv" in ''|*[!0-9]*) echo "WATCH DEAD $name last=unreadable: re-arm it"; bad=1; continue ;; esac
  age=$((now - at))
  [ "$age" -le $((2 * iv + 60)) ] || { echo "WATCH DEAD $name last=${age}s: re-arm it"; bad=1; }
done
exit "$bad"
