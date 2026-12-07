#!/usr/bin/env bash
# tick-runner.sh: run every scheduled tick step from config tick.steps, under a per-project flock.
# The tick no longer depends on the agent's turn (SKILL.md § The tick, "Scheduled tick"); cron runs this
# (scripts/tick-install.sh), the agent's turn reads the results.
#
#   scripts/tick-runner.sh
#   scripts/tick-runner.sh --preflight   # every check made before the lock (tools, ps session id, config), then exit 0;
#                                        # runs nothing, takes no lock, creates nothing (scripts/tick-install.sh uses it)
#
# Config (tick.*): steps (required list), step_timeout_s (default 620, whole seconds, 1 or more). A step is
#   { name: <a-z0-9-, unique>, cmd: <bash -c text, run from the skill directory>, timeout_s: <whole seconds, 1 or more>,
#     on_fail: <how>, needs: [<earlier step names>], requires: [<tool names the step needs on PATH; `cli` = the configured fleet CLI>] }
# on_fail: continue (default: record the exit code, run the rest), fail (run the rest, then the tick exits 1),
# stop (the tick ends at once, exit 1). A timeout (non-zero, 124 with timeout(1); killed 30 s later when it
# ignores TERM) counts as a failure like any non-zero exit. needs: the step is skipped, not run, unless every
# named step ended rc=0 this tick (the line in tick/rc says `skipped`); a skipped step never fails the tick itself.
# Steps run in order. Each step's stdout and stderr go to <name>.out, one line per step `<name> rc=<n> <s>s` to
# rc (last line DONE), the start time to start, all in a new run directory $CM_HOME/tick.d/r-<time>-<pid>. When
# the tick ends, the link $CM_HOME/tick is renamed over to that directory in one step: a reader sees the last
# complete run, whole, never a mix, and never a running one (a step missing from tick/rc did not run this tick and
# has no output there). The newest 3 whole runs are kept; a run that never finished is removed. A reader that needs several files: `d=$(readlink -f $CM_HOME/tick)`.
# Each step runs in a session of its own (setsid, else perl) and is swept when it ends or times out: nothing it
# started can write after the run is published or the lock is released (needs procps ps with a sid column).
# Limits: a child that calls setsid or daemonizes itself leaves the session and escapes the sweep; a deliberately
# long-lived child that does not is killed at the end of its step, every tick. Without a ps that prints a session id
# (macOS) the tick refuses to run.
# Steps get CM_HOME and CM_TICK_OUT (the output directory) in their environment, stdin from /dev/null, and
# neither the lock nor the step list open (CM_TICK_OUT is the run directory). Files are mode 600 (umask 077).
# An old flat tick/ directory (from before the link) stays readable until the new run is published, then moves to tick.d/legacy and is removed; it is put back if the link cannot be published.
# Lock: $CM_HOME/tick.lock (CM_HOME is per project), held for the whole tick.
# A record line that cannot be written (disk full) means nothing is published, the previous run stays, exit 3.
# Exit: 0 every step ok or on_fail continue; 1 a fail or stop step failed (the line names it and its last
# output line); 2 bad config or missing prerequisite (before the lock), or the run could not be created, moved or published;
# 3 the run record could not be written; 4 another tick holds the lock; 143 ended by TERM, INT or HUP (the step's session
# is swept, nothing is published, the previous run stays).
set -uo pipefail
umask 077
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PREFLIGHT=0
[ "$#" -le 1 ] || { echo "TICK FAILED: unknown argument: $2"; exit 2; }
case "${1:-}" in -h|--help) sed -n '2,35p' "$0"; exit 0 ;; --preflight) PREFLIGHT=1 ;; '') ;; *) echo "TICK FAILED: unknown argument: $1"; exit 2 ;; esac

