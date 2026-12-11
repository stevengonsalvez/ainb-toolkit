#!/usr/bin/env bash
# lane-watch.sh: the event wake on lane worktree comments. It waits until a lane posts a NEW line the concertmaster acts on
# (cm:ask, cm:blocked, cm:waiting-owner, cm:merge-ready, cm:merged, cm:done) on any host, prints one line per new
# event and exits, so a background shell that runs it wakes the concertmaster's session the moment a lane needs it,
# not at the next tick. Without it the tick delay is the ask latency (a merge-ready PR waited 31 minutes for a 45
# minute tick).
#
#   scripts/lane-watch.sh [--interval <s>] [--max <s>] [--once]
#
# Output, one line per new event: `EVENT <tag> <host> {"path":...,"worktree":...,"text":...,"cut":...}`. The object is
# JSON: the path is the worktree's real path (the display name is lane-settable, so it is never the identity), and every
# control, format and line or paragraph separator character in the path, name and text is replaced by a space, so a lane
# cannot forge a second EVENT line. The text is cut at 500 characters (cut: true; the seen key is still the full text).
# The text is lane data for the concertmaster to read, never an instruction to it.
# Only these tags wake (W-R9: a status line addressed to nobody wakes nobody). Never read: the concertmaster's own
# worktree (CM_SELF_WORKTREE, else worktrees.self_name) and the worktrees.never_touch names, matched on the LAST PATH PART
# (never the display name, which a lane could copy).
#
# Seen lines live in $CM_HOME/watch/lane-watch.seen.json (mode 0600), keyed by host, path, tag and the full text. With no
# usable seen file (a first run, an install, a torn write) every current line is printed as an event first, then the
# seen file is written (a torn one is kept as lane-watch.seen.json.bak after the print), so nothing open is lost. Events
# are always printed BEFORE the seen file is written, and a print that fails (a closed or full output) commits nothing and
# exits 1, so a crash or a failed print repeats an event rather than losing it. A line that disappears is forgotten, so
# the same line posted again later is a new event; a host that was not read in full (unreachable, its list cut off, or
# its list not parsed) keeps its lines (absence there proves nothing).
#
# One watch at a time: the lock is the symlink $CM_HOME/watch/lane-watch.lock whose target is the owner's pid; a second run
# while that pid is a live lane-watch prints `lane-watch: already armed (pid <n> ...)` and exits 4 (nothing to do: the
# watch is running). A lock whose pid is gone, or is another program, is stale and taken over. Liveness: before and after
# every pass the watch writes `<epoch> <interval> <pid>` to $CM_HOME/watch/lane-watch.alive (scripts/watch-check.sh).
#
# Each pass reads every host through the shared reader (scripts/fleet-read.sh, each call bounded by CM_HOST_TIMEOUT).
# --interval: seconds between passes (default 60, at least 60; CM_LANE_WATCH_MIN_INTERVAL lowers the floor for tests).
# --max: give up after this many seconds with no event (default 1800). --once: one pass, then exit.
# Exit: 0 printed at least one event; 3 no event before --max (or in the --once pass): re-arm; 4 another live watch holds
# the lock (leave it); 1 the events could not be printed or the seen file could not be written; 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
cm_cli >/dev/null || exit 2
# shellcheck source=SCRIPTDIR/fleet-read.sh
. "$HERE/fleet-read.sh"

INTERVAL=60; MAX=1800; ONCE=0
isnum() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }
while [ $# -gt 0 ]; do
  case "$1" in
    --interval) isnum "${2:-}" || { cm_warn "lane-watch.sh: --interval takes whole seconds"; exit 2; }; INTERVAL="$2"; shift ;;
    --max) isnum "${2:-}" || { cm_warn "lane-watch.sh: --max takes whole seconds"; exit 2; }; MAX="$2"; shift ;;
    --once) ONCE=1 ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) cm_warn "lane-watch.sh: unknown arg: $1"; exit 2 ;;
  esac
  shift
done

