#!/usr/bin/env bash
# go-line-hook.sh: Claude Code PreToolUse hook (matcher: Bash) that stops an agent from typing the go line. The go line on the
# production approval thread is the human owner's act: the owner is the required reviewer on the production environment and no
# agent approves. An agent that writes "go" there has approved in the owner's name.
#
# Config (both required; either unset turns the hook off):
#   go_line.thread    the approval thread as `<repo>#<number>`, or just `<number>` (then the repository is github.main_repo)
#   go_line.pattern   an extended regex: a comment body that matches it is a go line (matched case-insensitively against the body,
#                     trimmed), e.g. '^(go|approved|ship it)([ .!]|$)'
# Env CM_GO_LINE_THREAD and CM_GO_LINE_PATTERN win.
#
# THE RULE. A comment whose target is the approval thread, or that cannot be shown to be ANOTHER thread, is allowed only when its body
# is readable inline in the command and is not a go line. A body from a file (--body-file, -F body=@file), from stdin (-F body=@-,
# --body-file -), a here-document, a variable or substitution, or no body at all (an editor), and a GraphQL comment, are DENIED with a
# pointer to `scripts/cm-post.sh comment`, which reads and checks the body itself and refuses a go line on the thread.
# A comment is shown to be another thread when its number is known and is not the thread's, or its repository is known and is not the
# thread's. The command is read with scripts/hooks/cmd-parse.py (the same reader the ready-gate hook uses): `gh issue|pr comment`, `gh
# api .../issues|pulls/<n>/comments` with a write, the URL form, -R/--repo before or after the subcommand, quoted and unquoted bodies.
# The repository is the -R flag, the URL or the API path, else the origin of the session's checkout, matched against the thread's.
#
# Fails closed for a command that can post a comment: a payload that does not parse, a missing lib.sh, cmd-parse.py or python3, no jq,
# or a command the hook cannot read (a compound command, a pipe, a substitution) is DENIED (exit 2, reason on stderr). Without jq only a
# command that can post is denied (gh issue|pr comment, gh api with a write, addComment, cm-post.sh); a read of a comments path passes.
# Allowed: everything else, and `scripts/cm-post.sh comment` as one simple command (the helper does the checking).
# Not seen: a go line built inside a script file or an alias. Exit code is 0 or 2; the verdict is the JSON or stderr. Install:
# references/hooks-install.md.
set -u
input="$(cat 2>/dev/null || true)"
deny_hard() { printf 'go-line-hook: a comment command is denied because this hook cannot decide: %s\n' "$1" >&2; exit 2; }
POST_RE='gh([^|;&]*[[:space:]])?(issue|pr)[[:space:]]+comment|addComment|cm-post\.sh|gh([^|;&]*[[:space:]])?api[^|;&]*([[:space:]]-X[[:space:]]*(POST|PUT|PATCH)|--method|[[:space:]]-[fF][[:space:]=]|--(raw-)?field|--input)'
printf '%s' "$input" | grep -Eq "$POST_RE" || exit 0
command -v jq >/dev/null 2>&1 || deny_hard "jq is not installed (a command that can post a comment was found)"
tool="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" || deny_hard "the payload is not JSON"
[ "$tool" = Bash ] || exit 0
event="$(printf '%s' "$input" | jq -r '.hook_event_name // empty' 2>/dev/null)"
[ "$event" = "" ] || [ "$event" = PreToolUse ] || exit 0
cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)"
[ -n "$cmd" ] || exit 0
printf '%s' "$cmd" | grep -Eq "$POST_RE" || exit 0

