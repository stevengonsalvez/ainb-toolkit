#!/usr/bin/env bash
# review-verdict.sh <pr> <head sha>: the two-review gate for the PR's current head. This file is the
# single source of the verdict grammar; docs point here.
# 1. Opus review: the newest comment from a login in cfg.merge.in_session_review_authors whose first line is
#    "Review verdict @<sha>: <severity>" for this head (posted after /code-review; findings may
#    follow). Any 7+ hex prefix of the head and any case count, so a newer blocker is never missed;
#    only CLEAN or MINOR with at least 12 hex passes.
# 2. Codex review: comments from a login in cfg.merge.in_session_review_authors whose whole body is
#    "in-session review: <tool> <APPROVED|CHANGES_REQUESTED> at <sha>" for this head (APPROVED needs
#    the full 40-character sha). When any /codex:review line exists for the head, the newest one
#    decides. With none, /review APPROVED counts only beside a comment from the same authors that
#    starts "Codex review unavailable @<sha12>:" (codex out of quota: the single Opus review stands in).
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
#    its id (the number after "#issuecomment-" in its url, the id the post printed) is in an entry of the merging
#    lane's journal (review.journal_lane, default pr-sweeper) that starts "review #<pr> <head sha12> ", in a
#    findings=<id>, line=<id> or unavailable=<id> field. No such entry: nothing counts, the verdict is
#    "NONE codex=NONE" and a "hint: " line on stderr says so.
# Exit 0 only for CLEAN or MINOR with codex APPROVED or DEGRADED; the repo must be in scope.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PR="${1:-}"; WANT="${2:-}"
[[ "$PR" =~ ^[0-9]+$ && "$WANT" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: review-verdict.sh <pr> <40-hex head sha>" >&2; exit 2; }
[ "$CM_CFG_BROKEN" -eq 0 ] || { echo "NONE codex=NONE config-unreadable"; exit 1; }
if cm_repo_excluded "$CM_REPO"; then echo "NONE codex=NONE repo-out-of-scope=$CM_REPO"; exit 1; fi
SLUG="$CM_ORG/$CM_REPO"
AUTHORS="$(cm_cfg_json '.merge.in_session_review_authors | arrays' '[]')"
JLANE="$(cm_cfg .review.journal_lane pr-sweeper)"
# the journal is data: only the numbers of the id fields of this PR's entries at this head are taken
IDS="$("$HERE/lane-journal.sh" tail "$JLANE" 500 2>/dev/null | grep -F -- " review #$PR ${WANT:0:12} " \
  | grep -oE '(^| )(findings|line|unavailable)=[0-9]+' | sed 's/.*=//' | jq -R 'tonumber' | jq -sc 'unique')" || IDS='[]'
[ -n "$IDS" ] || IDS='[]'
VIEW="$(gh pr view "$PR" -R "$SLUG" --json headRefOid,comments)" || { echo "NONE codex=NONE gh-failed"; exit 1; }
RAW="$(jq -r --argjson authors "$AUTHORS" --argjson ids "$IDS" '
  .headRefOid as $head | ($head[0:12]) as $h
  | ($authors | map(ascii_downcase)) as $who
  | [.comments[] | select(((.author.login // "") | ascii_downcase) as $l | $who | index($l))
      | select(((.url // "") | capture("#issuecomment-(?<n>[0-9]+)$")? | .n | tonumber) as $n | $ids | index($n))] as $fleet
  | ([$fleet[] | .body | capture("^Review verdict @(?<s>[0-9a-fA-F]{7,40}): *(?<v>[A-Za-z]+)")?
      | select(.s as $s | $head | startswith($s | ascii_downcase))] | last) as $ov
  | (if $ov == null then "NONE"
     else ($ov.v | ascii_upcase) as $v
       | if ($v | IN("CLEAN", "MINOR")) and ($ov.s | length) < 12 then "SHORT-SHA" else $v end end) as $opus
  | [$fleet[] | .body | capture("\\Ain-session review: (?<tool>/codex:review|/review) (?<v>APPROVED|CHANGES_REQUESTED) at (?<s>[0-9a-f]{7,40})\\s*\\z")?
      | select(.s as $s | if .v == "APPROVED" then $s == $head else ($head | startswith($s)) end)] as $ins
  | ([$ins[] | select(.tool == "/codex:review")] | last) as $cx
  | ([$ins[] | select(.tool == "/review")] | last) as $rv
  | ([$fleet[] | .body | select(test("^Codex review unavailable @" + $h + ":"))] | length > 0) as $noted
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
[ "$IDS" != '[]' ] || echo "hint: no review ids journaled for #$PR at ${WANT:0:12} in the $JLANE journal, so no comment counts (scripts/lane-journal.sh append $JLANE \"review #$PR ${WANT:0:12} findings=<id> line=<id>\")" >&2
case "${OUT%% head=*}" in
  "CLEAN codex=APPROVED"|"MINOR codex=APPROVED"|"CLEAN codex=DEGRADED"|"MINOR codex=DEGRADED") exit 0 ;;
  *) exit 1 ;;
esac
