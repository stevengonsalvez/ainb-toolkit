#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# review-of-record.sh (test): the owner rule of #247 T3 stays in the text. ONE review of record per head, run by the
# merging lane (pr-sweeper) with two model families and every finding in one comment; an author (worker, lead, sweeper,
# dev-flow) runs gates and evidence only and never a review of its own. One cap key (review.max_rounds). A text lint over the
# skill's own files, so an edit cannot bring the author-side review back. It also proves itself: each of a list of
# contradicting edits, applied to a scratch copy, must make the lint fail. No network, no git.
#
#   scripts/test/review-of-record.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SK="$(cd "$HERE/../.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-ror.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then echo "temp dir missing" >&2; exit 1; fi
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
sect() { awk -v h="$2" 'index($0, "## " h) == 1 {on=1; next} /^## / {on=0} on' "$1"; }
# range <file> <a> <b>: from "## <a>" to "## <b>" (a brief holds "## " lines inside its fence, so sect would stop early)
range() { awk -v a="$2" -v b="$3" 'index($0, "## " a) == 1 {on=1; next} index($0, "## " b) == 1 {on=0} on' "$1"; }

# An author-side review instruction: a verb that runs a review tool (the tool bare, in backticks or in quotes), or the old
# in-session wording. Case is ignored.
Q='[`"'"'"']?'
TOOL="$Q/(codex:)?review([^a-z]|\$)"
AUTHOR_REVIEW="(run|re-run|runs|invoke|invokes|use|uses|call|calls|execute|executes)( the| a)?( [a-z]+)? $TOOL|in-session review (before|applies)|re-run the in-session"
# Phrases that hand the review of record to an author, anywhere.
AUTHOR_OWNS='(author|worker|lead|author lane)s? (runs|run|posts|post) the review of record'

# lint <skill dir>: prints one line per broken rule, nothing when the text holds the rule
lint() {
  local d="$1" L="$1/references/lanes.md" B="$1/references/review-briefs.md" K="$1/SKILL.md" C="$1/config.example.yaml"
  local name text hit need ror
  while IFS='|' read -r name text; do
    [ -n "$text" ] || { echo "$name: section not found or empty"; continue; }
    hit="$(grep -ioE -- "$AUTHOR_REVIEW" <<<"$text" | head -2 | tr '\n' ' ')"
    [ -z "$hit" ] || echo "$name: author-side review: $hit"
  done < <(
    printf '%s|%s\n' "common footer" "$(range "$L" 'Common footer' 'Lead charter' | tr '\n|' '  ')"
    printf '%s|%s\n' "lead charter and lane rules" "$(range "$L" 'Lead charter' 'pr-sweeper' | tr '\n|' '  ')"
    for h in dev-sweeper ops-sweeper research-sweeper release-tester 'epic:' 'single-task worker' 'deploy worker' 'Screenshot gate' 'Evidence standard'; do
      printf '%s|%s\n' "lanes.md $h" "$(sect "$L" "$h" | tr '\n|' '  ')"; done
    printf '%s|%s\n' "review-briefs author brief" "$(range "$B" 'Author brief' 'NO-SUCH-HEADING' | tr '\n|' '  ')"
    printf '%s|%s\n' "dev-flow companion" "$(tr '\n|' '  ' < "$d/companions/dev-flow.md")"
    printf '%s|%s\n' "SKILL.md" "$(tr '\n|' '  ' < "$K")"
  )
  hit="$(grep -inE -- "$AUTHOR_OWNS" "$L" "$B" "$K" "$d/companions/dev-flow.md" | head -2)"
  [ -z "$hit" ] || echo "the review of record handed to an author: $hit"
  grep -qF 'Local gates @<sha12>: PASS' <<<"$(range "$L" 'Common footer' 'Lead charter')" || echo "common footer lacks the gates line"
  grep -qF 'Local gates @<sha12>: PASS' <<<"$(sect "$L" 'single-task worker')" || echo "single-task worker brief lacks the gates line"
  grep -qF 'Gates and evidence only' <<<"$(range "$L" 'Lead charter' 'pr-sweeper')" || echo "lead charter lacks: Gates and evidence only"
  ror="$(sect "$L" 'Review of record')"
  for need in 'ONE review of record per head' 'ONE findings comment per head' 'FRESH reviewer' 'ruling: <finding>' \
              'A finding inside the diff is fixed' 'never accepts a verdict or machine line it did not' 'Local gates @<sha12>: PASS` comment at that head'; do
    grep -qF -- "$need" <<<"$ror" || echo "Review of record lacks: $need"
  done
  grep -qF 'you run the review of record' <<<"$(sect "$L" 'pr-sweeper')" || echo "pr-sweeper brief lacks: you run the review of record"
  ! grep -qF '## In-session review' "$L" || echo "lanes.md still has an In-session review section"
  grep -qF 'only for code outside the diff' <<<"$(range "$B" 'Author brief' 'NO-SUCH-HEADING')" || echo "author brief lacks: only for code outside the diff"
  grep -qF 'FRESH reviewer' <<<"$(range "$B" 'Reviewer brief' 'Author brief')" || echo "reviewer brief lacks: FRESH reviewer"
  grep -qF 'the merging lane (pr-sweeper) records it' "$B" || echo "review-briefs: the merging lane does not own the round record"
  grep -qF 'Review of record at that head' <<<"$(sect "$K" 'Merge gate')" || echo "SKILL.md merge gate lacks: Review of record at that head"
  ! grep -qE '^[[:space:]]+review_round_cap:' "$C" || echo "config: merge.review_round_cap still there"
  ! grep -qF 'merge.review_round_cap' "$K" "$L" || echo "SKILL.md or lanes.md still names merge.review_round_cap"
  grep -qE '^\| `\{\{review_round_cap\}\}` \| `review\.max_rounds` \|' "$L" || echo "placeholder {{review_round_cap}} does not read review.max_rounds"
}

