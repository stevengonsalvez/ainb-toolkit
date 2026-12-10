#!/usr/bin/env bash
# ready-gate-hook.sh: Claude Code PreToolUse hook (matcher: Bash) that refuses a raw ready call without a fresh, clean
# receipt from scripts/ready-gate.sh (references/ready-gate.md). The hard gate is in scripts/cm-post.sh ready; this hook
# closes the side door: `gh pr ready` typed straight into a shell.
#
# Deny: a Bash command that runs `gh pr ready <...>` (not `--undo`) or sends the GraphQL mutation
# markPullRequestReadyForReview, in a session inside this project's checkouts, when no receipt passes
# `scripts/ready-gate.sh --check`. Which receipt: the step in config ready_gate.hook_step (env CM_READY_HOOK_STEP wins); with
# none set, any step with a fresh clean receipt is enough.
# Allow: any other command or tool, a ready call with a passing receipt, `gh pr ready --undo`, a session outside the
# project, a payload that does not parse, no jq. A ready-gate.sh that cannot be found next to the hook is a refusal (the
# gate fails closed), and the reason says so.
# Not seen (documented limits): a ready call built inside a script file, a here-document or an alias; `cm:merge-ready` lines
# in a worktree comment (a candidate for a later hook).
# Exit code is always 0; the verdict is the JSON. Install: references/hooks-install.md.
set -u
input="$(cat 2>/dev/null || true)"
command -v jq >/dev/null 2>&1 || exit 0
[ "$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" = Bash ] || exit 0
event="$(printf '%s' "$input" | jq -r '.hook_event_name // empty' 2>/dev/null)"
[ "$event" = "" ] || [ "$event" = PreToolUse ] || exit 0
cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)"
[ -n "$cmd" ] || exit 0
is_ready=0
printf '%s' "$cmd" | grep -Eq '(^|[^A-Za-z0-9_-])gh[[:space:]]+pr[[:space:]]+ready([[:space:]]|$)' && ! printf '%s' "$cmd" | grep -Eq -- '--undo' && is_ready=1
printf '%s' "$cmd" | grep -q 'markPullRequestReadyForReview' && is_ready=1
[ "$is_ready" = 1 ] || exit 0
here="$(cd "$(dirname "$0")" && pwd)"
lib=""
for c in "$here/lib.sh" "$here/../lib.sh" "$HOME/.concertmaster/bin/lib.sh"; do [ -r "$c" ] && { lib="$c"; break; }; done
[ -n "$lib" ] || exit 0
# shellcheck source=SCRIPTDIR/../lib.sh
. "$lib" 2>/dev/null || exit 0
cm_in_project_scope "$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)" || exit 0

gate=""
for c in "$here/ready-gate.sh" "$here/../ready-gate.sh" "$HOME/.concertmaster/bin/ready-gate.sh"; do [ -x "$c" ] && { gate="$c"; break; }; done
deny() {
  jq -n --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}
[ -n "$gate" ] || deny "No ready call: scripts/ready-gate.sh was not found next to this hook, so the gate cannot be checked (it fails closed). Install it with the hook (references/hooks-install.md)."
step="${CM_READY_HOOK_STEP-$(cm_cfg .ready_gate.hook_step)}"
if [ -n "$step" ]; then
  "$gate" --check "$step" >/dev/null 2>&1 && exit 0
  deny "No ready call without a fresh, clean receipt for step '$step'. Run scripts/ready-gate.sh $step (pre-flight checks plus the staging versus production parity diff); fix what it reports; then call ready through scripts/cm-post.sh ready. See references/ready-gate.md."
fi
rdir="$CM_HOME/receipts"
for f in "$rdir"/*.json; do
  [ -f "$f" ] || continue
  s="$(basename "$f" .json)"
  "$gate" --check "$s" >/dev/null 2>&1 && exit 0
done
deny "No ready call without a fresh, clean receipt. Run scripts/ready-gate.sh <step> (pre-flight checks plus the staging versus production parity diff); fix what it reports; then call ready through scripts/cm-post.sh ready --step <step>. See references/ready-gate.md."