# reap_session <sid>: kill, by exact pid, everything still in the step's session (an inner timeout(1) moves its
# command to a process group of its own, so the outer timeout cannot reach it): TERM, then KILL after 1 s.
reap_session() {
  local sid="$1" pids i
  [ -n "$sid" ] || return 0
  for i in 1 2 3 4 5 6 7 8 9 10 11; do
    pids="$(ps -e -o pid= -o sid= 2>/dev/null | awk -v s="$sid" '$2 == s { print $1 }')"
    [ -n "$pids" ] || return 0
    # shellcheck disable=SC2086  # a list of pids
    if [ "$i" -eq 1 ]; then kill -TERM $pids 2>/dev/null; elif [ "$i" -eq 11 ]; then kill -KILL $pids 2>/dev/null; fi
    sleep 0.1
  done
}

# reap_child <pid>: TERM this shell's own just-forked step by pid, then sweep its session. Between the fork and the
# step's setsid the child is in no session of its own, so reap_session alone would find nothing and it would run on.
# The pid kill is for this shell's own child only (a pid already waited for may be reused); the sweep always runs,
# because a step that has ended can leave a TERM-ignoring process in its session.
reap_child() {
  [ -n "$1" ] || return 0
  [ "$(ps -o ppid= -p "$1" 2>/dev/null | tr -d ' ')" != "$$" ] || kill -TERM "$1" 2>/dev/null
  reap_session "$1"
}

