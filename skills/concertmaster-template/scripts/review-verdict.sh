#!/usr/bin/env bash
# review-verdict.sh <pr> <head sha>: the two-review gate for the PR's current head. This file is the
# single source of the verdict grammar; docs point here.
# 1. Opus review: the newest comment from a login in cfg.merge.in_session_review_authors whose first line is
#    "Review verdict @<sha>: <severity>" for this head (posted after /code-review; findings may
#    follow). Any 7+ hex prefix of the head and any case count, so a newer blocker is never missed;
#    only CLEAN or MINOR with at least 12 hex passes.
# 2. Codex review: the ONE comment the journal entry's line= names (rule 3), whose whole body is
#    "in-session review: <tool> <APPROVED|CHANGES_REQUESTED> at <sha>" for this head (APPROVED needs
#    the full 40-character sha). A /codex:review line decides; a /review APPROVED line counts only beside the
#    note the entry's unavailable= names, a comment starting "Codex review unavailable @<sha12>:" (codex out
#    of quota: the single Opus review stands in). A machine line the entry does not name never counts, a
#    CHANGES_REQUESTED included: the merging lane journals the line it decided on.
# Prints "<opus severity> codex=<APPROVED|DEGRADED|CHANGES_REQUESTED|UNNOTED|NONE> head=<sha>".
# That first line is the verdict and the contract: callers parse it and the exit code, nothing else
# (a moved head adds a "head-moved: ..." line after it). Canonical Opus words: CLEAN or MINOR, no
# synonyms. When the newest Opus line for the head uses a near miss (APPROVE, APPROVED, LGTM, OK, PASS,
# PASSED, GOOD, SHIP, any case) it stays a failure and a "hint: ..." line on STDERR says to repost it
# with CLEAN or MINOR. The hint is printed only then (never for CLEAN or MINOR, or when the expected
# head moved), never changes stdout or the exit code, is always exactly one line starting "hint: ", and
# is worded so it can not be read as a verdict line. pr-evidence.sh runs this script for the pinned head
# itself and is NOT_READY (review=<first line>) unless it exits 0 with a passing first line.
# <head sha> is required (40 hex): the sha pr-evidence.sh --json reported, which the merge then pins
# with --match-head-commit. A different current head fails (head-moved). Order: pr-evidence.sh --json,
# then this script with its head, then the merge command with that same head.
# The codex job or thread id, when known, goes in the findings comment, never in the verdict line.
# 3. Only journaled comments count (#247): the author lanes post from the same login, so a comment counts only when
#    the merging lane's journal (review.journal_lane, default pr-sweeper; the last 500 entries, the journal's own
#    keep_lines default) names it. The entry is the NEWEST row for this PR at this head, found by what makes it
#    one: it holds the word "review" and the head's first 7 hex (any case, anywhere, whatever separates them), and
#    the first number after a "#" in it is this PR (leading zeros allowed) or there is none. That row must read
#    exactly, byte for byte after the journal timestamp,
#      review #<pr> <head sha12> findings=<id> line=<id>[ unavailable=<id>]
#    in that order, single spaces, each id a plain decimal number with no leading zero; any other form (a tab, an
#    NBSP, punctuation, a double space, a short sha, upper case, fields out of order) is malformed and voids the
#    decision: nothing counts, an older row included. A row for another PR, or for a head with other first 7 hex,
#    is not this one; another head that shares the first 7 hex reads as malformed here (NOT_READY, never ready).
#    Each id counts only
#    for its own role: findings= only as the "Review verdict" line, line= only as the machine line, unavailable= only
#    as the "Codex review unavailable" note. The id is the number after "#issuecomment-" in the comment's url (the id
#    cm-post.sh prints). A comment edited after it was posted never counts (the author lanes share the login and could
#    edit it), and a journaled comment that is gone counts as missing. No valid entry: nothing counts, the verdict is
#    "NONE codex=NONE" and a "hint: " line on stderr says why.
#    Trust limit: any process running as the same OS user can append to the journal; the rule holds against lanes that
#    follow the briefs, not against a hostile process on the host (references/lanes.md § Review of record step 5).
# Exit 0 only for CLEAN or MINOR with codex APPROVED or DEGRADED; the repo must be in scope.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PR="${1:-}"; WANT="${2:-}"
[[ "$PR" =~ ^[0-9]{1,10}$ && "$WANT" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: review-verdict.sh <pr> <40-hex head sha>" >&2; exit 2; }
[ "$CM_CFG_BROKEN" -eq 0 ] || { echo "NONE codex=NONE config-unreadable"; exit 1; }
if cm_repo_excluded "$CM_REPO"; then echo "NONE codex=NONE repo-out-of-scope=$CM_REPO"; exit 1; fi
SLUG="$CM_ORG/$CM_REPO"
AUTHORS="$(cm_cfg_json '.merge.in_session_review_authors | arrays' '[]')"
JLANE="$(cm_cfg .review.journal_lane pr-sweeper)"
PRN=$((10#$PR)); H12="${WANT:0:12}"
# the journal is data: the newest entry for this PR at this head, read field by field; anything else in it voids it
JHINT=""; F='[]'; LI='[]'; U='[]'
if ! JRAW="$("$HERE/lane-journal.sh" tail "$JLANE" 500 2>/dev/null)"; then
  JHINT="the $JLANE journal could not be read"
else
  # the newest row for this PR at this head decides, found by what makes it this head's, not by its grammar: a row that
  # holds the word "review" and the head's first 7 hex (any case, anywhere, any separators) and whose first PR number
  # (the first digits after a "#") is this PR, or that names no number. It must then read exactly
  # "<ts> review #<pr> <sha12> findings=<id> line=<id>[ unavailable=<id>]", byte for byte (C locale), or it is malformed
  # and nothing counts. Another head sharing the first 7 hex also reads as malformed: NOT_READY, never ready.
  TS='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'; H7="${WANT:0:7}"
  ENTRY=""
  while IFS= read -r row; do
    n="$(LC_ALL=C sed -nE 's/^[^#]*#[^0-9]*([0-9]+).*$/\1/p' <<<"$row")"
    if [ -z "$n" ] || [ "$((10#${n:0:18}))" = "$PRN" ]; then ENTRY="$row"; fi
  done < <(LC_ALL=C grep -iE "(^|[^a-z])review([^a-z]|\$)" <<<"$JRAW" | LC_ALL=C grep -iF -- "$H7" || true)
  if [ -z "$ENTRY" ]; then
    JHINT="no review entry for #$PRN at $H12 in the $JLANE journal"
  else
    f=""; l=""; u=""; ok=1; set -f; rest=""
    canon="^$TS review #$PRN $H12( findings=[1-9][0-9]* line=[1-9][0-9]*( unavailable=[1-9][0-9]*)?)\$"
    # the pattern is plain ASCII, so an NBSP or any other byte where a space belongs never matches
    if [[ "$ENTRY" =~ $canon ]]; then rest="${BASH_REMATCH[1]}"; else ok=0; fi
    for t in $rest; do
      case "$t" in
        findings=*) v="${t#*=}"; if [[ "$v" =~ ^[1-9][0-9]*$ ]] && [ -z "$f" ]; then f="$v"; else ok=0; fi ;;
        line=*) v="${t#*=}"; if [[ "$v" =~ ^[1-9][0-9]*$ ]] && [ -z "$l" ]; then l="$v"; else ok=0; fi ;;
        unavailable=*) v="${t#*=}"; if [[ "$v" =~ ^[1-9][0-9]*$ ]] && [ -z "$u" ]; then u="$v"; else ok=0; fi ;;
        *) ok=0 ;;
      esac
    done; set +f
    [ -n "$f" ] && [ -n "$l" ] || ok=0   # an entry names both the verdict and the machine line
    # ids compared as strings: no precision is lost on a build whose numbers are doubles
    if [ "$ok" = 1 ]; then F="[\"${f}\"]"; LI="[\"${l}\"]"; U="[${u:+\"$u\"}]"
    else JHINT="the journal entry for #$PRN at $H12 is malformed (only \"review #$PRN $H12 findings=<id> line=<id> [unavailable=<id>]\", in that order, single spaces)"; fi
  fi
