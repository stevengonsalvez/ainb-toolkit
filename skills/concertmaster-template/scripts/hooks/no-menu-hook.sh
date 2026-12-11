#!/usr/bin/env bash
# no-menu-hook.sh: Claude Code hook (PreToolUse, matcher AskUserQuestion) that enforces the owner rule "no menus: ask
# with a page, a safe default and a deadline, and carry on".
#
# Why: a question menu blocks the session until a human answers. An owner who is away leaves the lane idle for hours,
# and nothing is recorded. scripts/owner-ask.sh records the question with a default and a deadline, pages once, and the
# work goes on; the tick applies the default when the deadline passes.
#
# The rule for this hook is: when the tool is the question menu and the hook CANNOT DECIDE, it denies. A guard that
# fails open lets the menu through exactly when something is broken. So for the menu tool, a missing jq, a library that
# does not load, a config that does not parse, a malformed payload, a payload with no cwd, an escaped spelling of the tool name and an owner.asks value that is neither menu nor page all deny
# (exit 2, the reason on stderr). Any other tool is allowed without being parsed: the hook only looks for the menu tool's
# name in the raw payload, with grep (`"tool_name": "AskUserQuestion"`), so even a missing jq cannot block an unrelated tool.
#
# (Round 3: the menu tool is read from the top-level .tool_name with jq, and from every tool_name value without it.)
#
# Lanes never ask by menu (#247 P-T7): a session in this project's checkouts that is NOT the concertmaster's own worktree
# (worktrees.self_name, matched as a path component of the git top level of its cwd) is denied the menu whatever owner.asks
# says, with a reason that points at `cm:blocked` / `cm:ask` in its worktree comment (references/lanes.md common footer).
# hooks.lane_menus: allow turns this off (default deny). A payload with no cwd cannot be placed and keeps the old rule.
#
# Decided (no denial): owner.asks unset or `menu` in the concertmaster's own session, a session outside this project's
# checkouts (same scope test as the other hooks, cm_in_project_scope), and any event other than PreToolUse.
# Deny: owner.asks `page`, in this project's checkouts: exit 0 with the permissionDecision JSON, and exit 2 with the same
# reason on stderr when the JSON cannot be built.
#
# Install: references/hooks-install.md (section "The no-menu hook").
set -u
input="$(cat 2>/dev/null || true)"
# What is the menu tool? With jq: ONLY the top-level .tool_name (decoded), so a nested tool_name inside tool_input of another
# tool can neither hide the menu nor be mistaken for it, whatever the key order. Without jq the payload cannot be parsed, so
# every "tool_name" value anywhere in the text is read: if ANY of them is the menu tool, or holds a backslash escape that cannot
# be compared as text (AskUser\u0051uestion), the menu is possible and is denied. That refuses too much (an unrelated tool whose
# input carries a nested tool_name of the menu), never too little. A payload with no "tool_name" at all is not a tool call.
raw_menu=0
while IFS= read -r v; do
  case "$v" in AskUserQuestion|*\\*) raw_menu=1 ;; esac
done <<VALUES
$(printf '%s' "$input" | grep -oE '"tool_name"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' | sed -e 's/^"tool_name"[[:space:]]*:[[:space:]]*"//' -e 's/"$//')
VALUES

REASON_PAGE="A question menu is not allowed here (owner rule: no menus). Instead: scripts/owner-ask.sh add \"<the question>\" --default \"<the safe default>\" --deadline <minutes>. It records the ask, pages the owner once, and you carry on with the default in mind; when the deadline passes the tick prints \"apply default\" and the default is applied. Put the question, the safe default and the deadline in one page. Never wait on an answer."
cannot() { printf 'no-menu-hook: the question menu is denied because this hook cannot decide: %s\n' "$1" >&2; exit 2; }

if ! command -v jq >/dev/null 2>&1; then
  [ "$raw_menu" = 1 ] && cannot "jq is not installed (a tool_name in the payload is the menu tool or is escaped)"
  exit 0
fi
if ! tool="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)"; then
  [ "$raw_menu" = 1 ] && cannot "the payload is not JSON and it names the menu tool or an escaped tool name"
  exit 0
fi
[ "$tool" = AskUserQuestion ] || exit 0   # the top-level name, decoded: another tool (an escaped spelling too) ends here
event="$(printf '%s' "$input" | jq -r '.hook_event_name // empty' 2>/dev/null)"
[ "$event" = "" ] || [ "$event" = PreToolUse ] || exit 0

here="$(cd "$(dirname "$0")" && pwd)"
lib=""
for c in "$here/lib.sh" "$here/../lib.sh" "$HOME/.concertmaster/bin/lib.sh"; do [ -r "$c" ] && { lib="$c"; break; }; done
[ -n "$lib" ] || cannot "lib.sh was not found next to the hook"
# shellcheck source=SCRIPTDIR/../lib.sh
. "$lib" >/dev/null 2>&1 || cannot "lib.sh did not load"
type cm_cfg >/dev/null 2>&1 && type cm_in_project_scope >/dev/null 2>&1 || cannot "lib.sh is not the expected one"
[ "${CM_CFG_BROKEN:-0}" = 0 ] || cannot "the config could not be read"
mode="${CM_OWNER_ASKS-$(cm_cfg .owner.asks)}"
REASON_LANE="A question menu is not allowed in a lane session (owner rule: lanes never ask by menu; nobody watches a lane's pane). Instead set your worktree comment to cm:blocked <question, recommended option first> (or cm:ask), print the question with its options, and end your turn: the concertmaster reads it every tick."
# is_self <cwd>: the session runs in the concertmaster's own worktree
is_self() {
  local top self
  self="$(cm_cfg .worktrees.self_name concertmaster | tr '[:upper:]' '[:lower:]')"
  top="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$1")"
  case "/$(printf '%s' "$top" | tr '[:upper:]' '[:lower:]')/" in */"$self"/*) return 0 ;; esac
  return 1
}
case "$mode" in
  ""|menu)
    lcwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
    lm="${CM_LANE_MENUS-$(cm_cfg .hooks.lane_menus deny)}"
    if [ "$lm" != allow ] && [ -n "$lcwd" ] && cm_in_project_scope "$lcwd" && ! is_self "$lcwd"; then
      jq -n --arg r "$REASON_LANE" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}' \
        || { printf '%s\n' "$REASON_LANE" >&2; exit 2; }
    fi
    exit 0 ;;
  page) ;;
  *) cannot "owner.asks is '$mode' (menu or page)" ;;
esac

# Scope: this project's checkouts only (a global hook must not change other projects).
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
[ -n "$cwd" ] || cannot "the payload has no cwd, so the session cannot be placed inside or outside this project"
cm_in_project_scope "$cwd" || exit 0

if ! jq -n --arg r "$REASON_PAGE" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'; then
  printf '%s\n' "$REASON_PAGE" >&2; exit 2
fi
exit 0
