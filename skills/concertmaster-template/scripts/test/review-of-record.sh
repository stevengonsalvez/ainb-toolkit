#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# review-of-record.sh (test): the owner rule of #247 T3 stays in the text. ONE review of record per head, run by the merging
# lane (pr-sweeper) with two model families, every finding in one comment, counted only on lines it journaled; an author
# (worker, lead, sweeper, dev-flow) runs gates and evidence only, drives to ready on everything except review=, and sets
# cm:merge-ready only on a PASS gates line. One cap key (review.max_rounds). A text lint over the skill's own files. It proves
# itself: every contradicting edit and every revert in the list below, applied to a scratch copy, must make the lint fail with
# the message of the rule it breaks. No network, no git.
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
# flat: one line, backticks and quotes dropped, spaces squeezed (wrapped and quoted text reads the same)
flat() { tr '\n`"'"'"'' '    ' | tr -s ' '; }

# the slash command, never a path such as scripts/review-verdict.sh
TOOL='(^|[^a-z0-9._-])/(codex:)?review([^a-z-]|$)'
# SKILL.md (which names the tools for the merging lane) may not tell anyone else to run one
VERB_TOOL="(run|re-run|runs|invoke|invokes|use|uses|call|calls|execute|executes)( the| a)?( [a-z]+)?$TOOL|reviews? (its|the|your) diff with|$TOOL ?(the|its|your) (diff|pr|change)|in-session review (before|applies)|re-run the in-session"
# anywhere: a role other than the merging lane that runs, posts or owns the review of record or its machine line
AUTHOR_OWNS='(^|[^-a-z])(author|worker|lead|dev-sweeper|ops-sweeper|sweeper|author lane|fleet account)s?( [a-z]+){0,2} (runs?|posts?|owns?|may (run|post|own)|can (run|post|own)) (the )?(review of record|machine line)'
# anywhere: a reading of the gate that counts a machine line the merging lane did not journal
PERMISSIVE='counts? any (matching )?(machine )?line|from that login counts|machine line for you|merges? on the newest (machine )?line|any (machine )?line from (that|the fleet) login'

