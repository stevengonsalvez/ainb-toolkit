#!/usr/bin/env bash
# owner-ask.sh: ask the owner without a menu: record the question with a safe default and a deadline, page once,
# carry on. When the deadline passes unanswered the tick prints "apply default" and the concertmaster applies it.
#
#   scripts/owner-ask.sh add <question> --default <text> --deadline <minutes>   # record, then page
#   scripts/owner-ask.sh overdue                                                # open asks past their deadline
#   scripts/owner-ask.sh list                                                   # every open ask
#   scripts/owner-ask.sh close <id> [answer]                                    # the owner answered, or the default was applied
#
# $CM_HOME/asks.jsonl is append-only, one JSON object per line: {ev:"ask", id, at, due, question, default} and
# {ev:"close", id, at, answer}. An ask is open until a close line names its id. (scripts/asks.sh reads lane comments
# and keeps its own file, asks-seen.json; the two never share data.)
#
# Paging: config owner.page_command, or env CM_OWNER_PAGE_COMMAND. Same contract as health.alerts.send: {text} in the
# command becomes "$CM_ASK_TEXT" and {to} becomes "$CM_ASK_TO" (owner.page_to), so the question never becomes command
# text and nothing in it can run. With no command the ask is recorded, nothing is paged and the exit is 1: the
# caller knows the owner was not told.
#
# The question and default are one line each, at most 500 and 200 characters, and never credential-shaped. The
# deadline is a whole number of minutes, 1 to 10080. Clock: CM_NOW (epoch seconds) overrides now, for tests.
#
# Exit: 0 done; 1 recorded but not paged (no command, or it failed), or a write failed; 2 usage; 3 refused text.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'owner-ask: %s\n' "$1" >&2; exit "${2:-1}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 1
FILE="$CM_HOME/asks.jsonl"
NOW="${CM_NOW:-$(date +%s)}"
case "$NOW" in ''|*[!0-9]*) die "CM_NOW is not epoch seconds" 2 ;; esac

oneline() { printf '%s' "$1" | tr '\r\n\t' '   ' | tr -d '[:cntrl:]'; }

# open_asks: the ask lines that no close line names, as JSON lines
open_asks() {
  [ -s "$FILE" ] || return 0
  jq -c -s '([.[] | select(.ev == "close") | .id]) as $closed | .[] | select(.ev == "ask" and ((.id | IN($closed[])) | not))' "$FILE" 2>/dev/null \
    || die "$FILE is not a JSON lines file" 1
}

page() { # <text>: 0 when the page command accepted it
  local c="${CM_OWNER_PAGE_COMMAND-$(cm_cfg .owner.page_command)}" to
  to="${CM_OWNER_PAGE_TO-$(cm_cfg .owner.page_to)}"
  [ -n "$c" ] || return 1
  shopt -u patsub_replacement 2>/dev/null || true   # bash 5.2: an & in the replacement must stay literal
  # shellcheck disable=SC2016  # the command text names the variables; bash -c expands them
  local qto='"$CM_ASK_TO"' qtext='"$CM_ASK_TEXT"'
  c="${c//\{to\}/$qto}"
  c="${c//\{text\}/$qtext}"
  CM_ASK_TO="$to" CM_ASK_TEXT="$1" cm_timeout 30 bash -c "$c" </dev/null >/dev/null 2>&1
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  add)
    question=""; dflt=""; mins=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --default)  [ $# -ge 2 ] || die "usage: --default needs a value" 2; dflt="$2"; shift 2 ;;
        --deadline) [ $# -ge 2 ] || die "usage: --deadline needs a value" 2; mins="$2"; shift 2 ;;
        -*) die "usage: owner-ask.sh add <question> --default <text> --deadline <minutes>" 2 ;;
        *)  [ -z "$question" ] || die "usage: one question only (quote it)" 2; question="$1"; shift ;;
      esac
    done
    [ -n "$question" ] && [ -n "$dflt" ] && [ -n "$mins" ] || die "usage: owner-ask.sh add <question> --default <text> --deadline <minutes>" 2
    case "$mins" in ''|*[!0-9]*) die "the deadline is a whole number of minutes (1 to 10080)" 2 ;; esac
    [ "$((10#$mins))" -ge 1 ] && [ "$((10#$mins))" -le 10080 ] || die "the deadline is a whole number of minutes (1 to 10080)" 2
    question="$(oneline "$question")"; dflt="$(oneline "$dflt")"
    [ "${#question}" -le 500 ] || die "refused: the question is longer than 500 characters" 3
    [ "${#dflt}" -le 200 ] || die "refused: the default is longer than 200 characters" 3
    if printf '%s\n%s' "$question" "$dflt" | cm_text_looks_secret; then die "refused: the question or default looks like it holds a credential" 3; fi
    id="ask-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    due=$((NOW + 10#$mins * 60))
    mkdir -p "$CM_HOME" 2>/dev/null || die "cannot create $CM_HOME" 1
    jq -nc --arg id "$id" --argjson at "$NOW" --argjson due "$due" --arg q "$question" --arg d "$dflt" \
      '{ev: "ask", id: $id, at: $at, due: $due, question: $q, default: $d}' >> "$FILE" || die "cannot write $FILE" 1
    printf 'owner-ask: recorded %s, due in %s min\n' "$id" "$((10#$mins))"
    text="[$id] $question Default if no answer in $((10#$mins)) min: $dflt"
    if page "$text"; then printf 'owner-ask: paged\n'; else die "recorded $id but the owner was NOT paged (owner.page_command unset or failed)" 1; fi
    ;;
  overdue)
    [ $# -eq 0 ] || die "usage: owner-ask.sh overdue" 2
    open_asks | jq -r --argjson now "$NOW" 'select(.due <= $now)
      | "apply default: \(.id): \(.default) (asked: \(.question); \((($now - .due) / 60 | floor)) min overdue)"'
    ;;
  list)
    [ $# -eq 0 ] || die "usage: owner-ask.sh list" 2
    open_asks | jq -r --argjson now "$NOW" '"\(.id)\tdue in \((((.due - $now) / 60) | floor)) min\t\(.question)\tdefault: \(.default)"'
    ;;
  close)
    [ $# -ge 1 ] && [ $# -le 2 ] || die "usage: owner-ask.sh close <id> [answer]" 2
    id="$1"; ans="$(oneline "${2:-}")"
    open_asks | jq -e --arg id "$id" 'select(.id == $id)' >/dev/null || die "no open ask $id" 2
    jq -nc --arg id "$id" --argjson at "$NOW" --arg a "$ans" '{ev: "close", id: $id, at: $at, answer: $a}' >> "$FILE" || die "cannot write $FILE" 1
    printf 'owner-ask: closed %s\n' "$id"
    ;;
  -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
  *) die "usage: owner-ask.sh add|overdue|list|close (see --help)" 2 ;;
esac
