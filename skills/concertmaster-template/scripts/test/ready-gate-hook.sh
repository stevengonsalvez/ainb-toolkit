#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # the command texts below are data, not shell
# ready-gate-hook.sh test: `gh pr ready` and the GraphQL ready mutation are refused with no receipt, a red receipt or a
# stale one, and allowed with a fresh clean receipt (any step, or the configured hook_step only); `--undo`, other commands,
# other tools, a session outside the project and garbage input are allowed; a hook with no ready-gate.sh beside it refuses.
# Touches nothing outside a mktemp dir.
#
#   scripts/test/ready-gate-hook.sh        # exit 0 when every case passes
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
fail=0
export CM_PATH_MATCH="/acme-app/" CM_ORG=acme
unset CM_READY_HOOK_STEP CM_NOW
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-readyhook.XXXXXX")" || exit 1
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
mkdir -p "$ROOT/noproj/scripts/hooks"
cp "$SCRIPTS/lib.sh" "$SCRIPTS/ready-gate.sh" "$ROOT/noproj/scripts/"; cp "$SCRIPTS/hooks/ready-gate-hook.sh" "$ROOT/noproj/scripts/hooks/"
HOOK="$ROOT/noproj/scripts/hooks/ready-gate-hook.sh"
export CM_HOME="$ROOT/home" HOME="$ROOT/h"; mkdir -p "$CM_HOME/receipts" "$HOME"
cp "$HERE/fixtures/config.test.yaml" "$ROOT/plain.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'ready_gate:\n  hook_step: cutover\n'; } > "$ROOT/step.yaml"
CWD="/home/user/plugly/workspaces/acme-app/lane"
run() { # $1 = config, $2 = tool, $3 = command, $4 = cwd, $5 = hook path
  jq -n --arg t "$2" --arg c "$3" --arg w "${4:-$CWD}" '{hook_event_name:"PreToolUse",tool_name:$t,cwd:$w,tool_input:{command:$c}}' | CM_CONFIG="$1" "${5:-$HOOK}" 2>/dev/null
}
want() { # $1 = deny|allow, $2 = config, $3 = command, $4 = tool, $5 = cwd, $6 = hook
  local out got=allow
  out="$(run "$2" "${4:-Bash}" "$3" "${5:-}" "${6:-}")"
  [ -n "$out" ] && got=deny
  if [ "$got" = deny ] && [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" != deny ]; then got=malformed; fi
  if [ "$got" = "$1" ]; then echo "ok   $1: $3 ($2)"; else echo "FAIL want $1 got $got: $3 ($2)"; fail=1; fi
}
receipt() { # $1 = step, $2 = clean, $3 = age in seconds
  jq -n --arg s "$1" --argjson c "$2" --argjson at "$(( $(date +%s) - $3 ))" '{step: $s, at: $at, clean: $c, checks: [], parity: {ok: $c, lines: []}}' > "$CM_HOME/receipts/$1.json"
}
P="$ROOT/plain.yaml"; S="$ROOT/step.yaml"
echo "--- no receipt"
want deny  "$P" 'gh pr ready 12'
want deny  "$P" 'cd repo && gh pr ready'
want deny  "$P" 'gh api graphql -f query="mutation { markPullRequestReadyForReview(input: {pullRequestId: \"x\"}) { clientMutationId } }"'
want allow "$P" 'gh pr ready 12 --undo'
want allow "$P" 'gh pr view 12'
want allow "$P" 'echo already ready'
want allow "$P" 'gh pr ready 12' Read
want allow "$P" 'gh pr ready 12' Bash /home/user/other-project
echo "--- red and stale receipts"
receipt cutover false 10
want deny  "$P" 'gh pr ready 12'
receipt cutover true 7200
want deny  "$P" 'gh pr ready 12'
echo "--- a fresh clean receipt"
receipt cutover true 10
want allow "$P" 'gh pr ready 12'
want allow "$P" 'gh api graphql -f query="mutation { markPullRequestReadyForReview(input: {}) { clientMutationId } }"'
want allow "$S" 'gh pr ready 12'
rm -f "$CM_HOME/receipts/cutover.json"; receipt other true 10
want allow "$P" 'gh pr ready 12'
want deny  "$S" 'gh pr ready 12'
out="$(CM_READY_HOOK_STEP=other run "$S" Bash 'gh pr ready 12')"
[ -z "$out" ] && echo "ok   allow: env CM_READY_HOOK_STEP=other beats the config" || { echo "FAIL env step"; fail=1; }
echo "--- fails closed: no jq, no cwd"
mkdir -p "$ROOT/nojq"; for t in bash env cat grep sed tr dirname basename printf git head awk sort wc date id mktemp rm mkdir yq; do p="$(command -v "$t" 2>/dev/null)" && [ -n "$p" ] && ln -sf "$p" "$ROOT/nojq/$t"; done
nojq() { jq -n --arg c "$1" --arg w "$CWD" '{hook_event_name:"PreToolUse",tool_name:"Bash",cwd:$w,tool_input:{command:$c}}' | CM_CONFIG="$P" env PATH="$ROOT/nojq" bash "$HOOK" 2>"$ROOT/err.txt"; echo "rc=$?"; }
receipt cutover true 10
[ "$(nojq 'gh pr ready 12')" = "rc=2" ] && grep -q "jq is not installed" "$ROOT/err.txt" && echo "ok   deny: no jq, gh pr ready (even with a fresh receipt: it cannot be checked)" || { echo "FAIL no jq ready"; fail=1; }
[ "$(nojq 'gh api graphql -f query=mutation{markPullRequestReadyForReview}')" = "rc=2" ] && echo "ok   deny: no jq, the ready mutation" || { echo "FAIL no jq mutation"; fail=1; }
[ "$(nojq 'gh pr ready 12 --undo')" = "rc=0" ] && [ "$(nojq 'gh pr view 12')" = "rc=0" ] && echo "ok   allow: no jq, --undo and an unrelated command" || { echo "FAIL no jq allow"; fail=1; }
nocwd="$(jq -n '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:"gh pr ready 12"}}' | CM_CONFIG="$P" "$HOOK" 2>"$ROOT/err2.txt"; echo "rc=$?")"
[ "$nocwd" = "rc=2" ] && grep -q "no cwd" "$ROOT/err2.txt" && echo "ok   deny: gh pr ready with no cwd (cannot be placed), even with a fresh receipt" || { echo "FAIL no cwd: $nocwd"; fail=1; }
echo "--- fails closed, garbage"
mkdir -p "$ROOT/bare/scripts/hooks"; cp "$SCRIPTS/lib.sh" "$ROOT/bare/scripts/"; cp "$SCRIPTS/hooks/ready-gate-hook.sh" "$ROOT/bare/scripts/hooks/"
want deny  "$P" 'gh pr ready 12' Bash "" "$ROOT/bare/scripts/hooks/ready-gate-hook.sh"
[ -z "$(printf 'not json' | CM_CONFIG="$P" "$HOOK" 2>/dev/null)" ] && echo "ok   garbage input allowed" || { echo "FAIL garbage"; fail=1; }
rm -f "$CM_HOME"/receipts/*.json
out="$(run "$P" Bash 'gh pr ready 12')"
printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'scripts/ready-gate.sh' && echo "ok   the refusal points to ready-gate.sh" || { echo "FAIL refusal text"; fail=1; }
exit $fail
