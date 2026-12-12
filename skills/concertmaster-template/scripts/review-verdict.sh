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
# (a moved head adds a "head-moved: ..." line after it; journal rows that mention this PR and head but are not an exact
# entry add one "WARNING: ..." line after it, which never changes the verdict). Canonical Opus words: CLEAN or MINOR,
# no synonyms. When the newest Opus line for the head uses a near miss (APPROVE, APPROVED, LGTM, OK, PASS,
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
#    keep_lines default) names it. Only an EXACT row is an entry, byte for byte after the journal timestamp:
#      review #<pr> <head sha12> findings=<id> line=<id>[ unavailable=<id>]
#    in that order, single spaces, each id a plain decimal number with no leading zero. The newest exact row for this
#    PR at this head decides; a row in any other form (a tab, an NBSP, a typo, upper case, a short sha, fields out of
#    order, a status line) is not an entry and is ignored. So a typo means "no entry" (nothing counts, fail closed),
#    and an older exact row for the same head still decides after a mistyped newer one: the lane journals one entry
#    per head, in the exact text (references/lanes.md § Review of record step 5). A row that mentions this PR and
#    the head's first 7 hex but is not exact adds one "WARNING: ..." line after the verdict (and after the
#    head-moved line, or the gh-failed verdict, on those paths); it never voids and never decides. A NUL byte in a
#    row makes it not exact (it is read as a control byte, never dropped). Each id counts only for its own role: findings= only as the "Review verdict" line, line= only
#    as the machine line, unavailable= only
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
# the journal is data: the newest exact entry for this PR at this head; nothing else in it counts
JHINT=""; F='[]'; LI='[]'; U='[]'
# a NUL byte becomes \001 before the capture (bash would drop it and join the row into an exact one), so such a row is
# never exact and is warned like any damaged row
if ! JRAW="$("$HERE/lane-journal.sh" tail "$JLANE" 500 2>/dev/null | LC_ALL=C tr '\000' '\001')"; then
  JHINT="the $JLANE journal could not be read"
else
  # only an EXACT row is an entry: "<ts> review #<pr> <sha12> findings=<id> line=<id>[ unavailable=<id>]", byte for byte.
  # The newest such row decides; a row in any other form is not an entry and is ignored (no row: nothing counts).
  TS='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'
  canon="^$TS review #$PRN $H12 findings=([1-9][0-9]*) line=([1-9][0-9]*)( unavailable=([1-9][0-9]*))?\$"
  ENTRY="$(LC_ALL=C grep -E -- "$canon" <<<"$JRAW" | tail -n 1 || true)"
  # rows that mention this PR (#<n>, any leading zeros) and the head's first 7 hex but are not exact: never an entry, never
  # a decision, but reported, so a damaged real entry is seen by the merging lane
  NONC="$(LC_ALL=C grep -iE -- "#0*$PRN([^0-9]|\$)" <<<"$JRAW" | LC_ALL=C grep -iF -- "${WANT:0:7}" | LC_ALL=C grep -vE -- "$canon" || true)"
  # the pattern is plain ASCII, so an NBSP or any other byte where a space belongs never matches
  if [[ -n "$ENTRY" && "$ENTRY" =~ $canon ]]; then
    # ids compared as strings: no precision is lost on a build whose numbers are doubles
    F="[\"${BASH_REMATCH[1]}\"]"; LI="[\"${BASH_REMATCH[2]}\"]"; U="[${BASH_REMATCH[4]:+\"${BASH_REMATCH[4]}\"}]"
  else
    JHINT="no exact review entry for #$PRN at $H12 in the $JLANE journal (only \"review #$PRN $H12 findings=<id> line=<id> [unavailable=<id>]\", in that order, single spaces, counts; a row in any other form is ignored)"
  fi
fi
# warn_nonc: the one WARNING line, printable bytes only, the newest row cut at 120 bytes; on every path after the verdict
warn_nonc() {
  [ -n "${NONC:-}" ] || return 0
  printf '%s\n' "WARNING: $(grep -c '' <<<"$NONC") journal row(s) mention #$PRN at ${WANT:0:7} but are not an exact review entry, so they are ignored (newest: $(tail -n 1 <<<"$NONC" | LC_ALL=C tr -c '[:print:]\n' '?' | cut -c1-120))"
}
VIEW="$(gh pr view "$PR" -R "$SLUG" --json headRefOid,comments)" || { echo "NONE codex=NONE gh-failed"; warn_nonc; exit 1; }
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
case "$OUT" in *" head=$WANT") ;; *) echo "head-moved: expected $WANT"; warn_nonc; exit 1 ;; esac
warn_nonc
[ -z "$HINT" ] || echo "$HINT" >&2
[ -z "$JHINT" ] || echo "hint: $JHINT, so no comment counts (scripts/lane-journal.sh append $JLANE \"review #$PRN $H12 findings=<id> line=<id> [unavailable=<id>]\")" >&2
case "${OUT%% head=*}" in
  "CLEAN codex=APPROVED"|"MINOR codex=APPROVED"|"CLEAN codex=DEGRADED"|"MINOR codex=DEGRADED") exit 0 ;;
  *) exit 1 ;;
esac
