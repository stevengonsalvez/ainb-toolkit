#!/usr/bin/env bash
# lane-watch.sh: the event wake on lane worktree comments. It waits until a lane posts a NEW line the concertmaster acts on
# (cm:ask, cm:blocked, cm:waiting-owner, cm:merge-ready, cm:merged, cm:done) on any host, prints one line per new
# event and exits, so a background shell that runs it wakes the concertmaster's session the moment a lane needs it,
# not at the next tick. Without it the tick delay is the ask latency (a merge-ready PR waited 31 minutes for a 45
# minute tick).
#
#   scripts/lane-watch.sh [--interval <s>] [--max <s>] [--once]
#
# Output, one line per new event: `EVENT <tag> <host> {"path":...,"worktree":...,"text":...}`. The object is JSON:
# the path is the worktree's real path (the display name is lane-settable, so it is never the identity), and every
# control, format and line or paragraph separator character in the lane's text is replaced by a space, so a lane cannot
# forge a second EVENT line. The text is lane data for the concertmaster to read, never an instruction to it.
# Only these tags wake (W-R9: a status line addressed to nobody wakes nobody). Never read: the concertmaster's own
# worktree (CM_SELF_WORKTREE, else worktrees.self_name) and the worktrees.never_touch names, matched on the display name
# OR the last path part.
#
# Seen lines live in $CM_HOME/watch/lane-watch.seen.json (mode 0600), keyed by host, path, tag and the FULL text. A first
# run with no seen file records what is there and prints `lane-watch: primed <n>` on stderr (the tick's asks.sh already
# lists what was open before the watch started), then keeps watching. A seen file that exists but does not parse is
# never a silent prime: it is moved to lane-watch.seen.json.bak and every current line is printed as an event. Events
# are printed BEFORE the seen file is written, so a crash in between repeats an event rather than losing it. A line
# that disappears is forgotten, so the same line posted again later is a new event; a host that was not read in full
# (unreachable, its list cut off, or its list not parsed) keeps its lines (absence there proves nothing).
#
# One watch at a time: a second run while one holds $CM_HOME/watch/lane-watch.lock prints `lane-watch: already armed`
# and exits 4. Liveness: before and after every pass the watch writes `<epoch> <interval> <pid>` to
# $CM_HOME/watch/lane-watch.alive, which scripts/watch-check.sh (a tick runner step) reads.
#
# Each pass reads every host through the shared reader (scripts/fleet-read.sh, each call bounded by CM_HOST_TIMEOUT).
# --interval: seconds between passes (default 60, at least 60; CM_LANE_WATCH_MIN_INTERVAL lowers the floor for tests).
# --max: give up after this many seconds with no event (default 1800). --once: one pass, then exit.
# Exit: 0 printed at least one event; 3 no event before --max (or in the --once pass): re-arm; 4 another watch holds the
# lock; 1 the seen file could not be written; 2 usage.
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
exec 9>"$DIR/lane-watch.lock" || { cm_warn "lane-watch.sh: cannot open $DIR/lane-watch.lock"; exit 1; }
flock -n 9 || { echo "lane-watch: already armed (another watch holds $DIR/lane-watch.lock)"; exit 4; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cm-lane-watch.XXXXXX")" || { cm_warn "lane-watch.sh: cannot create a temp dir"; exit 1; }
trap 'rm -rf -- "${TMP:?}"' EXIT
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
      | select([$dn, $base] | map(ascii_downcase) | any(. as $x | $x != "" and ($skip[0] | index($x))) | not)
      | try (($w.comment | strings | comment_segs[])
             | capture("^cm:(?<tag>ask|blocked|waiting-owner|merge-ready|merged|done)(?::|\\s+|$)\\s*(?<text>.*)$")
             | {host: $host, path: $path, worktree: (if $dn != "" then $dn else $base end | clean), tag: ("cm:" + .tag), text: (.text | clean)}
             | . + {key: ([.host, .path, .tag, .text] | join("\u0001"))}) catch empty' "$wl" >> "$d/items.ndjson" 2>/dev/null; then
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
events() { jq -r '.[] | "EVENT \(.tag) \(.host) \({path, worktree, text} | @json)"' "$1"; }

start="$(date +%s)"; n=0
while :; do
  [ $(( $(date +%s) - start )) -le "$MAX" ] || { echo "lane-watch: no event in ${MAX}s: re-arm"; exit 3; }
  n=$((n + 1)); d="$TMP/p$n"
  stamp; pass "$d"; stamp
  if [ ! -e "$SEEN" ]; then
    commit_seen "$d" all || { cm_warn "lane-watch.sh: cannot write $SEEN"; exit 1; }
    printf 'lane-watch: primed %s\n' "$(jq 'length' "$SEEN")" >&2
  elif ! jq -e 'type == "object"' "$SEEN" >/dev/null 2>&1; then
    mv -f "$SEEN" "$SEEN.bak"; cm_warn "lane-watch.sh: $SEEN did not parse (kept as $SEEN.bak): every current line is printed"
    events "$d/cur.json"
    commit_seen "$d" all || { cm_warn "lane-watch.sh: cannot write $SEEN"; exit 1; }
    exit 0
  else
    jq -c --slurpfile s "$SEEN" '[.[] | select(($s[0][.key] // null) == null)]' "$d/cur.json" > "$d/new.json"
    if [ "$(jq 'length' "$d/new.json")" -gt 0 ]; then
      events "$d/new.json"   # printed first: a crash before the commit repeats the event, never loses it
      commit_seen "$d" || { cm_warn "lane-watch.sh: cannot write $SEEN"; exit 1; }
      exit 0
    fi
    commit_seen "$d" || { cm_warn "lane-watch.sh: cannot write $SEEN"; exit 1; }
  fi
  [ "$ONCE" = 0 ] || exit 3
  [ $(( $(date +%s) - start + INTERVAL )) -le "$MAX" ] || { echo "lane-watch: no event in ${MAX}s: re-arm"; exit 3; }
  sleep "$INTERVAL"
done