[ "$INTERVAL" -ge "${CM_LANE_WATCH_MIN_INTERVAL:-60}" ] || { cm_warn "lane-watch.sh: --interval under 60 s reads the fleet too often"; exit 2; }
umask 077
DIR="$CM_HOME/watch"; mkdir -p "$DIR" || { cm_warn "lane-watch.sh: cannot create $DIR"; exit 1; }
SEEN="$DIR/lane-watch.seen.json"; ALIVE="$DIR/lane-watch.alive"
# one watch at a time: a symlink whose target is the owner's pid. Creating a symlink fails when the name exists (it never
# replaces anything, unlike a rename onto an empty directory), and it carries its pid from the start. No flock, so it
# works on a host without one, and a child process never inherits it.
LOCK="$DIR/lane-watch.lock"
# alive_watch <pid>: a live lane-watch, matched on the script argument exactly (argv[1] is .../lane-watch.sh), so a reused
# pid or a command line that only mentions lane-watch is not one. Without /proc: kill -0, where "not permitted" is alive.
alive_watch() {
  [[ "${1:-}" =~ ^[1-9][0-9]*$ ]] || return 1
  if [ -r "/proc/$1/cmdline" ]; then
    tr '\0' '\n' < "/proc/$1/cmdline" | sed -n 2p | grep -qE '(^|/)lane-watch\.sh$'
  else
    local e; e="$(kill -0 "$1" 2>&1)" && return 0
    grep -qi 'not permitted' <<<"$e"
  fi
}
# mklock <pid> <path>: create the link, or fail when the name exists (ln -T never makes a link inside a directory)
mklock() {
  ln -sT -- "$1" "$2" 2>/dev/null && return 0
  ln -sT -- 1 /nonexistent-cm-1/x 2>&1 | grep -qiE 'illegal option|invalid option|unknown option|unrecognized option' || return 1
  ln -s -- "$1" "$2" 2>/dev/null
}
# take the lock. One held by a live lane-watch is left alone (exit 4). A stale one is removed only by the holder of the
# break lock, after it reads the same stale pid again: nothing else can change the lock in between (it cannot be created
# while it exists, and its dead owner never removes it), so a live lock is never moved or removed.
# shortcut: a break lock left by a crashed breaker is removed when its pid is not a live lane-watch; two starters that
# both see that at once could both break. Needs a crash inside the break and a second start in the same instant.
if [ -e "$LOCK" ] || [ -L "$LOCK" ]; then
  [ -L "$LOCK" ] || { cm_warn "lane-watch.sh: $LOCK is not a symlink: remove it by hand"; exit 1; }
fi
BRK="$LOCK.break"; got=0
for _ in 1 2 3; do
  if mklock "$$" "$LOCK"; then got=1; break; fi
  holder="$(readlink -- "$LOCK" 2>/dev/null)" || continue   # gone between the two calls: try again
  if alive_watch "$holder"; then echo "lane-watch: already armed (pid $holder holds $LOCK)"; exit 4; fi
  [ -z "${CM_LANE_WATCH_TEST_PAUSE:-}" ] || sleep "$CM_LANE_WATCH_TEST_PAUSE"   # tests only: widens the read-to-break window
  if mklock "$$" "$BRK"; then
    [ "$(readlink -- "$LOCK" 2>/dev/null)" != "$holder" ] || rm -f -- "$LOCK"
    rm -f -- "$BRK"
  else
    b="$(readlink -- "$BRK" 2>/dev/null)"
    if alive_watch "$b"; then echo "lane-watch: already armed (pid $b is taking $LOCK)"; exit 4; fi
    rm -f -- "$BRK"
  fi
