#!/usr/bin/env bash
# owner-ask.sh: ask the owner without a menu: record the question with a safe default and a deadline, page once, carry on.
# When the deadline passes unanswered AND the owner was paged, the tick prints "apply default" and the concertmaster applies it.
# An ask the owner never received is never defaulted: it is printed as NOT PAGED, every tick, until someone deals with it.
#
#   scripts/owner-ask.sh add <question> --default <text> --deadline <minutes>   # record, then page
#   scripts/owner-ask.sh overdue                                                # NOT PAGED asks, and paged asks past their deadline
#   scripts/owner-ask.sh list                                                   # every open ask and whether the owner was paged
#   scripts/owner-ask.sh close <id> [answer]                                    # the owner answered, or the default was applied
#
# $CM_HOME/asks.jsonl is append-only, one JSON object per line: {ev:"ask", id, at, due, question, default}, then
# {ev:"paged", id, at} when the pager accepted it, or {ev:"unpaged", id, at, err} when it did not (err: the first 200 bytes of
# the pager's stderr), and {ev:"close", id, at, answer}. An ask is open until a close line names its id. It is "paged" only
# when a paged line exists: a crash between recording and paging therefore reads as NOT PAGED, never as "apply default".
# (scripts/asks.sh reads lane comments and keeps its own file, asks-seen.json; the two never share data.)
#
# Paging: config owner.page_command, or env CM_OWNER_PAGE_COMMAND. The ONE accepted shape is a single executable plus plain
# arguments, run without a shell (lib.sh cm_page_command_ok): `{text}` and `{to}` (owner.page_to) are substituted as whole
# arguments, so the question can never become command text, and no operator can occur in the command: `a; b`, `a || true`, a
# pipe, a redirect, a quote or a substitution is refused (exit 2, nothing recorded), because such a command can mask a pager
# failure. The executable must also be on owner.page_allow (a list of bare program names or absolute paths; the first word must
# equal an entry exactly; an empty or missing list refuses every pager). Authentication lives OUTSIDE the command (the pager tool's own login or environment): never put a token in it.
# With no command the ask is recorded as NOT PAGED and the exit is 1: the caller knows the owner was not told.
#
# The question, default and close answer are one line each (at most 500, 200 and 500 characters) and never credential-shaped.
# The deadline is a whole number of minutes, 1 to 10080. Clock: CM_NOW (epoch seconds) overrides now, for tests.
#
# Exit: 0 done; 1 recorded but NOT paged (no command, or it failed), or a write failed; 2 usage or a refused pager command; 3 refused text.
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
# append <json record>: a record that failed to encode arrives empty or not an object; it is refused and NOTHING is written
# (a blank line in the file, or an exit 0 after a failed encode, would hide that an ask was never recorded)
append() {
  printf '%s' "${1:-}" | jq -e 'type == "object" and (.ev | type) == "string"' >/dev/null 2>&1 || die "could not encode the record: nothing was written" 1
  printf '%s\n' "$1" >> "$FILE" || die "cannot write $FILE" 1
}

