#!/usr/bin/env bash
# no-menu-hook.sh: Claude Code hook (PreToolUse, matcher AskUserQuestion) that enforces the owner rule "no menus: ask
# with a page, a safe default and a deadline, and carry on".
#
# Why: a question menu blocks the session until a human answers. An owner who is away leaves the lane idle for hours,
# and nothing is recorded. scripts/owner-ask.sh records the question with a default and a deadline, pages once, and the
# work goes on; the tick applies the default when the deadline passes.
#
# Deny: tool AskUserQuestion, when config owner.asks (env CM_OWNER_ASKS wins) is `page`, for a session inside this
# project's checkouts (same scope as msg-guard-hook.sh: worktrees.path_match, or a git origin in github.org).
# Allow: any other tool, owner.asks unset or any other value (`menu`), a session outside the project, a payload that does
# not parse, a missing jq. Exit code is always 0; the verdict is the JSON.
#
# Install: references/hooks-install.md (section "The no-menu hook").
set -u
input="$(cat 2>/dev/null || true)"
command -v jq >/dev/null 2>&1 || exit 0
tool="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)"
[ "$tool" = AskUserQuestion ] || exit 0
event="$(printf '%s' "$input" | jq -r '.hook_event_name // empty' 2>/dev/null)"
[ "$event" = "" ] || [ "$event" = PreToolUse ] || exit 0
here="$(cd "$(dirname "$0")" && pwd)"
lib=""
for c in "$here/lib.sh" "$here/../lib.sh" "$HOME/.concertmaster/bin/lib.sh"; do [ -r "$c" ] && { lib="$c"; break; }; done
[ -n "$lib" ] || exit 0
# shellcheck source=SCRIPTDIR/../lib.sh
. "$lib" 2>/dev/null || exit 0
mode="${CM_OWNER_ASKS-$(cm_cfg .owner.asks)}"
[ "$mode" = page ] || exit 0

# Scope: this project's checkouts only (a global hook must not change other projects).
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
in_scope=0
if [ -n "${CM_PATH_MATCH:-}" ] && [ -n "$cwd" ]; then
  shopt -s nocasematch
  [[ "$cwd/" =~ $CM_PATH_MATCH ]] && in_scope=1
  shopt -u nocasematch
fi
if [ "$in_scope" = 0 ] && [ -n "$cwd" ] && [ -d "$cwd" ] && command -v git >/dev/null 2>&1; then
  url="$(git -C "$cwd" remote get-url origin 2>/dev/null || true)"
  if [ -n "$url" ] && cm_org_slug "$url" >/dev/null 2>&1; then in_scope=1; fi
fi
[ "$in_scope" = 1 ] || exit 0

reason="A question menu is not allowed here (owner rule: no menus). Instead: scripts/owner-ask.sh add \"<the question>\" --default \"<the safe default>\" --deadline <minutes>. It records the ask, pages the owner once, and you carry on with the default in mind; when the deadline passes the tick prints \"apply default\" and the default is applied. Put the question, the safe default and the deadline in one page. Never wait on an answer."
jq -n --arg r "$reason" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
exit 0
