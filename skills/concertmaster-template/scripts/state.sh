#!/usr/bin/env bash
# state.sh: the small structured state file: pins, budgets and open threads in one JSON file, plus an append-only log that
# rotates to an archive. Small on purpose: a lane or a tick reads one object, not a long prose file.
#
#   scripts/state.sh init                  # create the state file if it does not exist
#   scripts/state.sh get [<path>]          # the whole file, or one value (dotted path, e.g. pins.release)
#   scripts/state.sh set <path> <value>    # <value> is JSON when it parses, else a string; the path is section.key[.key...]
#   scripts/state.sh log <text>            # one line `<UTC> <who> <text>` in the log; rotates first when the log is full
#   scripts/state.sh check                 # the tick step: refuses a state path that does not exist or is not state
#
# $CM_HOME/state.json (config state.path, env CM_STATE_FILE): {"version":1,"pins":{},"budgets":{},"threads":{}}. pins hold
# values that must not drift (a pinned version, a frozen window), budgets what a lane may spend, threads the open threads.
# `set` only writes under those three sections (a path of at least two parts), so the shape cannot be damaged.
#
# The log is $CM_HOME/state.log. At state.log_max_bytes (default 65536) the next `log` moves it to
# $CM_HOME/state-archive/state-<UTC>-<pid>.log and starts a new one; the archive is never read by a tick. Every log line
# names who wrote it (env CM_WHO, default `concertmaster`), so a rule or a change can be traced to an actor and a time.
# A log line or a stored string that looks like a credential is refused.
#
# Writes take a lock (a directory next to the file) and replace the file in one rename.
# Exit: 0 done; 1 refused or failed (the reason on stderr, or on stdout for `check`); 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'state: %s\n' "$1" >&2; exit "${2:-1}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 1
STATE="${CM_STATE_FILE:-$(cm_cfg .state.path "$CM_HOME/state.json")}"
LOG="${CM_STATE_LOG:-$(cm_cfg .state.log "$CM_HOME/state.log")}"
# shellcheck disable=SC2088  # the literal "~/" is the config value, expanded by hand here
case "$STATE" in "~/"*) STATE="$HOME/${STATE#\~/}" ;; esac
# shellcheck disable=SC2088
case "$LOG" in "~/"*) LOG="$HOME/${LOG#\~/}" ;; esac
ARCH="$(dirname "$LOG")/state-archive"
MAXB="$(cm_cfg .state.log_max_bytes 65536)"; [[ $MAXB =~ ^[1-9][0-9]*$ ]] || MAXB=65536
PATH_RE='^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*$'
EMPTY='{"version":1,"pins":{},"budgets":{},"threads":{}}'

lock() { local n=0; while ! mkdir "$STATE.lock" 2>/dev/null; do n=$((n + 1)); [ "$n" -le 50 ] || die "the state is locked ($STATE.lock): another writer is running" 1; sleep 0.1; done; trap 'rmdir "$STATE.lock" 2>/dev/null' EXIT; }
valid() { jq -e 'type == "object" and .version == 1 and (.pins | type) == "object" and (.budgets | type) == "object" and (.threads | type) == "object"' "$1" >/dev/null 2>&1; }

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  init)
    [ $# -eq 0 ] || die "usage: state.sh init" 2
    mkdir -p "$(dirname "$STATE")" 2>/dev/null || die "cannot create $(dirname "$STATE")" 1
    if [ -e "$STATE" ]; then valid "$STATE" && { echo "state: $STATE exists"; exit 0; } || die "$STATE exists but is not a state file" 1; fi
    printf '%s\n' "$EMPTY" > "$STATE" || die "cannot write $STATE" 1
    echo "state: created $STATE"
    ;;
  check)
    [ $# -eq 0 ] || die "usage: state.sh check" 2
    [ -e "$STATE" ] || { echo "refused: the state path does not exist: $STATE (run scripts/state.sh init)"; exit 1; }
    valid "$STATE" || { echo "refused: $STATE is not a state file (version 1 with pins, budgets and threads)"; exit 1; }
    echo "ok: $STATE"
    ;;
  get)
    [ $# -le 1 ] || die "usage: state.sh get [<path>]" 2
    [ -f "$STATE" ] && valid "$STATE" || die "no state file at $STATE (run scripts/state.sh init)" 1
    if [ $# -eq 0 ]; then jq . "$STATE"; exit 0; fi
    [[ $1 =~ $PATH_RE ]] || die "usage: bad path '$1'" 2
    jq -e --arg p "$1" 'getpath($p | split(".")) | select(. != null)' "$STATE" 2>/dev/null || die "no value at $1" 1
    ;;
  set)
    [ $# -eq 2 ] || die "usage: state.sh set <path> <value>" 2
    [[ $1 =~ $PATH_RE ]] || die "usage: bad path '$1'" 2
    case "$1" in pins.*|budgets.*|threads.*) ;; *) die "usage: the path starts with pins., budgets. or threads." 2 ;; esac
    if printf '%s' "$2" | cm_text_looks_secret; then die "refused: the value looks like it holds a credential" 1; fi
    [ -f "$STATE" ] && valid "$STATE" || die "no state file at $STATE (run scripts/state.sh init)" 1
    if printf '%s' "$2" | jq -e . >/dev/null 2>&1; then val="$2"; else val="$(jq -n --arg v "$2" '$v')"; fi
    lock
    tmp="$(mktemp "$STATE.XXXXXX")" || die "cannot write next to $STATE" 1
    if jq --arg p "$1" --argjson v "$val" 'setpath($p | split("."); $v)' "$STATE" > "$tmp" && valid "$tmp"; then mv "$tmp" "$STATE"; else rm -f "$tmp"; die "could not set $1" 1; fi
    echo "state: set $1"
    ;;
  log)
    [ $# -ge 1 ] || die "usage: state.sh log <text>" 2
    text="$(printf '%s' "$*" | tr '\r\n\t' '   ' | tr -d '[:cntrl:]')"
    [ -n "$text" ] || die "usage: the text is empty" 2
    [ "${#text}" -le 500 ] || die "refused: the log text is longer than 500 characters" 1
    if printf '%s' "$text" | cm_text_looks_secret; then die "refused: the text looks like it holds a credential" 1; fi
    who="$(printf '%s' "${CM_WHO:-concertmaster}" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-40)"
    mkdir -p "$(dirname "$LOG")" 2>/dev/null || die "cannot create $(dirname "$LOG")" 1
    if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" | tr -d ' ')" -ge "$MAXB" ]; then
      mkdir -p "$ARCH" 2>/dev/null || die "cannot create $ARCH" 1
      mv "$LOG" "$ARCH/state-$(date -u +%Y%m%dT%H%M%SZ)-$$.log" || die "cannot rotate $LOG" 1
    fi
    printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$who" "$text" >> "$LOG" || die "cannot write $LOG" 1
    ;;
  -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
  *) die "usage: state.sh init|get|set|log|check (see --help)" 2 ;;
esac
