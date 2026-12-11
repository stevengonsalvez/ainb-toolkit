#!/usr/bin/env bash
# review-prompt.sh <pr> <40-hex head> [--since <40-hex reviewed head>]: the input of ONE review round, built the same way
# every time (#247 D-T25). The reviewer prompt was assembled by hand; twice a caller file was left out, the reviewer answered
# "could not verify" and held, and each cost a round. It prints, in this order:
#   ## Brief              the reviewer brief of references/review-briefs.md (fresh reviewer, one comment per head, cap)
#   ## Pull request       repo, number, head, base, title, and the round (scripts/review-round.sh <repo> <pr>)
#   ## Threat model and acceptance list   the PR body (the author writes both there: review-briefs.md, author brief)
#   ## Previous verdict   the newest `Review verdict @...` comment from merge.in_session_review_authors, or "none (round 1)"
#   ## Changed files      every file the review must read in full: the whole PR (round 1) or the delta since --since
#   ## Diff               `gh pr diff` (round 1) or the compare of --since...head (rounds 2 and 3: the delta only)
# The head is checked against the PR's current head first: a moved head prints nothing and exits 1 (review the new head).
# A diff over CM_REVIEW_PROMPT_MAX_BYTES (default 400000) is cut and says so, never silently.
# Exit: 0 printed; 1 gh failed or the head moved; 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PR="${1:-}"; HEAD="${2:-}"; SINCE=""
[ "${3:-}" = --since ] && SINCE="${4:-}"
[[ "$PR" =~ ^[0-9]+$ && "$HEAD" =~ ^[0-9a-f]{40}$ ]] && { [ -z "${3:-}" ] || [[ "$SINCE" =~ ^[0-9a-f]{40}$ ]]; } \
  || { cm_warn "usage: review-prompt.sh <pr> <40-hex head> [--since <40-hex reviewed head>]"; exit 2; }
SLUG="$CM_ORG/$CM_REPO"; MAX="${CM_REVIEW_PROMPT_MAX_BYTES:-400000}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cm-review-prompt.XXXXXX")" || { cm_warn "review-prompt.sh: cannot create a temp dir"; exit 1; }
trap 'rm -rf -- "${TMP:?}"' EXIT
gh pr view "$PR" -R "$SLUG" --json headRefOid,baseRefName,title,body,comments > "$TMP/pr.json" 2>/dev/null \
  && jq -e '.headRefOid | type == "string"' "$TMP/pr.json" >/dev/null 2>&1 || { cm_warn "review-prompt.sh: gh pr view $PR failed"; exit 1; }
cur="$(jq -r .headRefOid "$TMP/pr.json")"
[ "$cur" = "$HEAD" ] || { cm_warn "review-prompt.sh: head moved to $cur: review that head"; exit 1; }
AUTHORS="$(cm_cfg_json '.merge.in_session_review_authors | arrays' '[]')"

echo "## Brief"
awk 'index($0, "## Reviewer brief") == 1 {on=1; next} on && /^```/ {f++; if (f == 2) exit; next} on && f == 1' "$HERE/../references/review-briefs.md"
echo
echo "## Pull request"
rounds="$("$HERE/review-round.sh" "$CM_REPO" "$PR" 2>/dev/null | head -n 1)"
printf '%s#%s, head %s, base %s: %s\nrounds so far: %s\n' "$SLUG" "$PR" "$HEAD" "$(jq -r '.baseRefName // ""' "$TMP/pr.json")" \
  "$(jq -r '.title // "" | gsub("[\r\n]"; " ")' "$TMP/pr.json")" "${rounds:-unknown}"
echo
echo "## Threat model and acceptance list"
jq -r '.body // "" | if . == "" then "(the PR body is empty: ask the author for the threat model and the acceptance list)" else . end' "$TMP/pr.json"
echo
echo "## Previous verdict"
jq -r --argjson who "$AUTHORS" '($who | map(ascii_downcase)) as $w
  | [.comments[] | select(((.author.login // "") | ascii_downcase) as $l | $w | index($l)) | .body | select(startswith("Review verdict @"))]
  | last // "none (round 1)"' "$TMP/pr.json"
echo
if [ -z "$SINCE" ]; then
  gh pr diff "$PR" -R "$SLUG" --name-only > "$TMP/files" 2>/dev/null && gh pr diff "$PR" -R "$SLUG" > "$TMP/diff" 2>/dev/null \
    || { cm_warn "review-prompt.sh: gh pr diff $PR failed"; exit 1; }
  label="the whole pull request (round 1)"
else
  gh api "repos/$SLUG/compare/$SINCE...$HEAD" > "$TMP/cmp.json" 2>/dev/null && jq -e '.files | type == "array"' "$TMP/cmp.json" >/dev/null 2>&1 \
    || { cm_warn "review-prompt.sh: gh compare $SINCE...$HEAD failed"; exit 1; }
  jq -r '.files[].filename' "$TMP/cmp.json" > "$TMP/files"
  jq -r '.files[] | "diff --git a/\(.filename) b/\(.filename)\n\(.patch // "(no patch: binary or too large, read the file)")"' "$TMP/cmp.json" > "$TMP/diff"
  label="the delta since ${SINCE:0:12} (rounds 2 and 3 read only this)"
fi
echo "## Changed files ($label): read each in full, and its callers"
sed 's/^/- /' "$TMP/files"
echo
echo "## Diff"
size="$(wc -c < "$TMP/diff" | tr -d ' ')"
if [ "$size" -gt "$MAX" ]; then head -c "$MAX" "$TMP/diff"; printf '\n(diff cut at %s of %s bytes: read the remaining files in full)\n' "$MAX" "$size"
else cat "$TMP/diff"; fi
exit 0
