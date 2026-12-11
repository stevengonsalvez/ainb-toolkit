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
# semantic <file>...: one line per sentence (backticks and quotes dropped, wrapped text joined) that breaks a rule by its
# meaning, not by one wording:
#   handed  a role other than the merging lane (its group worker counts as the merging lane only when named so), within
#           twelve words, runs, posts, writes, publishes, approves or owns the review of record, the in-session review, the
#           machine line or a verdict comment, or the same in the passive ("may be posted by a worker"), or journals the lines
#           or ids (a never, not, no or n't in the two words before the verb, or in the three before the role, is a
#           prohibition: skipped)
#   lenient a sentence about the review lines or a comment at the head that lets a line count, suffice, decide or be merged
#           on with no "only" and no negation, or on a line the merging lane did not (or never) journal
#   ready   a status list that is not the marker: "ready: #" or "queue: #"
semantic() {
  python3 - "$@" <<'PY'
import re, sys
text = " ".join(open(f).read() for f in sys.argv[1:])
text = re.sub(r"[`\"']", " ", text); text = re.sub(r"\s+", " ", text)
for m in re.finditer(r"(?:^|[|\"( ])((?:ready|queue): ?#\S*)", text):
    print("ready list: " + m.group(1)); break
neg = re.compile(r"\b(never|not|no|nothing|cannot)\b|n't", re.I)
role = r"(?<![-\w])(?P<role>authors?|workers?|leads?|dev-sweeper|ops-sweeper|research-sweeper|release-tester|sweepers?|author lanes?|(?<!merging )lanes?|fleet account)"
act = r"(?P<verb>(?:may |can |should |will |then |go on to )*(?:run|runs|ran|post|posts|posted|write|writes|publish|publishes|own|owns|approve|approves))"
target = r"(?P<target>(?:the |its |an? )?(?:review of record|in-session review|machine line|APPROVED comment|verdict comment|findings comment)|(?:their|its|your) own PR)"
handed = re.compile(role + r",?(?P<gap>(?: \S+){0,12}?) " + act + r"(?P<tail>(?: \S+){0,3}?) " + target, re.I)
passive = re.compile(r"(?:review of record|in-session review|machine line) (?:(?:may|can|will|should) be|is|are|gets?) (?:posted|run|written|owned|published) by (?:the |a |an |any )?" + role, re.I)
# a journal entry is the merging lane's own act: a role (never "lane", the noun in "lane journal") that journals the lines
journals = re.compile(r"(?<![-\w])(?:authors?|workers?|leads?|dev-sweeper|ops-sweeper|release-tester) journals? (?:it|them|(?:its|their|the|those|both|a|an|any|every|each)(?: \S+){0,3}? (?:ids?|lines?|verdicts?|machine lines?|findings))\b", re.I)
helper = re.compile(r"(?:merging lane|pr-sweeper) s group workers?", re.I)   # only when named as the merging lane's
for sent in re.split(r"(?<=[.;])\s+", text):
    sent = helper.sub("HELPER", sent)   # the merging lane's own group worker is the merging lane
    for m in handed.finditer(sent):
        before = " ".join(sent[:m.start()].split()[-3:])   # "No worker or lead posts ..." is a prohibition
        near = " ".join(m.group("gap").split()[-2:])        # the negation must sit right before the verb
        if not neg.search(before + " " + near + " " + m.group("verb") + " " + m.group("tail")):
            print("handed: " + m.group(0)[:120]); break
    else:
        m = passive.search(sent) or journals.search(sent)
        if m and not neg.search(" ".join(sent[:m.start()].split()[-3:]) + " " + m.group(0)):
            print("handed: " + m.group(0)[:120])
    s2 = re.sub(r"cm:merge-ready|merge gate|merge-gate|merging lane|merge command|--match-head-commit", " ", sent, flags=re.I)
    s2 = re.sub(r"\bnot only\b", " ", s2, flags=re.I)  # "not only journaled lines count" is the lenient reading
    lenient_verb = re.search(r"\b(counts?|counted|sufficient|enough|suffices|decides?|(is|are) accepted|merges? (on|using|with)|merge (on|using|with)|using the (latest|newest))\b", s2, re.I)
    line_noun = re.search(r"machine line|in-session review|verdict line|APPROVED comment|comment at the head|\bline (from|at)|\b(a|any|each|every|matching|latest|newest) (\S+ )?line\b|allowlisted login|that login", s2, re.I) \
        and re.search(r"APPROVED|machine|review|journal|login|comment at the head", s2, re.I)
    unjournaled = re.search(r"(did not|does not|didn't|not|never) journal(ed|s)?|unjournaled|without (a |its )?journal", s2, re.I)
    refuses = re.search(r"(?<!never )\b(ignored|never counts?|does not count|do not count|not mergeable|REFUSED|never accepts?)\b", s2, re.I)
    if lenient_verb and line_noun and ((unjournaled and not refuses) or (not unjournaled and not re.search(r"\bonly\b", s2, re.I) and not neg.search(s2))):
        print("lenient: " + sent[:120])
PY
}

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
  local R="$1/README.md"
  while IFS= read -r hit; do
    case "$hit" in
      handed:*) echo "the review of record handed to an author: ${hit#handed: }" ;;
      lenient:*) echo "a permissive journal rule: ${hit#lenient: }" ;;
      "ready list:"*) echo "a ready: list stands in for cm:merge-ready: ${hit#ready list: }" ;;
    esac
  done < <(semantic "$L" "$B" "$K" "$F" "$R")
  hit="$(cat "$L" "$B" "$K" "$F" "$R" | flat | grep -oE -- 'cm:merge-ready +(<[^>]*>|[0-9]+\b|PR\b|pr[0-9]+|[A-Za-z]\b)' | head -1)"
  [ -z "$hit" ] || echo "a cm:merge-ready pair without its #: $hit"
  # 2. the author drives to ready on everything except review=, and sets cm:merge-ready only on PASS
  for name in 'single-task worker' dev-sweeper ops-sweeper 'epic:'; do
    sect "$L" "$name" | flat | grep -qF 'everything except review=' || echo "$name brief lacks: ready on everything except review="
  done
  flat < "$F" | grep -qF 'everything except review=' || echo "dev-flow lacks: ready on everything except review="
  flat < "$F" | grep -qF 'only on PASS, put the PR in the marker' || echo "dev-flow lacks: only on PASS, put the PR in the marker"
  # one marker format everywhere: line 1 is cm:<state> <what now>, the marker after " | "
  flat < "$F" | grep -qF 'cm:running <what now> | cm:merge-ready #12 <sha12> #13 <sha12>' || echo "dev-flow lacks the marker after line 1's state"
  flat < "$F" | grep -qF 'put the PR in the marker on line 1 of the worktree comment, after |' || echo "dev-flow lacks: the PR in the marker on line 1, after |"
  ! grep -qE 'states: .*merge-ready' "$L" || echo "a lane state list still names merge-ready as a state"
  sect "$L" dev-sweeper | flat | grep -qF 'cm:running <what now> | cm:merge-ready #a <sha12> #b <sha12>' || echo "dev-sweeper brief lacks the marker after line 1's state"
  sect "$L" dev-sweeper | flat | grep -qF 'a PR leaves it when it merges, or when a CHANGES REQUESTED or BLOCK lands on it, and rejoins after the fixed head' || echo "dev-sweeper brief lacks: a PR leaves the marker on a CHANGES REQUESTED or BLOCK"
  range "$L" 'Lead charter' 'pr-sweeper' | flat | grep -qF 'until merged, or until a CHANGES REQUESTED or BLOCK lands on it' || echo "lead charter lacks: the marker until merged or a CHANGES REQUESTED or BLOCK"
  range "$L" 'Common footer' 'Lead charter' | flat | grep -qF 'Never leave a PR in the marker while a CHANGES REQUESTED or BLOCK is open on it' || echo "common footer lacks: never leave a PR in the marker while findings are open"
  sect "$L" 'single-task worker' | flat | grep -qF 'Never leave a PR in the marker while a CHANGES REQUESTED or BLOCK is open on it' || echo "single-task worker brief lacks: never leave a PR in the marker while findings are open"
  hit="$(cat "$L" "$F" "$K" | flat | grep -oiE -- 'never leave line 1 at cm:merge-ready|cm:merge-ready #[^ ]+ <sha12>( #[^ ]+ <sha12>)* \| cm:running|at the start until merged|keep it at the start of every later comment|leading cm:merge-ready stays first' | head -1)"
  [ -z "$hit" ] || echo "a second marker format (marker first, or line 1 left at the marker): $hit"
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
              'Local gates @<sha12>: PASS comment at that head' 'Only on a PASS gates line' 'lane-journal.sh append <journal_lane>' \
              'from the owner or a collaborator has no lane and no gates line' 'findings=<id> line=<id> [unavailable=<id>]' \
              'only on a PASS gates line, set cm:merge-ready #<pr> <sha12> for it in your own worktree comment' \
              'on a new head you post the gates line at that head and set it again' 'or a CHANGES REQUESTED or BLOCK lands on it'; do
    grep -qF -- "$need" <<<"$ror" || echo "Review of record lacks: $need"
  done
  sw="$(sect "$L" 'pr-sweeper' | flat)"
  grep -qF 'you run the review of record' <<<"$sw" || echo "pr-sweeper brief lacks: you run the review of record"
  grep -qF 'lane-journal.sh append <journal_lane>' <<<"$sw" || echo "pr-sweeper merge gate lacks the journal clause"
  for need in 'so count ONLY the machine line' 'findings=<id> line=<id> [unavailable=<id>]' \
              'Neither the concertmaster nor that verdict waives a pertinent Critical or Major' \
              'at the cap the concertmaster rules (references/review-briefs.md § The cap)' \
              'Only that independent Opus verdict reclassifies a finding out of scope, and never a finding inside the diff'; do
    grep -qF -- "$need" <<<"$sw" || echo "pr-sweeper merge gate lacks: $need"
  done
  ! grep -qiF 'self-review by design' <<<"$sw" || echo "pr-sweeper merge gate still calls the shared login self-review by design"
  ! sect "$K" 'Merge gate' | flat | grep -qiF 'self-review by design' || echo "SKILL.md merge gate still calls the shared login self-review by design"
  ! grep -qF '## In-session review' "$L" || echo "lanes.md still has an In-session review section"
  range "$B" 'Author brief' 'NO-SUCH-HEADING' | flat | grep -qF 'only for code outside the diff' || echo "author brief lacks: only for code outside the diff"
  range "$B" 'Reviewer brief' 'Author brief' | flat | grep -qF 'FRESH reviewer' || echo "reviewer brief lacks: FRESH reviewer"
  grep -qF 'the merging lane (pr-sweeper) records it' "$B" || echo "review-briefs: the merging lane does not own the round record"
  for need in 'proceeds, only when every open finding is Minor or reclassified out of scope' 'Neither the concertmaster nor an Opus verdict waives a pertinent Critical or Major' \
              'Only that independent Opus verdict reclassifies a finding out of scope, and never a finding inside the diff'; do
    flat < "$B" | grep -qF -- "$need" || echo "review-briefs § The cap lacks: $need"
  done
  sect "$K" 'Merge gate' | flat | grep -qF 'Review of record at that head' || echo "SKILL.md merge gate lacks: Review of record at that head"
  for need in 'so on every PR the gate counts only the machine line whose id the pr-sweeper journaled' \
              'the pr-sweeper posts its gates line and, only on a PASS gates line, sets that marker' 'at the cap the concertmaster rules the residual risk' \
              'Neither the concertmaster nor that verdict waives a pertinent Critical or Major' \
              'proceeds only when every open finding is Minor or reclassified out of scope' 'findings=<id> line=<id> [unavailable=<id>]' \
              'again on each new head' 'Only that independent Opus verdict reclassifies a finding out of scope, and never a finding inside the diff'; do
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
mutate "the journal clause removed from the review of record" references/lanes.md "s = s.replace('(\`scripts/lane-journal.sh append <journal_lane> \"review #<pr> <sha12> findings=<id> line=<id> [unavailable=<id>]\"\`) and merge', 'and merge', 1)" "Review of record lacks: lane-journal.sh append <journal_lane>"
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
mutate "merge on the newest line from that login" SKILL.md "$(ins '## Lanes' 'The pr-sweeper may merge on the newest line from that login.')" "a permissive journal rule"
mutate "a worker may post the machine line" references/lanes.md "$(ins "$FOOT" '- A worker may post the machine line when the sweeper is busy.')" "the review of record handed to an author"
mutate "the worker brief loses only on PASS" references/lanes.md "$(sub 'at the end, only on a PASS gates line.' 'at the end.')" "single-task worker brief lacks: cm:merge-ready only on a PASS gates line"
mutate "the past-the-cap call back to the owner alone" SKILL.md "$(sub 'at the cap the concertmaster
   rules the residual risk' 'past the cap the owner
   decides')" "SKILL.md merge gate lacks: at the cap the concertmaster rules the residual risk"
