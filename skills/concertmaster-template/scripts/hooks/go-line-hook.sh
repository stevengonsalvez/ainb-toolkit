#!/usr/bin/env bash
# go-line-hook.sh: Claude Code PreToolUse hook (matcher: Bash) that stops an agent from typing the go line. The go line
# on the production approval thread is the human owner's act: the owner is the required reviewer on the production
# environment and no agent approves. An agent that writes "go" there has approved in the owner's name.
#
# Config (both required; either unset turns the hook off):
#   go_line.thread    the approval thread as `<repo>#<number>`, or just `<number>`
#   go_line.pattern   an extended regex: a comment body that matches it is a go line (matched case-insensitively
#                     against each quoted or `body=` piece of the command, trimmed), e.g. '^(go|approved|ship it)([ .!]|$)'
# Env CM_GO_LINE_THREAD and CM_GO_LINE_PATTERN win.
#
# Deny: a Bash command that comments on that thread (gh issue comment <n>, gh pr comment <n>, gh api .../issues/<n>/comments,
# .../pulls/<n>/comments, or scripts/cm-post.sh comment <repo> <n>) and carries a piece of text that matches the pattern.
# Allow: everything else, a session outside this project's checkouts, a payload that does not parse, no jq.
# Not seen (documented limits): a body read from a file or stdin (--body-file, -F body=@file, a heredoc) cannot be matched;
# scripts/cm-post.sh refuses a go line on the thread itself, so the supported path is closed even then. A person typing
# in a browser is the owner's own act and is never in scope of a hook.
# Exit code is always 0; the verdict is the JSON. Install: references/hooks-install.md.
set -u
input="$(cat 2>/dev/null || true)"
command -v jq >/dev/null 2>&1 || exit 0
[ "$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" = Bash ] || exit 0
event="$(printf '%s' "$input" | jq -r '.hook_event_name // empty' 2>/dev/null)"
[ "$event" = "" ] || [ "$event" = PreToolUse ] || exit 0
here="$(cd "$(dirname "$0")" && pwd)"
lib=""
for c in "$here/lib.sh" "$here/../lib.sh" "$HOME/.concertmaster/bin/lib.sh"; do [ -r "$c" ] && { lib="$c"; break; }; done
[ -n "$lib" ] || exit 0
# shellcheck source=SCRIPTDIR/../lib.sh
. "$lib" 2>/dev/null || exit 0
thread="${CM_GO_LINE_THREAD-$(cm_cfg .go_line.thread)}"
pattern="${CM_GO_LINE_PATTERN-$(cm_cfg .go_line.pattern)}"
[ -n "$thread" ] && [ -n "$pattern" ] || exit 0
num="${thread##*#}"
[[ $num =~ ^[1-9][0-9]*$ ]] || exit 0
echo x | grep -Eq -- "$pattern" 2>/dev/null; [ $? -le 1 ] || exit 0   # a pattern that does not compile turns the hook off, never blocks
cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)"
[ -n "$cmd" ] || exit 0
cm_in_project_scope "$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)" || exit 0

# does the command comment on the thread?
targets=0
printf '%s' "$cmd" | grep -Eq "(gh[[:space:]]+(issue|pr)[[:space:]]+comment[[:space:]]+(['\"]?)$num(['\"]?)([[:space:]]|\$))|(issues|pulls)/$num/comments|cm-post\.sh[[:space:]]+comment[[:space:]]+[A-Za-z0-9._-]+[[:space:]]+$num([[:space:]]|\$)" && targets=1
[ "$targets" = 1 ] || exit 0
# the pieces of text in the command: split on quotes, `=` and newlines, trim, and try each against the pattern
hit=0
while IFS= read -r piece; do
  piece="$(printf '%s' "$piece" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [ -n "$piece" ] || continue
  if printf '%s' "$piece" | grep -Eiq -- "$pattern"; then hit=1; break; fi
done < <(printf '%s\n' "$cmd" | tr "\"'=" '\n\n\n')
[ "$hit" = 1 ] || exit 0

reason="An agent may not type the go line on the approval thread ($thread). The owner is the required reviewer on the production environment and approves it themselves: no agent approves, in any wording. Post status or a request for the owner's go instead (scripts/cm-post.sh comment, text that is not the go line), and wait for the owner. If the owner asked for a go line to be typed for them, they type it."
jq -n --arg r "$reason" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
exit 0