main() {
  local c t missing legacy recfail=0 skill steps timeout_s T R id O n cmd to onfail t0 rc failed="" s d unmet tmo spid launching=0 cur keep old sess=()
  skill="$(cd "$HERE/.." && pwd)"
  # an explicit CM_CONFIG that vanished or cannot be read: lib.sh would quietly use the config next to the skill instead
  [ -z "${CM_CONFIG:-}" ] || { [ -f "$CM_CONFIG" ] && [ -r "$CM_CONFIG" ]; } \
    || { echo "TICK FAILED: CM_CONFIG is not a readable file: '$CM_CONFIG' (refusing to fall back to another config), nothing run"; return 2; }
  command -v jq >/dev/null 2>&1 || { echo "TICK FAILED: jq missing"; return 2; }
  command -v yq >/dev/null 2>&1 || { echo "TICK FAILED: yq missing (the config cannot be read), nothing run"; return 2; }
  command -v bash >/dev/null 2>&1 || { echo "TICK FAILED: bash missing from PATH (steps run with bash -c), nothing run"; return 2; }
  command -v flock >/dev/null 2>&1 || { echo "TICK FAILED: flock missing (util-linux; macOS: brew install flock)"; return 2; }
  if command -v setsid >/dev/null 2>&1; then sess=(setsid)
  elif command -v perl >/dev/null 2>&1; then sess=(perl -MPOSIX -e 'POSIX::setsid() or die "setsid: $!"; exec @ARGV or die "exec: $!"' --)
  else echo "TICK FAILED: neither setsid nor perl: a step cannot be run in a session of its own, nothing run"; return 2; fi
  # the sweep finds a step's leftovers by session id: a ps that cannot print one (macOS) would let them run on
  ps -o sid= -p $$ 2>/dev/null | grep -qE '^ *[0-9]+ *$' \
    || { echo "TICK FAILED: ps cannot print a session id (ps -o sid= -p PID), so a step's leftovers could not be swept: nothing run (procps ps, Linux)"; return 2; }
  for tmo in timeout gtimeout; do command -v "$tmo" >/dev/null 2>&1 && break; tmo=""; done
  [ -n "$tmo" ] || { echo "TICK FAILED: no timeout(1) or gtimeout (coreutils): step timeouts cannot be enforced, nothing run"; return 2; }
  steps="$(cm_cfg_json .tick.steps '[]')"
  printf '%s' "$steps" | jq -e -L "$HERE" 'include "tick-steps"; tick_steps_ok' >/dev/null 2>&1 \
    || { echo "TICK FAILED: tick.steps in ${CM_CONFIG_FILE:-no config} is missing or malformed (see scripts/tick-runner.sh --help)"; return 2; }
  # the raw value: a default only when the key is omitted or null (cm_cfg_json would turn false into the default too)
  timeout_s="$(printf '%s' "$CM_CFG_JSON" | jq -c -L "$HERE" 'include "tick-steps"; .tick.step_timeout_s | tick_or(620)' 2>/dev/null)"; timeout_s="${timeout_s:-620}"
  printf '%s' "$timeout_s" | jq -e -L "$HERE" 'include "tick-steps"; tick_timeout_ok' >/dev/null 2>&1 \
    || { echo "TICK FAILED: tick.step_timeout_s must be a whole number of seconds, 1 or more: '$timeout_s'"; return 2; }
  # the tools the steps declare (requires, `cli` = the configured fleet CLI) must be on this PATH: a missing one stops the
  # tick here, before the lock, instead of showing up as a failed step every 20 minutes
  missing=""
  while IFS=$'\t' read -r n t; do
    [ -n "$n" ] || continue
    if [ "$t" = cli ]; then
      c="$(cm_cli)" || { echo "TICK FAILED: step $n requires cli, but the configured fleet CLI is unknown, nothing run"; return 2; }
    else c="$t"; fi
    case "$c" in /*) ;; */*) echo "TICK FAILED: step $n requires $t, but '$c' is a relative path (cron starts in another directory): use an absolute path or a bare command name, nothing run"; return 2 ;; esac
    command -v "$c" >/dev/null 2>&1 || { [ "$t" = cli ] && t="cli ($c)"; missing="$missing; step $n requires $t"; }
  done < <(printf '%s' "$steps" | jq -r '.[] | .name as $n | (.requires // [])[] | [$n, .] | @tsv')
  [ -z "$missing" ] || { echo "TICK FAILED: not found on PATH${missing}: nothing run"; return 2; }
  if [ "$PREFLIGHT" -eq 1 ]; then echo "TICK preflight ok: tools, ps session id and tick config are fine"; return 0; fi
  # absolute before the cd below: steps and every later path use these
  CM_HOME="$(mkdir -p -- "$CM_HOME" && cd -- "$CM_HOME" && pwd)" || { echo "TICK FAILED: cannot create or enter CM_HOME"; return 2; }
  if [ -n "${CM_CONFIG:-}" ] && [ -n "${CM_CONFIG_FILE:-}" ]; then
    CM_CONFIG="$(cd -- "$(dirname -- "$CM_CONFIG_FILE")" && pwd)/$(basename -- "$CM_CONFIG_FILE")"; export CM_CONFIG
  fi
  export CM_HOME
  T="$CM_HOME/tick"; R="$CM_HOME/tick.d"
  mkdir -p "$R" || { echo "TICK FAILED: cannot create $R"; return 2; }
  exec 9>"$CM_HOME/tick.lock"
  flock -n 9 || { echo "TICK SKIPPED: another tick holds $CM_HOME/tick.lock (started $(cat "$R/started" 2>/dev/null || echo unknown))"; return 4; }
  date -u +%Y-%m-%dT%H:%M:%SZ > "$R/started" || { echo "TICK FAILED: cannot write $R/started (disk full or read-only?)"; return 3; }
  # a run is built in its own directory and published by one rename of the `tick` link when it is complete
  id="r-$(date -u +%Y%m%dT%H%M%SZ)-$(printf '%07d' "$$")"; O="$R/$id"
  mkdir -p "$O" || { echo "TICK FAILED: cannot create $O"; return 2; }
  cp -- "$R/started" "$O/start" && : > "$O/rc" || { echo "TICK FAILED: cannot write the run record in $O (disk full or read-only?): the previous run stays published"; return 3; }
  rec() { printf '%s\n' "$1" >> "$O/rc" 2>/dev/null || recfail=1; }
  legacy=0   # 1 while the old flat tick/ is moved aside to $R/legacy: a TERM then puts it back
  trap 'reap_child "${spid:-}"; [ "$launching" -ne 1 ] || reap_child "${!-}"; if [ "$legacy" -eq 1 ] && [ ! -e "$T" ] && [ ! -L "$T" ]; then mv -- "$R/legacy" "$T" 2>/dev/null; fi; exit 143' TERM INT HUP
  cd "$skill" || return 2
  while IFS= read -r -u 3 s; do
    n="$(jq -r .name <<<"$s")"; cmd="$(jq -r .cmd <<<"$s")"
    to="$(jq -r --arg d "$timeout_s" '.timeout_s // $d' <<<"$s")"; onfail="$(jq -r '.on_fail // "continue"' <<<"$s")"
    unmet=""
    for d in $(jq -r '(.needs // [])[]' <<<"$s"); do
      grep -qE -- "^$d rc=0 [0-9]+s\$" "$O/rc" || unmet="$unmet $d"
    done
    if [ -n "$unmet" ]; then rec "$n skipped (needs:$unmet)"; continue; fi
    t0=$SECONDS
    # TERM at the timeout, KILL 30 s later when the step ignores it: a hung step cannot hold the lock
    # a session of its own: whatever the step leaves behind (even in a group an inner timeout made) is swept below
    launching=1   # only between the launch and the saved pid is $! this step's: afterwards it is stale and may be reused
    CM_TICK_OUT="$O" "${sess[@]}" "$tmo" -k 30 "$to" bash -c "$cmd" </dev/null >"$O/$n.out" 2>&1 9>&- 3<&- &
    spid=$!; launching=0
    wait "$spid"; rc=$?
    reap_session "$spid"; spid=""
    rec "$n rc=$rc $((SECONDS - t0))s"
    if [ "$rc" -eq 0 ] || [ "$onfail" = continue ]; then continue; fi
    failed="$failed $n(rc=$rc: $(tail -n 1 "$O/$n.out" 2>/dev/null | cut -c1-200))"
    [ "$onfail" = stop ] && break
  done 3< <(printf '%s' "$steps" | jq -c '.[]')
  rec DONE
  # every line of the record must have landed, ending in DONE, or nothing is published and the previous run stays
  if [ "$recfail" -ne 0 ] || [ "$(tail -n 1 "$O/rc" 2>/dev/null)" != DONE ]; then
    echo "TICK FAILED: cannot write the run record in $O (disk full or read-only?): the previous run stays published"; return 3
  fi
  # an old flat tick/ directory (before the link) stayed readable during the run: it moves aside only now, just
  # before the link takes its name, and goes back when the link cannot be published
  if [ -d "$T" ] && [ ! -L "$T" ]; then
    legacy=1
    rm -rf -- "${R:?}/legacy" && mv -T -- "$T" "$R/legacy" || { legacy=0; echo "TICK FAILED: cannot move the old $T aside: the previous run stays published"; return 2; }
  fi
  ln -s "tick.d/$id" "$CM_HOME/tick.new.$$" && { mv -fT -- "$CM_HOME/tick.new.$$" "$T" 2>/dev/null || perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$CM_HOME/tick.new.$$" "$T"; } \
    || {
      rm -f -- "$CM_HOME/tick.new.$$"
      if [ "$legacy" -eq 1 ]; then
        mv -- "$R/legacy" "$T" || { legacy=0; echo "TICK FAILED: cannot publish $O as $T, and cannot restore the old run: it is in $R/legacy"; return 2; }
      fi
      legacy=0; echo "TICK FAILED: cannot publish $O as $T"; return 2; }
  legacy=0
  rm -rf -- "${R:?}/legacy"
  # prune (we hold the lock, so any other run that is not whole is a crash leftover): never the run `tick` links to,
  # the 2 newest whole runs stay, the rest go. Names start with a fixed-width UTC time, so a reverse sort is newest first.
  cur="$(readlink -f -- "$T")"; keep=0
  ls -1d "$R"/r-* 2>/dev/null | sort -r | while IFS= read -r old; do
    [ "$(readlink -f -- "$old")" != "$cur" ] || continue
    if [ "$(tail -n 1 "$old/rc" 2>/dev/null)" = DONE ] && [ "$keep" -lt 2 ]; then keep=$((keep + 1)); continue; fi
    rm -rf -- "${old:?}"
  done
  if [ -n "$failed" ]; then echo "TICK FAILED:$failed"; return 1; fi
  echo "TICK ok: $(grep -c ' rc=' "$O/rc") steps, see $T/rc"
}
# The whole body is parsed before it runs, and exit is the last thing read: a skill-sync that rewrites this
# file mid-tick cannot change what bash executes.
main "$@"; exit $?