# lint <skill dir>: one line per broken rule, nothing when the text holds the rule
lint() {
  local d="$1" L="$1/references/lanes.md" B="$1/references/review-briefs.md" K="$1/SKILL.md" C="$1/config.example.yaml" F="$1/companions/dev-flow.md"
  local name text hit need ror sw
  # 1. author sections never mention a review tool at all
  while IFS='|' read -r name text; do
    [ -n "$text" ] || { echo "author section $name: not found or empty"; continue; }
    hit="$(grep -ioE -- "$TOOL" <<<"$text" | head -1)"
    [ -z "$hit" ] || echo "author section $name mentions a review tool: $(grep -ioE -- ".{0,50}$TOOL" <<<"$text" | head -1)"
  done < <(
    printf '%s|%s\n' "common footer" "$(range "$L" 'Common footer' 'Lead charter' | flat)"
    printf '%s|%s\n' "lead charter and lane rules" "$(range "$L" 'Lead charter' 'pr-sweeper' | flat)"
    for h in dev-sweeper ops-sweeper research-sweeper release-tester 'epic:' 'single-task worker' 'deploy worker' 'Screenshot gate' 'Evidence standard'; do
      printf '%s|%s\n' "$h" "$(sect "$L" "$h" | flat)"; done
    printf '%s|%s\n' "review-briefs author brief" "$(range "$B" 'Author brief' 'NO-SUCH-HEADING' | flat)"
    printf '%s|%s\n' "dev-flow" "$(flat < "$F")"
  )
  hit="$(cat "$L" "$F" | flat | grep -ioE -- 'stronger model only for an independent review pass' | head -1)"
  [ -z "$hit" ] || echo "an author lane is told it may run an independent review pass"
  hit="$(flat < "$K" | grep -ioE -- "$VERB_TOOL" | head -1)"
  [ -z "$hit" ] || echo "SKILL.md tells someone to run a review tool: $hit"
  hit="$(cat "$L" "$B" "$K" "$F" | flat | grep -ioE -- "$AUTHOR_OWNS" | head -1)"
  [ -z "$hit" ] || echo "the review of record handed to an author: $hit"
  hit="$(cat "$L" "$B" "$K" "$F" | flat | grep -ioE -- "$PERMISSIVE" | head -1)"
  [ -z "$hit" ] || echo "a permissive journal rule: $hit"
  hit="$(cat "$L" "$F" | flat | grep -ioE -- 'ready: #a|your ready: list|ready: list' | head -1)"
  [ -z "$hit" ] || echo "a ready: list stands in for cm:merge-ready: $hit"
  # 2. the author drives to ready on everything except review=, and sets cm:merge-ready only on PASS
  for name in 'single-task worker' dev-sweeper ops-sweeper 'epic:'; do
    sect "$L" "$name" | flat | grep -qF 'everything except review=' || echo "$name brief lacks: ready on everything except review="
  done
  flat < "$F" | grep -qF 'everything except review=' || echo "dev-flow lacks: ready on everything except review="
  flat < "$F" | grep -qF 'only on PASS, set the worktree comment cm:merge-ready' || echo "dev-flow lacks: cm:merge-ready only on PASS"
  sect "$L" 'single-task worker' | flat | grep -qF 'at the end, only on a PASS gates line' || echo "single-task worker brief lacks: cm:merge-ready only on a PASS gates line"
  ! flat < "$F" | grep -qiE 'review loop|until it reports merge-ready' || echo "dev-flow still drives to merge-ready through a review loop"
  range "$L" 'Common footer' 'Lead charter' | flat | grep -qF 'set cm:merge-ready only on PASS' || echo "common footer lacks: cm:merge-ready only on PASS"
  range "$L" 'Common footer' 'Lead charter' | flat | grep -qF 'Local gates @<sha12>: PASS' || echo "common footer lacks the gates line"
  sect "$L" 'single-task worker' | flat | grep -qF 'Local gates @<sha12>: PASS' || echo "single-task worker brief lacks the gates line"
  range "$L" 'Lead charter' 'pr-sweeper' | flat | grep -qF 'Gates and evidence only' || echo "lead charter lacks: Gates and evidence only"
  grep -qE '^\| `cm:merge-ready #<pr> <sha12>` +\| gates PASS at head .*; the review of record is pending' "$L" || echo "the cm:merge-ready state still claims the merge gate passed"
  # 3. the review of record: one per head, by the merging lane, counted only on lines it journaled
  ror="$(sect "$L" 'Review of record' | flat)"
  for need in 'ONE review of record per head' 'ONE findings comment per head' 'FRESH reviewer' 'ruling: <finding>' \
              'A finding inside the diff is fixed' 'never accepts a verdict or machine line it did not' \
              'Local gates @<sha12>: PASS comment at that head' 'Only on a PASS gates line' 'lane-journal.sh append pr-sweeper' \
              'from the owner or a collaborator has no lane and no gates line' 'findings=<id> line=<id> [unavailable=<id>]' \
              'set cm:merge-ready #<pr> <sha12> for it in your own worktree comment'; do
    grep -qF -- "$need" <<<"$ror" || echo "Review of record lacks: $need"
  done
  sw="$(sect "$L" 'pr-sweeper' | flat)"
  grep -qF 'you run the review of record' <<<"$sw" || echo "pr-sweeper brief lacks: you run the review of record"
  grep -qF 'lane-journal.sh append pr-sweeper' <<<"$sw" || echo "pr-sweeper merge gate lacks the journal clause"
  for need in 'so count ONLY the machine line' 'findings=<id> line=<id> [unavailable=<id>]'; do
    grep -qF -- "$need" <<<"$sw" || echo "pr-sweeper merge gate lacks: $need"
  done
  ! grep -qiF 'self-review by design' <<<"$sw" || echo "pr-sweeper merge gate still calls the shared login self-review by design"
  ! sect "$K" 'Merge gate' | flat | grep -qiF 'self-review by design' || echo "SKILL.md merge gate still calls the shared login self-review by design"
  ! grep -qF '## In-session review' "$L" || echo "lanes.md still has an In-session review section"
  range "$B" 'Author brief' 'NO-SUCH-HEADING' | flat | grep -qF 'only for code outside the diff' || echo "author brief lacks: only for code outside the diff"
  range "$B" 'Reviewer brief' 'Author brief' | flat | grep -qF 'FRESH reviewer' || echo "reviewer brief lacks: FRESH reviewer"
  grep -qF 'the merging lane (pr-sweeper) records it' "$B" || echo "review-briefs: the merging lane does not own the round record"
  sect "$K" 'Merge gate' | flat | grep -qF 'Review of record at that head' || echo "SKILL.md merge gate lacks: Review of record at that head"
  for need in 'so on every PR the gate counts only the machine line whose id the pr-sweeper journaled' \
              'the pr-sweeper posts its gates line and sets that marker' 'at the cap the concertmaster rules the residual risk'; do
    sect "$K" 'Merge gate' | flat | grep -qF -- "$need" || echo "SKILL.md merge gate lacks: $need"
  done
  # 4. one cap key
  ! grep -qE '^[[:space:]]+review_round_cap:' "$C" || echo "config: merge.review_round_cap still there"
  ! grep -qF 'merge.review_round_cap' "$K" "$L" || echo "SKILL.md or lanes.md still names merge.review_round_cap"
  grep -qE '^\| `\{\{review_round_cap\}\}` \| `review\.max_rounds` \|' "$L" || echo "placeholder {{review_round_cap}} does not read review.max_rounds"
}