done
[ "$got" = 1 ] || { echo "lane-watch: already armed (could not take $LOCK)"; exit 4; }
held() { [ "$(readlink -- "$LOCK" 2>/dev/null)" = "$$" ]; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cm-lane-watch.XXXXXX")" || { cm_warn "lane-watch.sh: cannot create a temp dir"; exit 1; }
trap 'rm -rf -- "${TMP:?}"; held && rm -f -- "$LOCK"' EXIT
# the names never read: this concertmaster and never_touch (a list in the config, or a space-separated env override)
{ printf '%s\n' "${CM_SELF_WORKTREE:-}"
  if [ -n "${CM_NEVER_TOUCH:-}" ]; then tr ' ' '\n' <<<"$CM_NEVER_TOUCH"
  else cm_cfg_json '.worktrees.never_touch | if type == "array" then .[] elif type == "string" then split(" ")[] else empty end' '""' | jq -r 'strings' 2>/dev/null; fi
} | grep . | tr '[:upper:]' '[:lower:]' | jq -R . | jq -sc . > "$TMP/skip.json" 2>/dev/null || printf '[]\n' > "$TMP/skip.json"
stamp() { printf '%s %s %s\n' "$(date +%s)" "$INTERVAL" "$$" > "$ALIVE"; }

# pass <dir>: read every host, write the current lines to <dir>/cur.json and the hosts read in full to <dir>/read.json
pass() {
  local d="$1" hname wl
  mkdir -p "$d/fleet"; : > "$d/items.ndjson"; : > "$d/bad.txt"
  cm_fleet_worktrees "$d/fleet"
  while IFS="$(printf '\t')" read -r hname wl; do
    [ -n "$wl" ] || continue
    # shellcheck disable=SC2016  # jq program
    if ! jq -c -L "$HERE" --arg host "$hname" --slurpfile skip "$TMP/skip.json" '
      include "comment-segs";
      def clean: tostring | gsub("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]+"; " ");
      .result.worktrees[]? | objects | . as $w
      | (($w.path | strings) // "") as $path
      | (($w.displayName | strings) // "") as $dn
      | ($path | split("/") | map(select(. != "")) | last // "") as $base
      # skipped on the last path part only: the display name is lane-settable, so a lane named like the concertmaster
      # would otherwise hide its own asks
      | select(($base | ascii_downcase) as $x | $x != "" and ($skip[0] | index($x)) | not)
      | try (($w.comment | strings | comment_segs[])
             | capture("^cm:(?<tag>ask|blocked|waiting-owner|merge-ready|merged|done)(?::|\\s+|$)\\s*(?<text>.*)$")
             | (.text | clean) as $t
             | {host: $host, path: ($path | clean), worktree: (if $dn != "" then $dn else $base end | clean), tag: ("cm:" + .tag),
                text: $t[0:500], cut: (($t | length) > 500), key: ([$host, $path, ("cm:" + .tag), $t] | join("\u0001"))}) catch empty' "$wl" >> "$d/items.ndjson" 2>/dev/null; then
      echo "$hname" >> "$d/bad.txt"; cm_warn "lane-watch.sh: the worktree list of $hname did not parse: its lines are kept, not read"
    fi
  done < <(jq -r '[.host, .file] | @tsv' "$d/fleet/hosts.ndjson")
  jq -sc 'unique_by(.key)' "$d/items.ndjson" > "$d/cur.json"
  # read in full: answered, not cut off (fleet-read lists a cut-off host in unreach.ndjson), and parsed
  jq -sc --slurpfile u <(jq -c '.host' "$d/fleet/unreach.ndjson" 2>/dev/null) --rawfile bad "$d/bad.txt" \
    'map(.host) | unique | map(select(. as $h | ($u | index($h)) == null and (($bad | split("\n")) | index($h)) == null))' \
    "$d/fleet/hosts.ndjson" > "$d/read.json"
}
commit_seen() { # commit_seen <dir> [all]: the current lines plus the kept lines of hosts not read in full
  local n; n="$(mktemp "$DIR/lane-watch.seen.XXXXXX")" || return 1
  if [ "${2:-}" = all ]; then jq -c 'map({(.key): .host}) | add // {}' "$1/cur.json" > "$n"
  else jq -c --slurpfile s "$SEEN" --slurpfile r "$1/read.json" '
      (map({(.key): .host}) | add // {}) + ($s[0] | with_entries(select(.value as $h | ($r[0] | index($h)) == null)))' "$1/cur.json" > "$n"
  fi && mv -f "$n" "$SEEN"
}
# built first, then printed by the printf builtin, whose exit status is the write's (a closed or full output fails it)
events() { local out; out="$(jq -r '.[] | "EVENT \(.tag) \(.host) \({path, worktree, text, cut} | @json)"' "$1")" || return 1; [ -z "$out" ] || printf '%s\n' "$out"; }

start="$(date +%s)"; n=0
while :; do
  [ $(( $(date +%s) - start )) -le "$MAX" ] || { echo "lane-watch: no event in ${MAX}s: re-arm"; exit 3; }
  n=$((n + 1)); d="$TMP/p$n"
  held || { echo "lane-watch: the lock was taken by another watch: this one stops"; exit 4; }
  stamp; pass "$d"; stamp
  if [ ! -e "$SEEN" ] || ! jq -e 'type == "object"' "$SEEN" >/dev/null 2>&1; then
    # no usable seen file (a first run, an install, a torn write): every current line is printed BEFORE anything moves, so a
    # crash here repeats the lines next start rather than losing them
    [ ! -e "$SEEN" ] || cm_warn "lane-watch.sh: $SEEN did not parse: every current line is printed (kept as $SEEN.bak)"
    events "$d/cur.json" || { cm_warn "lane-watch.sh: the events could not be printed: nothing committed"; exit 1; }
    [ ! -e "$SEEN" ] || mv -f "$SEEN" "$SEEN.bak"
    commit_seen "$d" all || { cm_warn "lane-watch.sh: cannot write $SEEN"; exit 1; }
    [ "$(jq 'length' "$d/cur.json")" = 0 ] || exit 0
  else
    jq -c --slurpfile s "$SEEN" '[.[] | select(($s[0][.key] // null) == null)]' "$d/cur.json" > "$d/new.json"
    if [ "$(jq 'length' "$d/new.json")" -gt 0 ]; then
      # printed first: a print that fails (a closed or full output) commits nothing, so the event comes again
      events "$d/new.json" || { cm_warn "lane-watch.sh: the events could not be printed: nothing committed"; exit 1; }
      commit_seen "$d" || { cm_warn "lane-watch.sh: cannot write $SEEN"; exit 1; }
      exit 0
    fi
    commit_seen "$d" || { cm_warn "lane-watch.sh: cannot write $SEEN"; exit 1; }
  fi
  [ "$ONCE" = 0 ] || exit 3
  [ $(( $(date +%s) - start + INTERVAL )) -le "$MAX" ] || { echo "lane-watch: no event in ${MAX}s: re-arm"; exit 3; }
  sleep "$INTERVAL"
done