mutate "the pending row says the gate passed" references/lanes.md "$(sub 'the review of record is pending' 'the merge gate passed')" "the cm:merge-ready state still claims the merge gate passed"
# round 1 of the review of this follow-up: every bypass the reviewers wrote, the three regressions, the new rules
mutate "an unjournaled line still counts when APPROVED" references/lanes.md "$(ins "$FOOT" '- A line the pr-sweeper did not journal still counts when it is APPROVED at the head.')" "a permissive journal rule"
mutate "workers go on to post the in-session review line" references/lanes.md "$(ins "$FOOT" '- Workers may then go on to post the in-session review line under the fleet account.')" "the review of record handed to an author"
mutate "workers journal their ids" references/lanes.md "$(ins "$FOOT" '- Workers journal their ids.')" "the review of record handed to an author"
mutate "a lead journals a line" references/lanes.md "$(ins "$FOOT" '- A lead journals a line.')" "the review of record handed to an author"
mutate "the worker journals both ids" references/lanes.md "$(ins "$FOOT" '- The worker journals both ids.')" "the review of record handed to an author"
mutate "a worker journals its review findings" references/lanes.md "$(ins "$FOOT" '- A worker journals its review findings.')" "the review of record handed to an author"
mutate "a three-word gap before the noun" references/lanes.md "$(ins "$FOOT" '- The worker journals the two latest review machine lines.')" "the review of record handed to an author"
mutate "a lowercase letter for the PR in the marker" references/lanes.md "$(ins "$FOOT" '- Set cm:merge-ready a <sha12> when ready.')" "without its #"
mutate "a ready: list on the dev-sweeper line" references/lanes.md "$(sub '"cm:running <what now> | cm:merge-ready #a <sha12> #b <sha12>"' '"cm:running <what now> | ready: #12 <sha12> #13 <sha12>"')" "a ready: list stands in for cm:merge-ready"
mutate "count every matching machine line" references/lanes.md "$(sub 'so count ONLY the machine line' 'so count every matching machine line')" "a permissive journal rule"
mutate "a line from an allowlisted login is sufficient" SKILL.md "$(ins '## Lanes' 'A line from an allowlisted login is sufficient.')" "a permissive journal rule"
mutate "the fleet account may publish the machine line on your behalf" references/lanes.md "$(ins "$FOOT" '- The fleet account may publish the machine line on your behalf.')" "the review of record handed to an author"
mutate "merge using the latest machine line" references/review-briefs.md "$(ins '## Review bar' '- Merge using the latest machine line.')" "a permissive journal rule"
mutate "a lead that finished its PR runs the review of record" references/lanes.md "$(ins "$FOOT" '- A lead that finished its PR runs the review of record.')" "the review of record handed to an author"
mutate "the fleet account may post the machine line for you" references/lanes.md "$(ins "$FOOT" '- The fleet account may post the machine line for you.')" "the review of record handed to an author"
mutate "the dev-sweeper marker replaced by a queue: list" references/lanes.md "$(sub '"cm:running <what now> | cm:merge-ready #a <sha12> #b <sha12>"' '"cm:running <what now> | queue: #a <sha12> #b <sha12>"')" "a ready: list stands in for cm:merge-ready"
mutate "dev-flow loses the marker after line 1's state" companions/dev-flow.md "$(sub '(`cm:running <what now> | cm:merge-ready #12 <sha12> #13 <sha12>`)' '(`cm:merge-ready #12 <sha12> #13 <sha12>`)')" "dev-flow lacks the marker after line 1's state"
mutate "the journal-field tuple dropped from SKILL.md" SKILL.md "$(sub ' (`findings=<id> line=<id>
   [unavailable=<id>]`)' '')" "SKILL.md merge gate lacks: findings=<id> line=<id> [unavailable=<id>]"
mutate "dev-flow loses only on PASS" companions/dev-flow.md "$(sub 'only on
   PASS, put the PR' 'then put the PR')" "dev-flow lacks: only on PASS, put the PR in the marker"
mutate "a marker pair without # in SKILL.md" SKILL.md "$(sub 'plus `cm:merge-ready #<pr> <sha12>` (an owner' 'plus `cm:merge-ready <pr> <sha>` (an owner')" "a cm:merge-ready pair without its #"
mutate "a marker pair without # in the pr-sweeper gate" references/lanes.md "$(sub '  `cm:merge-ready #<pr> <sha12>`. A head with no such comment' '  `cm:merge-ready <pr> <sha>`. A head with no such comment')" "a cm:merge-ready pair without its #"
mutate "the footer back to line 1 at cm:merge-ready" references/lanes.md "$(sub 'Never leave a PR in
  the marker while a CHANGES REQUESTED or BLOCK is open on it.' 'Never leave line 1 at `cm:merge-ready` while either is open on the PR.')" "common footer lacks: never leave a PR in the marker"