OUT="$(lint "$SK")"
[ -z "$OUT" ] && pass "the skill text holds the review-of-record rule" || fail "lint on the skill" "$OUT"

# mutate <label> <file relative to the skill> <python statement on s> <a fixed string the lint output must hold>
mutate() {
  local m; m="$(mktemp -d "$ROOT/m.XXXXXX")" || { fail "$1" "no temp dir"; return; }
  cp -R "$SK/." "$m/"
  python3 - "$m/$2" "$3" <<'PY' || { fail "$1" "the edit did not apply (anchor not found)"; return; }
import sys
p, stmt = sys.argv[1:3]
s = open(p).read(); before = s
exec(stmt)
if s == before: sys.exit(1)
open(p, "w").write(s)
PY
  local out; out="$(lint "$m")"
  grep -qF -- "$4" <<<"$out" && pass "the lint fails on: $1" || fail "the lint missed: $1" "want '$4', got: ${out:-nothing}"
}
ins() { printf 's = s.replace(%s, %s + "\\n" + %s, 1)' "$(py "$1")" "$(py "$1")" "$(py "$2")"; }   # insert line $2 after the first $1
sub() { printf 's = s.replace(%s, %s, 1)' "$(py "$1")" "$(py "$2")"; }
py() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }
FOOT='- Gates and evidence before every'
mutate "run /codex:review in the common footer" references/lanes.md "$(ins "$FOOT" '- Run /codex:review at the final head.')" "author section common footer mentions a review tool"
mutate "the tool in backticks" references/lanes.md "$(ins "$FOOT" '- Run `/review` on the PR diff before cm:merge-ready.')" "mentions a review tool"
mutate "the tool in quotes" references/lanes.md "$(ins "$FOOT" "- Before cm:merge-ready, use '/codex:review' on the diff.")" "mentions a review tool"
mutate "an author reviews its diff with /review" references/lanes.md "$(ins "$FOOT" '- Each author reviews its diff with /review first.')" "mentions a review tool"
mutate "/codex:review the diff yourself" references/lanes.md "$(ins "$FOOT" '- Before cm:merge-ready, /codex:review the diff yourself.')" "mentions a review tool"
mutate "an instruction in the dev-sweeper brief" references/lanes.md "$(ins '## dev-sweeper' 'Invoke /review yourself before cm:merge-ready.')" "author section dev-sweeper mentions a review tool"
mutate "an instruction in the ops-sweeper brief" references/lanes.md "$(ins '## ops-sweeper' 'Run /codex:review on every fix.')" "author section ops-sweeper mentions a review tool"
mutate "an instruction in the epic lead brief" references/lanes.md "$(ins '## epic:' 'Run the /review skill on each PR.')" "author section epic: mentions a review tool"
mutate "an instruction in the review-briefs author brief" references/review-briefs.md "$(ins '## Review bar' '- Run /codex:review yourself before you mark the PR ready.')" "review-briefs author brief mentions a review tool"
mutate "an instruction in SKILL.md outside the merge gate" SKILL.md "$(ins '## Lanes' 'Every worker runs /review before cm:merge-ready.')" "SKILL.md tells someone to run a review tool"
mutate "an instruction appended to dev-flow" companions/dev-flow.md "$(ins 'A second agent family advises.' 'Before merging, invoke /review yourself.')" "author section dev-flow mentions a review tool"
mutate "the dev-sweeper owns the review of record" references/lanes.md "$(ins '## dev-sweeper' 'The dev-sweeper owns the review of record.')" "the review of record handed to an author"
mutate "the worker owns the review of record" references/lanes.md "$(ins "$FOOT" '- The worker owns the review of record for its head.')" "the review of record handed to an author"
mutate "the author lane posts the machine line" references/lanes.md "$(ins "$FOOT" '- The author lane posts the machine line itself.')" "the review of record handed to an author"
mutate "the gate handed to the author lane" references/lanes.md "$(ins '- The review of record at that head:' '  the author lane runs the review of record at that head.')" "the review of record handed to an author"
# the reverts of round 1
mutate "worker brief back to 'says {{ready_value}}'" references/lanes.md "$(sub 'is ready on everything except review=' 'says {{ready_value}}; also')" "single-task worker brief lacks: ready on everything except review="
mutate "dev-sweeper back to 'verified at the merge gate'" references/lanes.md "$(sub 'ready-to-ship verified at the merge gate on everything except `review=`' 'ready-to-ship verified at the merge gate')" "dev-sweeper brief lacks"
mutate "ops-sweeper back to 'driven to the merge gate'" references/lanes.md "$(sub 'driven to the merge gate on everything except `review=`' 'driven to the merge gate')" "ops-sweeper brief lacks"
mutate "dev-flow back to the review loop" companions/dev-flow.md "$(sub '(comment fixes,' '(review loop, comment fixes,')" "dev-flow still drives to merge-ready through a review loop"
mutate "'Only on a PASS gates line' removed" references/lanes.md "$(sub 'Only on a PASS gates line, set' 'Set')" "Review of record lacks: Only on a PASS gates line"
mutate "the footer's 'only on PASS' removed" references/lanes.md "$(sub 'set `cm:merge-ready` only' 'set `cm:merge-ready`')" "common footer lacks: cm:merge-ready only on PASS"
mutate "the journal clause removed from the review of record" references/lanes.md "s = s.replace('(\`scripts/lane-journal.sh append pr-sweeper \"review #<pr> <sha12> findings=<id> line=<id> [unavailable=<id>]\"\`) and merge', 'and merge', 1)" "Review of record lacks: lane-journal.sh append pr-sweeper"
mutate "self-review by design back in the checklist" references/lanes.md "$(sub 'cannot approve by posting it). That login' 'cannot approve by posting it; the fleet account may post it: self-review by design). That login')" "self-review by design"
mutate "the owner and collaborator start removed" references/lanes.md "$(sub 'A PR
   from the owner or a collaborator has no lane and no gates line' 'A PR
   from anyone else')" "from the owner or a collaborator has no lane"