# open_asks: every open ask as one JSON line, with `paged` (true when a paged line names it) and `err` (the unpaged reason)
open_asks() {
  [ -s "$FILE" ] || return 0
  jq -c -s '. as $all | ([.[] | select(.ev == "close") | .id]) as $closed | ([.[] | select(.ev == "paged") | .id]) as $paged
      | .[] | select(.ev == "ask" and ((.id | IN($closed[])) | not)) | . as $a
      | . + {paged: (.id | IN($paged[])), err: ([$all[] | select(.ev == "unpaged" and .id == $a.id) | .err] | last // "")}' "$FILE" 2>/dev/null \
    || die "$FILE is not a JSON lines file" 1
}

# page <text>: runs the pager command with no shell. Prints nothing; sets PAGE_ERR to the first 200 bytes of its stderr.
PAGE_ERR=""
page() {
  local c="${CM_OWNER_PAGE_COMMAND-$(cm_cfg .owner.page_command)}" to w a out rc
  to="${CM_OWNER_PAGE_TO-$(cm_cfg .owner.page_to)}"
  if [ -z "$c" ]; then PAGE_ERR="no owner.page_command is configured"; return 1; fi
  shopt -u patsub_replacement 2>/dev/null || true   # bash 5.2: an & in the replacement must stay literal
  local argv=()
  set -f
  for w in $c; do a="${w//\{text\}/$1}"; a="${a//\{to\}/$to}"; argv+=("$a"); done
  set +f
  out="$(cm_timeout 30 "${argv[@]}" </dev/null 2>&1 >/dev/null)"; rc=$?
  PAGE_ERR="$(printf '%s' "$out" | head -c 200 | tr '\r\n\t' '   ' | tr -d '[:cntrl:]')"
  [ "$rc" = 0 ] && return 0
  [ -n "$PAGE_ERR" ] || PAGE_ERR="the pager exited $rc"
  return 1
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
    pc="${CM_OWNER_PAGE_COMMAND-$(cm_cfg .owner.page_command)}"
    if [ -n "$pc" ] && ! cm_page_command_shape_ok "$pc"; then
      die "refused: owner.page_command must be ONE executable plus plain arguments (no ; && || | < > quotes or substitutions); nothing was recorded" 2
    fi
    if [ -n "$pc" ] && ! cm_page_program_allowed "$pc"; then
      die "refused: the pager program is not on owner.page_allow (the list is empty, missing or does not name it); nothing was recorded" 2
    fi
    id="ask-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    due=$((NOW + 10#$mins * 60))
    mkdir -p "$CM_HOME" 2>/dev/null || die "cannot create $CM_HOME" 1
    append "$(jq -nc --arg id "$id" --argjson at "$NOW" --argjson due "$due" --arg q "$question" --arg d "$dflt" \
      '{ev: "ask", id: $id, at: $at, due: $due, question: $q, default: $d}')"
    printf 'owner-ask: recorded %s, due in %s min\n' "$id" "$((10#$mins))"
    text="[$id] $question Default if no answer in $((10#$mins)) min: $dflt"
    if page "$text"; then
      append "$(jq -nc --arg id "$id" --argjson at "$NOW" '{ev: "paged", id: $id, at: $at}')"
      printf 'owner-ask: paged\n'
    else
      append "$(jq -nc --arg id "$id" --argjson at "$NOW" --arg e "$PAGE_ERR" '{ev: "unpaged", id: $id, at: $at, err: $e}')"
      die "recorded $id but the owner was NOT paged ($PAGE_ERR); it will print as NOT PAGED, never as apply default" 1
    fi
    ;;
  overdue)
    [ $# -eq 0 ] || die "usage: owner-ask.sh overdue" 2
    open_asks | jq -r --argjson now "$NOW" '
      if .paged then select(.due <= $now)
        | "apply default: \(.id): \(.default) (asked: \(.question); \((($now - .due) / 60 | floor)) min overdue)"
      else "NOT PAGED: \(.id): the owner never received this question: \(.question)" + (if .err != "" then " (pager: \(.err))" else "" end) end'
    ;;
  list)
    [ $# -eq 0 ] || die "usage: owner-ask.sh list" 2
    open_asks | jq -r --argjson now "$NOW" '"\(.id)\t\(if .paged then "due in \((((.due - $now) / 60) | floor)) min" else "NOT PAGED" end)\t\(.question)\tdefault: \(.default)"'
    ;;
  close)
    [ $# -ge 1 ] && [ $# -le 2 ] || die "usage: owner-ask.sh close <id> [answer]" 2
    id="$1"; ans="$(oneline "${2:-}")"
    [ "${#ans}" -le 500 ] || die "refused: the answer is longer than 500 characters" 3
    if printf '%s' "$ans" | cm_text_looks_secret; then die "refused: the answer looks like it holds a credential" 3; fi
    open_asks | jq -e --arg id "$id" 'select(.id == $id)' >/dev/null || die "no open ask $id" 2
    append "$(jq -nc --arg id "$id" --argjson at "$NOW" --arg a "$ans" '{ev: "close", id: $id, at: $at, answer: $a}')"
    printf 'owner-ask: closed %s\n' "$id"
    ;;
  -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
  *) die "usage: owner-ask.sh add|overdue|list|close (see --help)" 2 ;;
esac
