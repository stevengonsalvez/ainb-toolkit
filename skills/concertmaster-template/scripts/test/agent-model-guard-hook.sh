#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # "A && ok || bad": ok never fails
# agent-model-guard-hook.sh test: feeds Agent tool calls to the hook as Claude Code does and asserts deny
# (an Opus subagent that is not a review, a repeated Opus review of the same PR head) or allow.
#
#   scripts/test/agent-model-guard-hook.sh        # exit 0 when every case passes
set -uo pipefail
HOOK="$(cd "$(dirname "$0")/../hooks" && pwd)/agent-model-guard-hook.sh"
fail=0
TMP="$(mktemp -d)"
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $TMP" >&2 || rm -rf -- "${TMP:?}"' EXIT
export CM_CONFIG=/nonexistent CM_PATH_MATCH="/acme-app/" CM_ORG=acme CM_HOME="$TMP/cm"
unset CM_ALLOW_OPUS_AGENT CM_ALLOW_OPUS_REVIEW_AGAIN CM_OPUS_PINNED_TYPES CM_OPUS_REVIEW_TYPES
CWD="${CWD:-/home/user/plugly/workspaces/acme-app/lane}"
run() { # $1 = subagent_type, $2 = model ("" = none), $3 = prompt, $4 = cwd (optional)
  jq -n --arg t "$1" --arg m "$2" --arg p "$3" --arg w "${4:-$CWD}" \
    '{tool_name:"Agent",cwd:$w,tool_input:({subagent_type:$t,description:"d",prompt:$p} + (if $m == "" then {} else {model:$m} end))}' | "$HOOK"
}
want() { # $1 = deny|allow, $2 = label, then run args
  local w="$1" label="$2"; shift 2
  local out got=allow; out="$(run "$@")"
  [ -n "$out" ] && got=deny
  if [ "$w" = deny ] && [ -n "$out" ] && [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" != deny ]; then got=malformed; fi
  if [ "$got" = "$w" ]; then echo "ok   $w: $label"; else echo "FAIL want $w got $got: $label"; fail=1; fi
}
# Opus that is not a review
want deny  "general-purpose model opus"            general-purpose opus "survey the repo"
want deny  "Plan model claude-opus-5-5"            Plan claude-opus-5-5 "plan it"
want deny  "superstar-engineer model Opus (case)"  superstar-engineer Opus "build it"
want deny  "deep-reasoner with no model (pinned)"  deep-reasoner "" "think hard"
want deny  "plugin-prefixed pinned type"           some-plugin:deep-reasoner "" "think hard"
# not Opus
want allow "general-purpose model sonnet"          general-purpose sonnet "survey the repo"
want allow "general-purpose inherits (no model)"   general-purpose "" "survey the repo"
want allow "deep-reasoner forced to sonnet"        deep-reasoner sonnet "think hard"
want allow "haiku"                                 general-purpose haiku "list files"
# reviews: once per PR head
want allow "review PR 60 @ abc1234 first time"     code-reviewer opus "Review PR #60, head abc1234, read-only"
want deny  "review PR 60 @ abc1234 again"          code-reviewer opus "Round 2 review of PR #60 at abc1234"
want allow "review PR 60 @ new head def5678"       code-reviewer opus "Review PR #60, head def5678"
want allow "review PR 61 no sha first time"        code-reviewer opus "Pre-merge review of PR 61"
want deny  "review PR 61 no sha again"             code-reviewer opus "Pre-merge review of PR 61 again"
want allow "review without a PR is not tracked"    code-reviewer opus "Review the plan in docs/plan.md"
want allow "same, twice"                           code-reviewer opus "Review the plan in docs/plan.md"
want allow "other reviewer type, other PR"         security-agent opus "Security review of pull/70"
want deny  "plugin-prefixed reviewer repeats"      claudecode-bootstrap:engineering:code-reviewer opus "Review PR #60 at abc1234"
want allow "reviewer on sonnet is never tracked"   code-reviewer sonnet "Review PR #60 at abc1234"
# TTL: an old no-sha entry has expired, an old sha entry has not
now="$(date +%s)"
printf '%s\t%s\t%s\t%s\n' "$((now - 50000))" "?#80" "" "code-reviewer" "$((now - 50000))" "?#81" "aaa1111" "code-reviewer" >> "$CM_HOME/opus-reviews.tsv"
want allow "no-sha entry older than 12 h expired"  code-reviewer opus "Review PR #80"
want deny  "sha entry 14 h old still holds"        code-reviewer opus "Review PR #81 head aaa1111"
# review findings: a reviewer with no model counts, rewording cannot dodge the limit, one-digit PRs, uppercase shas
want allow "reviewer with no model, first"         code-reviewer "" "Review PR #90 at 1a2b3c4"
want deny  "reviewer with no model, again"         code-reviewer "" "Review PR #90 at 1a2b3c4 again"
want allow "no-sha review of PR 91 first"          code-reviewer opus "Review PR #91"
want deny  "same PR now with a sha (reworded)"     code-reviewer opus "Review PR #91 head abc1234"
want allow "PR 92 with sha first"                  code-reviewer opus "Review PR #92 head abc1234"
want deny  "PR 92 with no sha (reworded)"          code-reviewer opus "Review PR #92 again"
want allow "PR 92 with a different sha"            code-reviewer opus "Review PR #92 head def5678"
want allow "single-digit PR first"                 code-reviewer opus "Review PR #7 at abc1234"
want deny  "single-digit PR again"                 code-reviewer opus "Review PR #7 at abc1234"
want allow "uppercase sha first"                   code-reviewer opus "Review pull/93 head ABC1234F"
want deny  "uppercase sha again"                   code-reviewer opus "Review pull/93 head abc1234f"
want allow "base sha before head sha: head wins"   code-reviewer opus "Review PR #94, base 1111aaa, head 2222bbb"
want allow "other head of PR 94 is a new review"   code-reviewer opus "Review PR #94 head 3333ccc"
want deny  "head 2222bbb of PR 94 again"           code-reviewer opus "Review PR #94 head 2222bbb"
# PR wordings: each is tracked (second identical review denied)
n=100
for w in "acme/app#N" "#N" "PR: #N" "PR-N" "PR #N" "PRs #N" "https://github.com/acme/app/pull/N" "pull request N"; do
  n=$((n + 1)); p="Review ${w//N/$n}"
  want allow "wording first: $w"                   code-reviewer opus "$p"
  want deny  "wording again: $w"                   code-reviewer opus "$p"
done
# key repo: the one named next to the PR, else the cwd origin, else "?"
want allow "acme/app#5 first"                      code-reviewer opus "Review acme/app#5"
want allow "same number, other repo, allowed"      code-reviewer opus "Review acme/other#5"
want deny  "acme/app#5 again"                      code-reviewer opus "Review acme/app#5"
want deny  "acme/other#5 again"                    code-reviewer opus "Review acme/other#5"
want deny  "acme/other PR #5 is the same key"      code-reviewer opus "Review acme/other PR #5"
want allow "name#N form tracked"                   code-reviewer opus "Review ainb-toolkit#228"
want deny  "name#N form again"                     code-reviewer opus "Review ainb-toolkit#228"
want allow "no repo named: unknown-repo PR #5"     code-reviewer opus "Review PR #5"
GITDIR="$TMP/acme-app/lane"; mkdir -p "$GITDIR"; git -C "$GITDIR" init -q; git -C "$GITDIR" remote add origin https://github.com/acme/app.git
want deny  "no repo named: cwd origin acme/app"    code-reviewer opus "Review PR #5" "$GITDIR"
# several PRs: the one nearest "review"; sha needs a letter
want allow "follow-up PR 65, review PR 66"         code-reviewer opus "Following up PR #65, now review PR #66"
want deny  "PR 66 is the one tracked"              code-reviewer opus "Review PR #66"
want allow "PR 65 was not tracked"                 code-reviewer opus "Review PR #65"
want allow "digit-only number is not a sha"        code-reviewer opus "Review PR #67 at 1700000001"
want deny  "so a later review of PR 67 is blocked" code-reviewer opus "Review PR #67 at 1700000002"
awk -F'\t' '$2 == "?#67" && $3 != "" { bad = 1 } END { exit bad }' "$CM_HOME/opus-reviews.tsv" && echo "ok   no sha recorded for a timestamp" || { echo "FAIL timestamp recorded as sha"; fail=1; }
want allow "word ending in at is not an intro"     code-reviewer opus "Review PR #62 format abc1234"
want deny  "fallback hex word is the sha"          code-reviewer opus "Review PR #62 abc1234"
# repo#N@sha: @ is an intro word, a new head is a new review
want allow "repo#N@sha first"                      code-reviewer opus "Review acme/app#7@abcdefa"
want allow "repo#N@sha new head"                   code-reviewer opus "Review acme/app#7@fedcbaa"
want deny  "repo#N@sha repeat"                     code-reviewer opus "Review acme/app#7@abcdefa"
want deny  "repo#N@sha new head repeat"            code-reviewer opus "Review acme/app#7@fedcbaa"
# an explicit PR beats a bare #N
want allow "PR 10 first"                           code-reviewer opus "Review PR #10"
want allow "issue #10 ignored, PR 11 keyed"        code-reviewer opus "Security review of issue #10 handling in PR #11"
want deny  "PR 11 is the keyed one"                code-reviewer opus "Review PR #11"
want allow "bare #N alone still tracked"           code-reviewer opus "Review #12"
want deny  "bare #N alone again"                   code-reviewer opus "Review #12"
# sha choice: a previous head is ignored, the nearest to the PR wins, a..b means b
want allow "PR 228 head b275e2c"                   code-reviewer opus "Review PR #228 head b275e2c"
want allow "previous head ignored, new head"       code-reviewer opus "Previous head b275e2c was reviewed. Re-review PR #228 at head bd170c3"
want allow "PR 231 head b275e2c"                   code-reviewer opus "Review PR #231 head b275e2c"
want allow "previous head nearer but ignored"      code-reviewer opus "Re-review PR #231, previous head b275e2c, new head bd170c3"
want deny  "new head again"                        code-reviewer opus "Review PR #228 at head bd170c3"
want allow "range a..b keys b"                     code-reviewer opus "Review PR #229 head 1111aaa..2222bbb"
want deny  "range b again"                         code-reviewer opus "Review PR #229 head 2222bbb"
want allow "nearest sha wins (far first)"          code-reviewer opus "At aaaa111 the build ran, then many unrelated words went by without any change at all. Review PR #230 head bbbb222"
want deny  "nearest sha is the keyed one"          code-reviewer opus "Review PR #230 head bbbb222"
# perf: oversized or reference-heavy prompts stay fast (bound is generous: this must not flake)
big() { # $1 = file holding the prompt; prints elapsed milliseconds (jq --rawfile: a 200 KB prompt exceeds argv limits)
  local s e; s="$(date +%s%N)"
  jq -n --rawfile p "$1" --arg w "$CWD" '{tool_name:"Agent",cwd:$w,tool_input:{subagent_type:"code-reviewer",model:"opus",description:"d",prompt:("Review " + $p)}}' | "$HOOK" >/dev/null
  e="$(date +%s%N)"; echo $(((e - s) / 1000000))
}
head -c 200000 /dev/zero | tr '\0' 'a' > "$TMP/p1"
head -c 20000 /dev/zero | tr '\0' 'a' > "$TMP/p2"
for i in $(seq 1 2000); do printf 'PR %d ' "$i"; done > "$TMP/p3"
for i in $(seq 1 22000); do printf '#%d ' "$i"; done > "$TMP/p4"
for f in p1 p2 p3 p4; do
  secs="$(big "$TMP/$f")"
  [ "$secs" -lt 2000 ] && echo "ok   perf $f: ${secs} ms" || { echo "FAIL perf $f: ${secs} ms"; fail=1; }
done
# stale lock: epoch 60 s old is taken over, a fresh one is not
mkdir "$CM_HOME/opus-reviews.tsv.lock.d"; printf '%s' "$(( $(date +%s) - 60 )).1" > "$CM_HOME/opus-reviews.tsv.lock.d/epoch"
want allow "stale lock taken over"                 code-reviewer opus "Review PR #63 head abc1234"
mkdir "$CM_HOME/opus-reviews.tsv.lock.d"; printf '%s' "$(( $(date +%s) - 5 )).1" > "$CM_HOME/opus-reviews.tsv.lock.d/epoch"
want allow "lock 5 s old taken over"               code-reviewer opus "Review PR #64 head abc1234"
want deny  "and that review was recorded"          code-reviewer opus "Review PR #64 head abc1234"
[ ! -d "$CM_HOME/opus-reviews.tsv.lock.d" ] && echo "ok   lock released" || { echo "FAIL lock left behind"; fail=1; }
# parallel spawn of one fresh review: exactly one wins (atomic lock; CM_TEST_LOCK_HOLD widens the window)
rm -f "$CM_HOME/opus-reviews.tsv"
for i in 1 2 3 4 5; do ( CM_TEST=1 CM_TEST_LOCK_HOLD=0.5 run code-reviewer opus "Review PR #95 head 4444ddd" > "$TMP/par$i" ) & done; wait
denied=0; for i in 1 2 3 4 5; do [ -s "$TMP/par$i" ] && denied=$((denied + 1)); done
[ "$denied" = 4 ] && echo "ok   parallel: 1 allowed, 4 denied" || { echo "FAIL parallel: $denied denied, wanted 4"; fail=1; }
[ "$(wc -l < "$CM_HOME/opus-reviews.tsv" | tr -d " ")" = 1 ] && echo "ok   ledger has one row" || { echo "FAIL ledger rows"; fail=1; }
# escapes and scope: the override works after a review was recorded
want allow "review PR 96 recorded"                 code-reviewer opus "Review PR #96 at abc1234"
want deny  "review PR 96 repeat denied"            code-reviewer opus "Review PR #96 at abc1234"
[ -z "$(CM_ALLOW_OPUS_REVIEW_AGAIN=1 run code-reviewer opus 'Review PR #96 at abc1234')" ] && echo "ok   allow: CM_ALLOW_OPUS_REVIEW_AGAIN=1" || { echo "FAIL review-again escape"; fail=1; }
[ -z "$(CM_ALLOW_OPUS_AGENT=1 run general-purpose opus 'survey')" ] && echo "ok   allow: CM_ALLOW_OPUS_AGENT=1" || { echo "FAIL opus-agent escape"; fail=1; }
want allow "outside the project"                   general-purpose opus "survey" /home/user/other-project
[ -z "$(jq -n --arg w "$CWD" '{tool_name:"Bash",cwd:$w,tool_input:{command:"ls"}}' | "$HOOK")" ] && echo "ok   allow: other tool" || { echo "FAIL other tool"; fail=1; }
[ -z "$(printf 'not json' | "$HOOK")" ] && echo "ok   allow: garbage input" || { echo "FAIL garbage input"; fail=1; }
# the deny output names the fix
out="$(run general-purpose opus 'survey')"
printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'model sonnet' && echo "ok   deny reason names the fix" || { echo "FAIL deny reason"; fail=1; }
exit $fail
