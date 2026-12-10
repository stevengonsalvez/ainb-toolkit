#!/usr/bin/env bash
# ready-gate-hook.sh: Claude Code PreToolUse hook (matcher: Bash) that refuses a raw ready call without a fresh, clean receipt from
# scripts/ready-gate.sh (references/ready-gate.md) FOR THAT PULL REQUEST AT ITS CURRENT HEAD. The hard gate is in scripts/cm-post.sh
# ready; this hook closes the side door: `gh pr ready` typed straight into a shell.
#
# A command that may be a ready call is read with scripts/hooks/cmd-parse.py (the same reader the go-line hook uses). The rule:
# a ready call passes only when the hook can read it AND can show it has a receipt; every doubt is a denial (exit 2, reason on
# stderr, or the permissionDecision JSON for a plain missing receipt).
#   Allowed: any command that is not a ready call; `gh pr ready --undo` as ONE simple command that carries --undo as its own
#   argument; a ready call for a repository of another organisation; a ready call whose repo, number and current head have a fresh
#   clean receipt (the step in config ready_gate.hook_step, env CM_READY_HOOK_STEP wins; with none set, any step).
#   Denied: a ready call that is not one simple command (`cd x && gh pr ready 5`, a pipe, a substitution, a here-document); a target
#   that is not a plain number or a pull request URL (no argument, a variable, a branch name); `-R o/r` before or after `pr`, the URL
#   form and the plain form are all read; the GraphQL ready mutation; a payload that does not parse, a missing lib.sh, cmd-parse.py,
#   python3 or ready-gate.sh, an unreadable head: the hook cannot decide, so it denies. The head is read from gh by ready-gate.sh,
#   never taken from the command.
# Not seen: a ready call built inside a script file or an alias. Install: references/hooks-install.md.
set -u
input="$(cat 2>/dev/null || true)"
deny_hard() { printf 'ready-gate-hook: a ready call is denied: %s\n' "$1" >&2; exit 2; }
# only text that can hold a ready call is this hook's business (a raw read: no jq needed, so a broken install cannot let one through)
printf '%s' "$input" | grep -Eq 'gh([^|;&]*[[:space:]])?pr[[:space:]]([^|;&]*[[:space:]])?ready|markPullRequestReadyForReview' || exit 0
command -v jq >/dev/null 2>&1 || deny_hard "jq is not installed, so the call cannot be read"
tool="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" || deny_hard "the payload is not JSON"
[ "$tool" = Bash ] || exit 0
event="$(printf '%s' "$input" | jq -r '.hook_event_name // empty' 2>/dev/null)"
[ "$event" = "" ] || [ "$event" = PreToolUse ] || exit 0
cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)"
[ -n "$cmd" ] || exit 0
printf '%s' "$cmd" | grep -Eq 'gh([^|;&]*[[:space:]])?pr[[:space:]]([^|;&]*[[:space:]])?ready|markPullRequestReadyForReview' || exit 0

here="$(cd "$(dirname "$0")" && pwd)"
find_one() { local c; for c in "$@"; do [ -r "$c" ] && { printf '%s' "$c"; return 0; }; done; return 1; }
lib="$(find_one "$here/lib.sh" "$here/../lib.sh" "$HOME/.concertmaster/bin/lib.sh")" || deny_hard "lib.sh was not found next to the hook"
# shellcheck source=SCRIPTDIR/../lib.sh
. "$lib" >/dev/null 2>&1 || deny_hard "lib.sh did not load"
type cm_cfg >/dev/null 2>&1 && type cm_org_slug >/dev/null 2>&1 || deny_hard "lib.sh is not the expected one"
[ "${CM_CFG_BROKEN:-0}" = 0 ] || deny_hard "the config could not be read"
parser="$(find_one "$here/cmd-parse.py" "$HOME/.concertmaster/bin/cmd-parse.py")" || deny_hard "cmd-parse.py was not found next to the hook"
command -v python3 >/dev/null 2>&1 || deny_hard "python3 is not installed, so the command cannot be read"
gate=""; for c in "$here/ready-gate.sh" "$here/../ready-gate.sh" "$HOME/.concertmaster/bin/ready-gate.sh"; do [ -x "$c" ] && { gate="$c"; break; }; done
[ -n "$gate" ] || deny_hard "ready-gate.sh was not found next to this hook, so the gate cannot be checked (it fails closed); install it with the hook"