here="$(cd "$(dirname "$0")" && pwd)"
find_one() { local c; for c in "$@"; do [ -r "$c" ] && { printf '%s' "$c"; return 0; }; done; return 1; }
lib="$(find_one "$here/lib.sh" "$here/../lib.sh" "$HOME/.concertmaster/bin/lib.sh")" || deny_hard "lib.sh was not found next to the hook"
# shellcheck source=SCRIPTDIR/../lib.sh
. "$lib" >/dev/null 2>&1 || deny_hard "lib.sh did not load"
type cm_cfg >/dev/null 2>&1 && type cm_org_slug >/dev/null 2>&1 || deny_hard "lib.sh is not the expected one"
[ "${CM_CFG_BROKEN:-0}" = 0 ] || deny_hard "the config could not be read"
thread="${CM_GO_LINE_THREAD-$(cm_cfg .go_line.thread)}"
pattern="${CM_GO_LINE_PATTERN-$(cm_cfg .go_line.pattern)}"
[ -n "$thread" ] && [ -n "$pattern" ] || exit 0          # the go-line rule is not configured: nothing to guard
tnum="${thread##*#}"; trepo="${thread%#*}"; [ "$trepo" = "$thread" ] && trepo="$CM_REPO"
[[ $tnum =~ ^[1-9][0-9]*$ ]] || deny_hard "go_line.thread '$thread' is not <repo>#<number>"
echo x | grep -Eq -- "$pattern" 2>/dev/null; [ $? -le 1 ] || deny_hard "go_line.pattern does not compile"
parser="$(find_one "$here/cmd-parse.py" "$HOME/.concertmaster/bin/cmd-parse.py")" || deny_hard "cmd-parse.py was not found next to the hook"
command -v python3 >/dev/null 2>&1 || deny_hard "python3 is not installed, so the command cannot be read"
parsed="$(printf '%s' "$cmd" | python3 -I "$parser" 2>/dev/null)" || deny_hard "the command could not be read"
pj() { printf '%s' "$parsed" | jq -r "$1" 2>/dev/null; }
simple="$(pj '.simple')"; kind="$(pj '.kind')"; prog="$(pj '.prog')"
POINT="Post it with scripts/cm-post.sh comment <repo> <number> <text | ->: it reads and checks the body and refuses a go line on the approval thread. The owner types the go line; no agent does."
if [ "$simple" != true ]; then
  # the words that can post are there, but the command is a compound the hook cannot read; another program's text that merely holds them is not
  [ "$prog" = other ] && [ "$simple" = true ] && exit 0
  deny_hard "a comment command must be ONE plain command (no && ; | substitution or here-document) so its target and body can be read. $POINT"
fi
case "$kind" in
  cm-post-comment) exit 0 ;;                                   # the helper checks the body itself and refuses a go line on the thread
  none) [ "$prog" = other ] && exit 0; deny_hard "the command could not be classified. $POINT" ;;
  graphql) [ "$(pj '.posts')" = true ] && deny_hard "a GraphQL comment cannot be tied to a thread or its body read. $POINT"; exit 0 ;;
  api-comment) [ "$(pj '.posts')" = true ] || exit 0 ;;      # a read of a comments path is not a post
  comment) ;;
  *) exit 0 ;;
esac

# the target: shown to be ANOTHER thread, or the approval thread, or unknown (which counts as the thread)
num="$(pj '.number')"; repo="$(pj '.repo')"; unknown="$(pj '.unknown')"
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
if [ -z "$repo" ] && [ -n "$cwd" ]; then
  repo="$(git -C "$cwd" remote get-url origin 2>/dev/null | { read -r u; cm_org_slug "$u" 2>/dev/null; })"
  [ -n "$repo" ] || repo="$(git -C "$cwd" remote get-url origin 2>/dev/null | sed -e 's#^.*github\.com[:/]##' -e 's#\.git$##')"
fi
[[ $repo =~ ^[A-Za-z0-9._/-]*$ ]] || repo=""   # a repository given as a variable or substitution is not known
other=0
if [ "$unknown" = false ] && [ -n "$num" ] && [ "$num" != "$tnum" ]; then other=1; fi
if [ -n "$repo" ]; then
  r="$repo"; case "$r" in */*) ro="${r%%/*}"; rn="${r#*/}" ;; *) ro="$CM_ORG"; rn="$r" ;; esac
  if [ "$(cm_lower "$ro/$rn")" != "$(cm_lower "$CM_ORG/$trepo")" ]; then other=1; fi
fi
[ "$other" = 1 ] && exit 0

# the approval thread, or a target that cannot be shown to be another thread: the body must be readable inline and must not be a go line
bkind="$(pj '.body.kind')"
[ "$bkind" = inline ] || deny_hard "the comment body is not readable inline in the command (from a file, stdin, a here-document, a variable, or an editor), and the target is the approval thread $thread or cannot be shown to be another thread. $POINT"
body="$(pj '.body.text' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
if printf '%s' "$body" | grep -Eiq -- "$pattern"; then
  reason="An agent may not type the go line on the approval thread ($thread). The owner is the required reviewer on the production environment and approves it themselves: no agent approves, in any wording. $POINT"
  jq -n --arg r "$reason" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}' || deny_hard "$reason"
fi
exit 0
