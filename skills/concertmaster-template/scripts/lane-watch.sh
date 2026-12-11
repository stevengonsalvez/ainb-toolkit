#!/usr/bin/env bash
# lane-watch.sh: the event wake on lane worktree comments. It waits until a lane posts a NEW line the concertmaster acts on
# (cm:ask, cm:blocked, cm:waiting-owner, cm:merge-ready, cm:merged, cm:done) on any host, prints one line per new
# event and exits, so a background shell that runs it wakes the concertmaster's session the moment a lane needs it,
# not at the next tick. Without it the tick delay is the ask latency (a merge-ready PR waited 31 minutes for a 45
# minute tick).
#
#   scripts/lane-watch.sh [--interval <s>] [--max <s>] [--once]
#
# Output, one line per new event, oldest pass first: `EVENT <tag> <host> <worktree> <text, at most 200 characters>`.
# Only these tags wake (W-R9: a status line addressed to nobody wakes nobody). Never read: the concertmaster's own
# worktree (worktrees.self_name: its own posts never wake it) and the worktrees.never_touch names.
#
# Seen lines live in $CM_HOME/watch/lane-watch.seen.json, keyed by host, worktree path, tag and text. A first run with
# no seen file records what is there and prints `lane-watch: primed <n>` on stderr (the tick's asks.sh already lists
# what was open before the watch started), then keeps watching. A line that disappears is forgotten, so the same line
# posted again later is a new event; a host that was not read keeps its lines (absence there proves nothing).
#
# Liveness: every pass writes `<epoch> <interval> <pid>` to $CM_HOME/watch/lane-watch.alive, which
# scripts/watch-check.sh (a tick runner step) reads to flag a watch that died or was never armed.
#
# Each pass reads every host through the shared reader (scripts/fleet-read.sh, each call bounded by CM_HOST_TIMEOUT).
# --interval: seconds between passes (default 60; it reads the fleet CLI, not GitHub). --max: give up after this many
# seconds with no event (default 1800). --once: one pass, then exit.
# Exit: 0 printed at least one event; 3 no event before --max (or in the --once pass): re-arm; 1 the seen file could not
# be written; 2 usage.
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

DIR="$CM_HOME/watch"; mkdir -p "$DIR" || { cm_warn "lane-watch.sh: cannot create $DIR"; exit 1; }
SEEN="$DIR/lane-watch.seen.json"; ALIVE="$DIR/lane-watch.alive"
SELF="$(cm_cfg .worktrees.self_name concertmaster)"
NEVER="${CM_NEVER_TOUCH:-$(cm_cfg .worktrees.never_touch)}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cm-lane-watch.XXXXXX")" || { cm_warn "lane-watch.sh: cannot create a temp dir"; exit 1; }
trap 'rm -rf -- "${TMP:?}"' EXIT
# shellcheck disable=SC2086  # NEVER is a space-joined list on purpose
{ printf '%s\n' "$SELF"; printf '%s\n' $NEVER; } | tr '[:upper:]' '[:lower:]' | grep . | jq -R . | jq -sc . > "$TMP/skip.json" 2>/dev/null \
  || printf '[]\n' > "$TMP/skip.json"

# pass <dir>: read every host, write the current lines to <dir>/cur.json and the hosts read to <dir>/read.json
pass() {
  local d="$1" hname wl
  mkdir -p "$d/fleet"; : > "$d/items.ndjson"
  cm_fleet_worktrees "$d/fleet"
  while IFS="$(printf '\t')" read -r hname wl; do
    [ -n "$wl" ] || continue
    # shellcheck disable=SC2016  # jq program
    jq -c -L "$HERE" --arg host "$hname" --slurpfile skip "$TMP/skip.json" '
      include "comment-segs";
      def clean: tostring | gsub("[[:cntrl:]]+"; " ");
      .result.worktrees[] | . as $w
      | ($w.displayName // (($w.path // "") | split("/") | last) // "") as $n
      | select((($n | tostring | ascii_downcase) as $l | any($skip[0][]; . == $l)) | not)
      | ($w.comment | comment_segs[])
      | capture("^cm:(?<tag>ask|blocked|waiting-owner|merge-ready|merged|done)(?::|\\s+|$)\\s*(?<text>.*)$")
      | {host: $host, worktree: ($n | clean), path: ($w.path // ""), tag: ("cm:" + .tag), text: (.text | clean | .[0:200])}
      | . + {key: ([.host, .path, .tag, .text] | join("\u0001"))}' "$wl" >> "$d/items.ndjson" 2>/dev/null || true
  done < <(jq -r '[.host, .file] | @tsv' "$d/fleet/hosts.ndjson")
  jq -sc 'unique_by(.key)' "$d/items.ndjson" > "$d/cur.json"
  jq -sc 'map(.host) | unique' "$d/fleet/hosts.ndjson" > "$d/read.json"
}

start="$(date +%s)"; n=0
while :; do
  n=$((n + 1)); d="$TMP/p$n"
  printf '%s %s %s\n' "$(date +%s)" "$INTERVAL" "$$" > "$ALIVE"
  pass "$d"
  if [ ! -s "$SEEN" ] || ! jq -e 'type == "object"' "$SEEN" >/dev/null 2>&1; then
    jq -c 'map({(.key): .host}) | add // {}' "$d/cur.json" > "$SEEN.new" && mv -f "$SEEN.new" "$SEEN" || { cm_warn "lane-watch.sh: cannot write $SEEN"; exit 1; }
    printf 'lane-watch: primed %s\n' "$(jq 'length' "$SEEN")" >&2
  else
    # new = current lines not seen before; the seen set becomes the current lines plus the kept lines of hosts not read
    jq -r --slurpfile s "$SEEN" '.[] | select(($s[0][.key] // null) == null)
      | "EVENT \(.tag) \(.host) \(.worktree) \(.text)"' "$d/cur.json" > "$d/events.txt"
    jq -c --slurpfile s "$SEEN" --slurpfile r "$d/read.json" '
      (map({(.key): .host}) | add // {}) + ($s[0] | with_entries(select(.value as $h | ($r[0] | index($h)) == null)))' \
      "$d/cur.json" > "$SEEN.new" && mv -f "$SEEN.new" "$SEEN" || { cm_warn "lane-watch.sh: cannot write $SEEN"; exit 1; }
    if [ -s "$d/events.txt" ]; then cat "$d/events.txt"; exit 0; fi
  fi
  [ "$ONCE" = 0 ] || exit 3
  [ $(( $(date +%s) - start + INTERVAL )) -le "$MAX" ] || { echo "lane-watch: no event in ${MAX}s: re-arm"; exit 3; }
  sleep "$INTERVAL"
done