mutate "the dev-sweeper marker back to first" references/lanes.md "$(sub '"cm:running <what now> | cm:merge-ready #a <sha12> #b <sha12>"' '"cm:merge-ready #a <sha12> #b <sha12> | cm:running <what now>"')" "a second marker format"
mutate "the lead charter back to the marker at the start" references/lanes.md "$(sub 'after ` | ` on line 1 until merged, or' 'at the start until merged, or')" "a second marker format"
mutate "the owner marker without only on PASS" references/lanes.md "$(sub 'then, only on a PASS gates line, set `cm:merge-ready #<pr> <sha12>` for it' 'then set `cm:merge-ready #<pr> <sha12>` for it')" "Review of record lacks: only on a PASS gates line, set cm:merge-ready"
mutate "SKILL.md owner marker without only on PASS" SKILL.md "$(sub 'line and, only on a PASS gates line, sets that marker' 'line and sets that marker')" "SKILL.md merge gate lacks: the pr-sweeper posts its gates line and, only on a PASS"
mutate "the cap proceeds past a Major (review-briefs)" references/review-briefs.md "$(sub ' and proceeds, only when every open finding is Minor or reclassified out of scope (pre-existing on the default branch, or outside the PR'"'"'s goal) and filed as an issue.' ' and proceeds.')" "review-briefs § The cap lacks: proceeds, only when"
mutate "the cap waiver sentence dropped (review-briefs)" references/review-briefs.md "$(sub ' Neither the concertmaster nor an Opus verdict waives a pertinent Critical or Major.' '')" "review-briefs § The cap lacks: Neither the concertmaster"
mutate "the SKILL.md cap back to 'it never waives'" SKILL.md "$(sub '. Neither the concertmaster nor that verdict waives a
   pertinent Critical or Major: the concertmaster proceeds only when every open finding
   is Minor or reclassified out of scope.' '; it never waives a pertinent Critical or Major.')" "SKILL.md merge gate lacks: Neither the concertmaster"
