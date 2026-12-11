#!/usr/bin/env bash
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# review-of-record.sh (test): the owner rule of #247 T3 stays in the text. ONE review of record per head, run by the
# merging lane (pr-sweeper) with two model families and every finding in one comment; an author (worker, lead,
# dev-sweeper) runs gates and evidence only and never a review of its own. One cap key (review.max_rounds). A text lint
# over the skill's own files, so an edit cannot bring the author-side review back. No network, no git.
#
#   scripts/test/review-of-record.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SK="$HERE/../.."
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
sect() { awk -v h="$2" 'index($0, "## " h) == 1 {on=1; next} /^## / {on=0} on' "$1"; }
# range <file> <a> <b>: from "## <a>" to "## <b>" (the briefs hold "## " lines inside their fences, so sect would stop early)
range() { awk -v a="$2" -v b="$3" 'index($0, "## " a) == 1 {on=1; next} index($0, "## " b) == 1 {on=0} on' "$1"; }

LANES="$SK/references/lanes.md"; SKILLMD="$SK/SKILL.md"; DEVFLOW="$SK/companions/dev-flow.md"
BRIEFS="$SK/references/review-briefs.md"; CFG="$SK/config.example.yaml"
for f in "$LANES" "$SKILLMD" "$DEVFLOW" "$BRIEFS" "$CFG"; do [ -r "$f" ] || { echo "cannot read $f" >&2; exit 1; }; done

# An author-side review instruction: the author runs /review or /codex:review, or re-runs "the in-session review".
AUTHOR_REVIEW='(run|re-run|runs) (the in-session|an in-session|/codex:review|/review)|in-session review before every|review: before any `cm:merge-ready`|before cm:merge-ready run the in-session|in-session review applies'
no_author_review() { # <label> <text>
  [ -n "$2" ] || { fail "$1" "section not found or empty"; return; }
  local hit; hit="$(grep -inE -- "$AUTHOR_REVIEW" <<<"$2" || true)"
  [ -z "$hit" ] && pass "$1" || fail "$1" "$hit"
}
has() { # <label> <fixed text> <text>
  [ -n "$3" ] || { fail "$1" "section not found or empty"; return; }
  grep -qF -- "$2" <<<"$3" && pass "$1" || fail "$1" "missing: $2"
}

FOOTER="$(range "$LANES" 'Common footer' 'Lead charter')"
CHARTER="$(range "$LANES" 'Lead charter' 'pr-sweeper')"  # charter, standing lead footer and standing lane rules
WORKER="$(sect "$LANES" 'single-task worker')"
SWEEPER="$(sect "$LANES" 'pr-sweeper')"
ROR="$(sect "$LANES" 'Review of record')"

no_author_review "common footer: the author runs no review of its own" "$FOOTER"
no_author_review "lead charter: a lead runs no review of its own" "$CHARTER"
no_author_review "single-task worker brief: no review of its own" "$WORKER"
no_author_review "dev-flow companion: no review of its own" "$(cat "$DEVFLOW")"
has "common footer: the author posts the local gates line" 'Local gates @<sha12>: PASS' "$FOOTER"
has "single-task worker brief: the author posts the local gates line" 'Local gates @<sha12>: PASS' "$WORKER"
has "lead charter and standing lane rules: gates and evidence only" 'Gates and evidence only' "$CHARTER"

has "lanes.md has the Review of record section" 'ONE review of record per head' "$ROR"
has "Review of record: every finding in one comment per head" 'ONE findings comment per head' "$ROR"
has "Review of record: a fresh reviewer per round" 'FRESH reviewer' "$ROR"
has "Review of record: a ruling when the two families disagree" 'ruling: <finding>' "$ROR"
has "Review of record: a finding in the diff is never deferred" 'A finding inside the diff is fixed' "$ROR"
has "pr-sweeper brief: it runs the review of record" 'you run the review of record' "$SWEEPER"
! grep -qF '## In-session review' "$LANES" && pass "lanes.md: no In-session review section left" || fail "old section" "still present"

has "review-briefs: the author defers only code outside the diff" 'only for code outside the diff' "$(range "$BRIEFS" 'Author brief' 'NO-SUCH-HEADING')"
has "review-briefs: a fresh reviewer per round" 'FRESH reviewer' "$(range "$BRIEFS" 'Reviewer brief' 'Author brief')"
has "SKILL.md merge gate names the review of record" 'Review of record at that head' "$(sect "$SKILLMD" 'Merge gate')"

# One cap key.
! grep -qE '^[[:space:]]+review_round_cap:' "$CFG" && pass "config: no merge.review_round_cap (one cap key, review.max_rounds)" || fail "cap key" "merge.review_round_cap still in config.example.yaml"
! grep -qF 'merge.review_round_cap' "$SKILLMD" "$LANES" && pass "SKILL.md and lanes.md: no merge.review_round_cap" || fail "cap key docs" "$(grep -nF 'merge.review_round_cap' "$SKILLMD" "$LANES")"
grep -qE '^\| `\{\{review_round_cap\}\}` \| `review\.max_rounds` \|' "$LANES" && pass "placeholder {{review_round_cap}} reads review.max_rounds" || fail "placeholder" "not mapped to review.max_rounds"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