fi
VIEW="$(gh pr view "$PR" -R "$SLUG" --json headRefOid,comments)" || { echo "NONE codex=NONE gh-failed"; exit 1; }
RAW="$(jq -r --argjson authors "$AUTHORS" --argjson fids "$F" --argjson lids "$LI" --argjson uids "$U" '
  .headRefOid as $head | ($head[0:12]) as $h
  | ($authors | map(ascii_downcase)) as $who
  # a fleet comment with its journal id; an edited one never counts
  | [.comments[] | select(((.author.login // "") | ascii_downcase) as $l | $who | index($l))
      # never edited: the key must be there and false (a missing key, null or a string fails closed)
      | select(.includesCreatedEdit == false)
      # the whole url is an issue comment of a PR on any GitHub host; a query, a fragment or a newline after the id fails
      | . + {cid: ((.url // "") | capture("\\Ahttps://[^/?#\\s]+/[^?#\\s]+#issuecomment-(?<n>[1-9][0-9]*)\\z")? | .n)}
      | select(.cid != null)] as $all
  | [$all[] | select(.cid as $n | $fids | index($n))] as $fv
  | [$all[] | select(.cid as $n | $lids | index($n))] as $lv
  | [$all[] | select(.cid as $n | $uids | index($n))] as $uv
  | ([$fv[] | .body | capture("^Review verdict @(?<s>[0-9a-fA-F]{7,40}): *(?<v>[A-Za-z]+)")?
      | select(.s as $s | $head | startswith($s | ascii_downcase))] | last) as $ov
  | (if $ov == null then "NONE"
     else ($ov.v | ascii_upcase) as $v
       | if ($v | IN("CLEAN", "MINOR")) and ($ov.s | length) < 12 then "SHORT-SHA" else $v end end) as $opus
  | [$lv[] | .body | capture("\\Ain-session review: (?<tool>/codex:review|/review) (?<v>APPROVED|CHANGES_REQUESTED) at (?<s>[0-9a-f]{7,40})\\s*\\z")?
      | select(.s as $s | if .v == "APPROVED" then $s == $head else ($head | startswith($s)) end)] as $ins
  | ([$ins[] | select(.tool == "/codex:review")] | last) as $cx
  | ([$ins[] | select(.tool == "/review")] | last) as $rv
  | ([$uv[] | .body | select(test("^Codex review unavailable @" + $h + ":"))] | length > 0) as $noted
  | (if $cx != null then (if $cx.v == "APPROVED" then "APPROVED" else "CHANGES_REQUESTED" end)
     elif $rv == null then "NONE"
     elif $rv.v != "APPROVED" then "CHANGES_REQUESTED"
     elif $noted then "DEGRADED"
     else "UNNOTED" end) as $codex
  | (if $ov != null and (($ov.v | ascii_upcase) | IN("APPROVE", "APPROVED", "LGTM", "OK", "PASS", "PASSED", "GOOD", "SHIP"))
     then "\nhint: the Opus line for this head used a non-canonical word (\($ov.v | ascii_upcase)); repost it with the word CLEAN (no findings) or MINOR (nits only)."
     else "" end) as $hint
  | "\($opus) codex=\($codex) head=\($head)\($hint)"' <<<"$VIEW" 2>/dev/null || true)"
# The verdict is the first line on stdout (callers parse it). A hint, when there is one, goes to stderr:
# exactly one line, and only if it starts "hint: " (a second JSON document from gh adds lines of its own,
# which are never passed on).
OUT="${RAW%%$'\n'*}"; HINT=""
case "$RAW" in *$'\n'*) HINT="${RAW#*$'\n'}"; HINT="${HINT%%$'\n'*}" ;; esac
case "$HINT" in "hint: "*) ;; *) HINT="" ;; esac
echo "${OUT:-NONE codex=NONE parse-failed}"
case "$OUT" in *" head=$WANT") ;; *) echo "head-moved: expected $WANT"; exit 1 ;; esac
[ -z "$HINT" ] || echo "$HINT" >&2
[ -z "$JHINT" ] || echo "hint: $JHINT, so no comment counts (scripts/lane-journal.sh append $JLANE \"review #$PRN $H12 findings=<id> line=<id> [unavailable=<id>]\")" >&2
case "${OUT%% head=*}" in
  "CLEAN codex=APPROVED"|"MINOR codex=APPROVED"|"CLEAN codex=DEGRADED"|"MINOR codex=DEGRADED") exit 0 ;;
  *) exit 1 ;;
esac