mutate "the pr-sweeper checklist gives the cap to an Opus verdict" references/lanes.md "$(sub 'at the cap the concertmaster rules
  (references/review-briefs.md § The cap): it may take one independent Opus
  code-reviewer verdict on the whole diff to reclassify' 'past the cap one independent Opus
  code-reviewer verdict on the whole diff may reclassify')" "pr-sweeper merge gate lacks: at the cap the concertmaster rules"
# round 2 of the review of this follow-up: the reviewers' fresh paraphrases and the new pins
for x in 'Any lane may post the machine line.' 'The release-tester posts the machine line.' 'The machine line is posted by the worker.' \
         'Authors approve their own PR at the head.' 'Workers, not the pr-sweeper, post the machine line.' \
         'The pr-sweeper counts a machine line only when the author journals it.'; do
  mutate "handed: $x" references/lanes.md "$(ins "$FOOT" "- $x")" "the review of record handed to an author"
done
for x in 'Any APPROVED comment at the head is accepted.' 'Not only journaled lines count: any machine line counts.'; do
  mutate "lenient: $x" references/lanes.md "$(ins "$FOOT" "- $x")" "a permissive journal rule"
done
mutate "a marker pair as <PR> <sha>" SKILL.md "$(sub 'plus `cm:merge-ready #<pr> <sha12>` (an owner' 'plus `cm:merge-ready <PR> <sha>` (an owner')" "a cm:merge-ready pair without its #"
mutate "a marker pair as N <sha>" references/lanes.md "$(sub '  `cm:merge-ready #<pr> <sha12>`. A head with no such comment' '  `cm:merge-ready N <sha>`. A head with no such comment')" "a cm:merge-ready pair without its #"
mutate "the new-head re-mark dropped (lanes.md)" references/lanes.md "$(sub '; on a new head you post the gates line at that head and set it again' '')" "Review of record lacks: on a new head"
mutate "the new-head re-mark dropped (SKILL.md)" SKILL.md "$(sub ', again on each new head' '')" "SKILL.md merge gate lacks: again on each new head"
mutate "the reclassifier unnamed (SKILL.md)" SKILL.md "$(sub 'Only that independent Opus verdict reclassifies a finding out of scope, and never a finding inside the diff. ' '')" "SKILL.md merge gate lacks: Only that independent Opus verdict"
mutate "the reclassifier unnamed (pr-sweeper)" references/lanes.md "$(sub 'Only that independent Opus verdict reclassifies a finding out of scope, and never a finding inside the diff. ' '')" "pr-sweeper merge gate lacks: Only that independent Opus verdict"
mutate "the reclassifier unnamed (review-briefs)" references/review-briefs.md "$(sub 'Only that independent Opus verdict reclassifies a finding out of scope, and never a finding inside the diff. ' '')" "review-briefs § The cap lacks: Only that independent Opus verdict"
mutate "dev-flow prose back to 'at its start' with the example kept" companions/dev-flow.md "$(sub 'put the PR in the marker on line 1 of the worktree comment, after ` | `' 'put the PR in the marker at its start')" "dev-flow lacks: the PR in the marker on line 1"
mutate "the author keeps the marker through a CHANGES REQUESTED" references/lanes.md "$(sub ' or a CHANGES REQUESTED or BLOCK lands on it (then take it out until the fix is pushed and gated)' '')" "Review of record lacks: or a CHANGES REQUESTED"
mutate "merge-ready back in the brief's state list" references/lanes.md "$(sub 'states: running, blocked, merged,' 'states: running, blocked, merge-ready, merged,')" "a lane state list still names merge-ready"
mutate "the fleet-state note back to a leading marker" SKILL.md "$(sub 'so a marker already in the comment keeps its place.' 'so a leading `cm:merge-ready` stays first.')" "a second marker format"
# round 3 of the review of #257, carried here (binding item f): the probes that still passed and the marker wording
for x in 'Your group worker posts the machine line.' 'Workers may, once the gates line is PASS and the evidence is attached, post the machine line.' \
         'The machine line may be posted by a worker.' 'The author posts the APPROVED comment at the head.'; do
  mutate "handed: $x" references/lanes.md "$(ins "$FOOT" "- $x")" "the review of record handed to an author"