printf '%s' "$cmd" | grep -q 'markPullRequestReadyForReview' && deny_hard "the GraphQL ready mutation cannot be tied to a pull request here; use scripts/cm-post.sh ready --step <step>"
parsed="$(printf '%s' "$cmd" | python3 -I "$parser" 2>/dev/null)" || deny_hard "the command could not be read"
pj() { printf '%s' "$parsed" | jq -r "$1" 2>/dev/null; }
simple="$(pj '.simple')"; kind="$(pj '.kind')"
if [ "$simple" != true ] || [ "$kind" != ready ]; then
  # the words are there but this is not one plain `gh pr ready`: either it is another command that merely mentions them (a first word
  # that is not gh, in one simple command), or it is a compound the hook cannot read
  [ "$simple" = true ] && [ "$(pj '.prog')" = other ] && exit 0
  deny_hard "a ready call must be ONE plain command (no && ; | substitution or here-document), so that its pull request can be read. Use scripts/cm-post.sh ready --step <step> <repo> <number> <text>"
fi
[ "$(pj '.undo')" = true ] && exit 0
[ "$(pj '.unknown')" = false ] || deny_hard "the pull request is not a plain number or a pull request URL (no argument, a variable or a branch name). Use scripts/cm-post.sh ready --step <step> <repo> <number> <text>"
num="$(pj '.number')"; repo="$(pj '.repo')"
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
org="$CM_ORG"
if [ -n "$repo" ]; then
  case "$repo" in */*) org="${repo%%/*}"; repo="${repo#*/}" ;; esac
else
  [ -n "$cwd" ] || deny_hard "the payload has no cwd and the command names no repository, so the pull request cannot be placed"
  slug="$(git -C "$cwd" remote get-url origin 2>/dev/null | { read -r u; cm_org_slug "$u" 2>/dev/null; })"
  if [ -z "$slug" ]; then
    # not a repository of this project's organisation: another project's ready call, not this hook's business, unless the checkout
    # is inside this project's paths and its origin cannot be read, which cannot be decided
    cm_in_project_scope "$cwd" && deny_hard "the repository of the current directory cannot be read, so the pull request cannot be placed"
    exit 0
  fi
  org="${slug%%/*}"; repo="${slug#*/}"
fi
[ "$(cm_lower "$org")" = "$(cm_lower "$CM_ORG")" ] || exit 0   # another organisation's pull request: not this project's gate
[[ $repo =~ ^[A-Za-z0-9._-]+$ ]] && [[ $num =~ ^[1-9][0-9]*$ ]] || deny_hard "the repository or number is not a plain name"

step="${CM_READY_HOOK_STEP-$(cm_cfg .ready_gate.hook_step)}"
if [ -n "$step" ]; then
  "$gate" --check "$step" --repo "$repo" --pr "$num" >/dev/null 2>&1 && exit 0
  why="a fresh, clean receipt for step '$step'"
else
  ks="$(printf '%s' "$CM_ORG/$repo#$num" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n-' '_')"
  for f in "$CM_HOME"/receipts/*."$ks".json; do
    [ -f "$f" ] || continue
    s="$(basename "$f" ".$ks.json")"
    "$gate" --check "$s" --repo "$repo" --pr "$num" >/dev/null 2>&1 && exit 0
  done
  why="a fresh, clean receipt"
fi
reason="No ready call without $why for $CM_ORG/$repo#$num at its current head. Run scripts/ready-gate.sh <step> --repo $repo --pr $num (pre-flight checks plus the staging versus production parity diff); fix what it reports; then call ready through scripts/cm-post.sh ready --step <step> $repo $num <text>. See references/ready-gate.md."
jq -n --arg r "$reason" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}' || deny_hard "$reason"
exit 0