OUT="$(lint "$SK")"
[ -z "$OUT" ] && pass "the skill text holds the review-of-record rule" || fail "lint on the skill" "$OUT"

# The lint must fail on each contradicting edit, applied to a scratch copy (the real files are never touched).
mutate() { # mutate <label> <file relative to the skill> <a fixed string: insert after its line> <line to insert>
  local m="$ROOT/m$PASS$FAIL"; mkdir -p "$m"; cp -R "$SK/." "$m/"
  python3 - "$m/$2" "$3" "$4" <<'PY' || { fail "$1" "anchor not found"; return; }
import sys
p, anchor, add = sys.argv[1:4]
s = open(p).read()
i = s.find(anchor)
if i < 0: sys.exit(1)
j = s.find("\n", i) + 1
open(p, "w").write(s[:j] + add + "\n" + s[j:])
PY
  [ -n "$(lint "$m")" ] && pass "the lint fails on: $1" || fail "the lint missed: $1" "$4"
}
mutate "a plain run instruction in the common footer" references/lanes.md '- Gates and evidence before every' '- Run /codex:review at the final head.'
mutate "the tool in backticks" references/lanes.md '- Gates and evidence before every' '- Run `/review` on the PR diff before cm:merge-ready.'
mutate "the tool in quotes" references/lanes.md '- Gates and evidence before every' "- Before cm:merge-ready, use '/codex:review' on the diff."
mutate "an instruction in the dev-sweeper brief" references/lanes.md '## dev-sweeper' 'Invoke /review yourself before cm:merge-ready.'
mutate "an instruction in the ops-sweeper brief" references/lanes.md '## ops-sweeper' 'Run /codex:review on every fix.'
mutate "an instruction in the epic lead brief" references/lanes.md '## epic:' 'Run the /review skill on each PR.'
mutate "an instruction in the review-briefs author brief" references/review-briefs.md '## Review bar' '- Run /codex:review yourself before you mark the PR ready.'
mutate "an instruction in SKILL.md outside the merge gate" SKILL.md '## Lanes' 'Every worker runs /review before cm:merge-ready.'
mutate "the gate handed to the author lane" references/lanes.md '- The review of record at that head:' '  the author lane runs the review of record at that head.'
mutate "an instruction appended to dev-flow" companions/dev-flow.md 'A second agent family advises.' 'Before merging, invoke /review yourself.'
mutate "the stale cap key back in config" config.example.yaml 'merge:' '  review_round_cap: 3'

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