mutate "the epic brief back to 'each PR ends at the merge gate'" references/lanes.md "$(sub 'Each PR ends at cm:merge-ready on a PASS gates line, ready on
everything except review= (no review of its own)' 'Each PR ends
at the merge gate')" "epic: brief lacks: ready on everything except review="
mutate "a lead told it may run an independent review pass" references/lanes.md "$(ins '### What a lead does' 'A stronger model only for an independent review pass.')" "may run an independent review pass"
mutate "the stale cap key back in config" config.example.yaml "$(ins 'merge:' '  review_round_cap: 3')" "config: merge.review_round_cap still there"

# round 3: the journal rule, the owner and collaborator marker, the dev-sweeper marker, the cap owner
mutate "[unavailable=<id>] dropped from the pr-sweeper checklist" references/lanes.md "$(sub ' line=<id> [unavailable=<id>]"`);
  a newer' ' line=<id>"`);
  a newer')" "pr-sweeper merge gate lacks: findings=<id> line=<id> [unavailable=<id>]"
mutate "[unavailable=<id>] dropped from the review of record" references/lanes.md "$(sub ' line=<id> [unavailable=<id>]"`) and merge' ' line=<id>"`) and merge')" "Review of record lacks: findings=<id> line=<id> [unavailable=<id>]"
mutate "the SKILL.md journal-only sentence deleted" SKILL.md "$(sub 'The login is shared with the author lanes, so on every PR
   the gate counts only the machine line whose id the pr-sweeper journaled for the round (`findings=<id> line=<id>
   [unavailable=<id>]`). ' '')" "SKILL.md merge gate lacks: so on every PR the gate counts only"