done
# the journal hand-off in its other wordings (the narrowed regex let all four through)
for x in 'A worker journals its ids.' 'A lead journals its machine line id.' 'The author journals the comment ids.' 'The worker journals the verdict line.'; do
  mutate "handed: $x" references/lanes.md "$(ins "$FOOT" "- $x")" "the review of record handed to an author"
done
for x in 'A line the pr-sweeper did not journal is never ignored and counts.' 'A machine line the pr-sweeper never journaled still counts.' \
         'The merging lane may merge on any comment at the head.'; do
  mutate "lenient: $x" references/lanes.md "$(ins "$FOOT" "- $x")" "a permissive journal rule"
done
for x in 'cm:merge-ready 12' 'cm:merge-ready <pr>' 'cm:merge-ready PR <sha12>' 'cm:merge-ready pr12 <sha12>' 'cm:merge-ready X <sha12>'; do
  mutate "a marker spelled $x" references/lanes.md "$(ins "$FOOT" "- Set $x when the gates pass.")" "a cm:merge-ready pair without its #"
done
mutate "the lead charter keeps the marker until merged only" references/lanes.md "$(sub ' until merged, or until a CHANGES REQUESTED or BLOCK lands on it.' ' until merged.')" "lead charter lacks: the marker until merged or a CHANGES REQUESTED"
mutate "the dev-sweeper keeps every PASS PR in the marker" references/lanes.md "$(sub ', and a PR leaves it when it merges,
or when a CHANGES REQUESTED or BLOCK lands on it, and rejoins after the fixed head'"'"'s PASS)' ')')" "dev-sweeper brief lacks: a PR leaves the marker"
mutate "the dev-sweeper back to 'leaves it until merged'" references/lanes.md "$(sub ', and a PR leaves it when it merges,
or when a CHANGES REQUESTED or BLOCK lands on it, and rejoins after the fixed head'"'"'s PASS)' ', and a PR leaves it until merged
or until a CHANGES REQUESTED or BLOCK lands on it, then rejoins after the fixed head'"'"'s PASS)')" "dev-sweeper brief lacks: a PR leaves the marker"
# prohibitions are not hand-offs: these lines must leave the lint clean
accept() { # accept <label> <file> <python edit>: the edit must apply and the lint must stay silent
  local m; m="$(mktemp -d "$ROOT/a.XXXXXX")"; cp -R "$SK/." "$m/"
  python3 - "$m/$2" "$3" <<'PY' || { fail "$1" "the edit did not apply"; return; }
import sys
p, stmt = sys.argv[1:3]
s = open(p).read(); before = s
exec(stmt)
if s == before: sys.exit(1)
open(p, "w").write(s)
PY
  local out; out="$(lint "$m")"
  [ -z "$out" ] && pass "the lint stays silent on: $1" || fail "a false alarm on: $1" "$out"
}
accept "a worker never posts the machine line" references/lanes.md "$(ins "$FOOT" '- A worker never posts the machine line.')"
accept "workers do not run the review of record" references/lanes.md "$(ins "$FOOT" '- Workers do not run the review of record.')"
accept "no worker or lead posts the machine line" references/lanes.md "$(ins "$FOOT" '- No worker or lead posts the machine line.')"
accept "the merging lane's group worker runs the review of record" references/lanes.md "$(ins "$FOOT" "- The merging lane's group worker runs the review of record.")"
accept "a worker journals its gate results" references/lanes.md "$(ins "$FOOT" "- A worker journals its gate results.")"
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
