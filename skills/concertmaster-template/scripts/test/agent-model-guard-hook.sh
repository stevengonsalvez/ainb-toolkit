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
CWD="${CWD:-/home/user/orca/workspaces/acme-app/lane}"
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
# stale lock: epoch 60 s old is taken over, a fresh one is not
mkdir "$CM_HOME/opus-reviews.tsv.lock.d"; printf '%s' "$(( $(date +%s) - 60 )).1" > "$CM_HOME/opus-reviews.tsv.lock.d/epoch"
want allow "stale lock taken over"                 code-reviewer opus "Review PR #63 head abc1234"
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
[ -z "$(CM_ALLOW_OPUS_AGENT=1 run general-purpose opus 'survey')" ] && echo "ok   allow: CM_ALLOW_OPUS_AGENT=1" || { echo "FAIL opus-agent escape"; fail=1; }
want allow "outside the project"                   general-purpose opus "survey" /home/user/other-project
[ -z "$(jq -n --arg w "$CWD" '{tool_name:"Bash",cwd:$w,tool_input:{command:"ls"}}' | "$HOOK")" ] && echo "ok   allow: other tool" || { echo "FAIL other tool"; fail=1; }
[ -z "$(printf 'not json' | "$HOOK")" ] && echo "ok   allow: garbage input" || { echo "FAIL garbage input"; fail=1; }
# the deny output names the fix
out="$(run general-purpose opus 'survey')"
printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'model sonnet' && echo "ok   deny reason names the fix" || { echo "FAIL deny reason"; fail=1; }
exit $fail