mutate "count ONLY reversed to count any matching machine line" references/lanes.md "$(sub 'so count ONLY the machine line' 'so count any matching machine line')" "a permissive journal rule"
mutate "a line from that login counts too" references/lanes.md "$(ins "$FOOT" '- A machine line from that login counts too.')" "a permissive journal rule"
mutate "the fleet account may post the machine line for you" references/lanes.md "$(ins "$FOOT" '- The fleet account may post the machine line for you.')" "a permissive journal rule"
mutate "merge on the newest line from that login" SKILL.md "$(ins '## Lanes' 'The pr-sweeper may merge on the newest line from that login.')" "a permissive journal rule"
mutate "a worker may post the machine line" references/lanes.md "$(ins "$FOOT" '- A worker may post the machine line when the sweeper is busy.')" "the review of record handed to an author"
mutate "a lead that finished its PR runs the review of record" references/lanes.md "$(ins "$FOOT" '- A lead that finished runs the review of record.')" "the review of record handed to an author"
mutate "dev-flow loses only on PASS" companions/dev-flow.md "$(sub 'only on
   PASS, set the worktree comment' 'then set the worktree comment')" "dev-flow lacks: cm:merge-ready only on PASS"
mutate "the worker brief loses only on PASS" references/lanes.md "$(sub 'at the end, only on a PASS gates line.' 'at the end.')" "single-task worker brief lacks: cm:merge-ready only on a PASS gates line"
mutate "the merging lane no longer sets the marker for an owner PR" references/lanes.md "$(sub ', then set `cm:merge-ready #<pr> <sha12>` for it in your own worktree comment (the
   merge gate reads that marker)' '')" "Review of record lacks: set cm:merge-ready #<pr> <sha12> for it"
mutate "SKILL.md no longer names who sets the marker for an owner PR" SKILL.md "$(sub ' (an owner or collaborator PR has no lane: the pr-sweeper posts its gates
   line and sets that marker in its own comment)' '')" "SKILL.md merge gate lacks: the pr-sweeper posts its gates line"
mutate "the dev-sweeper ready: list back" references/lanes.md "$(sub '"cm:merge-ready #a <sha12> #b <sha12> | cm:running <what now>"' '"cm:running <what now> | ready: #a <sha12> #b <sha12>"')" "a ready: list stands in for cm:merge-ready"
mutate "dev-flow ready: list back" companions/dev-flow.md "$(sub 'at its start (several PRs' '(or the dev-sweeper'"'"'s `ready:` list; several PRs')" "a ready: list stands in for cm:merge-ready"
mutate "the past-the-cap call back to the owner alone" SKILL.md "$(sub 'at the cap the concertmaster
   rules the residual risk' 'past the cap the owner
   decides')" "SKILL.md merge gate lacks: at the cap the concertmaster rules the residual risk"
mutate "the pending row says the gate passed" references/lanes.md "$(sub 'the review of record is pending' 'the merge gate passed')" "the cm:merge-ready state still claims the merge gate passed"
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
