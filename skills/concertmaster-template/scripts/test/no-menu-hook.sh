#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # "A && ok || bad": ok never fails
# no-menu-hook.sh test: feeds tool calls to the hook as Claude Code does. The question-menu tool is refused with owner.asks
# set to page (the message points to owner-ask.sh) and allowed with it menu or unset. Fail closed: when the tool is the
# question menu and the hook cannot decide (no jq, no lib.sh, lib.sh that does not load, a config that does not parse, a
# truncated payload, an owner.asks value that is neither), it is DENIED with exit 2 and the reason on stderr. Unrelated
# tools stay allowed in each of those broken states. A session outside the project and a non-PreToolUse event are allowed.
#
#   scripts/test/no-menu-hook.sh        # exit 0 when every case passes
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
export CM_PATH_MATCH="/acme-app/" CM_ORG=acme
unset CM_OWNER_ASKS
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-nomenu.XXXXXX")" || exit 1
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
# a copy with no project config.yaml beside it, so lib.sh reads only the config this test names
mkdir -p "$ROOT/noproj/scripts/hooks"; cp "$SCRIPTS/lib.sh" "$ROOT/noproj/scripts/"; cp "$SCRIPTS/hooks/no-menu-hook.sh" "$ROOT/noproj/scripts/hooks/"
HOOK="$ROOT/noproj/scripts/hooks/no-menu-hook.sh"
export CM_HOME="$ROOT/home" HOME="$ROOT/h"; mkdir -p "$CM_HOME" "$HOME"
printf 'owner:\n  asks: page\n' > "$ROOT/page.yaml"
printf 'owner:\n  asks: menu\n' > "$ROOT/menu.yaml"
printf 'project:\n  name: x\n' > "$ROOT/unset.yaml"
printf 'owner:\n  asks: pgae\n' > "$ROOT/typo.yaml"
printf 'owner: [unclosed\n  asks: : :\n' > "$ROOT/broken.yaml"
CWD="/home/user/plugly/workspaces/acme-app/concertmaster"   # the concertmaster's own session (worktrees.self_name default)
LANE="/home/user/plugly/workspaces/acme-app/dev-sweeper"
payload() { jq -n --arg t "$1" --arg w "$2" --arg e "${3:-PreToolUse}" '{hook_event_name:$e,tool_name:$t,cwd:$w,tool_input:{questions:[{question:"which?"}]}}'; }
# a bin dir with the tools the hook needs and NO jq
mkdir -p "$ROOT/nojq"; for t in bash env cat grep sed tr dirname basename printf git head awk sort wc date id mktemp rm mkdir yq; do p="$(command -v "$t" 2>/dev/null)" && [ -n "$p" ] && ln -sf "$p" "$ROOT/nojq/$t"; done
verdict() { # stdin = payload; $1 = config; optional env via VERDICT_ENV; prints deny-json | deny-exit2 | allow
  local out rc err
  err="$ROOT/stderr.txt"
  out="$(CM_CONFIG="$1" "${HOOKRUN[@]}" 2>"$err")"; rc=$?
  if [ "$rc" = 2 ] && [ -s "$err" ] && [ -z "$out" ]; then echo deny-exit2
  elif [ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" = deny ]; then echo deny-json
  elif [ "$rc" = 0 ] && [ -z "$out" ]; then echo allow
  else echo "odd(rc=$rc)"; fi
}
HOOKRUN=("$HOOK")
want() { # $1 = expected, $2 = label, $3 = config, stdin = payload
  local got; got="$(verdict "$3")"
  # `payload | want ...` runs want in a subshell: a flag variable set there is lost, so a failure is also recorded in a file
  if [ "$got" = "$1" ]; then echo "ok   $1: $2"; else echo "FAIL want $1 got $got: $2"; fail=1; : > "$ROOT/failed"; fi
}
echo "--- decided"
payload AskUserQuestion "$CWD" | want deny-json  "menu tool, owner.asks page" "$ROOT/page.yaml"
payload AskUserQuestion "$CWD" | want allow      "menu tool, owner.asks menu" "$ROOT/menu.yaml"
payload AskUserQuestion "$CWD" | want allow      "menu tool, owner.asks unset" "$ROOT/unset.yaml"
payload Bash "$CWD"            | want allow      "another tool, owner.asks page" "$ROOT/page.yaml"
payload AskUserQuestion /home/user/other-project | want allow "menu tool, session outside the project" "$ROOT/page.yaml"
payload AskUserQuestion "$CWD" PostToolUse | want allow "menu tool, PostToolUse event" "$ROOT/page.yaml"
payload AskUserQuestion "$CWD" | CM_OWNER_ASKS=menu want allow "env CM_OWNER_ASKS=menu beats the config" "$ROOT/page.yaml"
echo "--- lanes never ask by menu (#247 P-T7)"
payload AskUserQuestion "$LANE" | want deny-json  "a lane session, owner.asks menu" "$ROOT/menu.yaml"
payload AskUserQuestion "$LANE" | want deny-json  "a lane session, owner.asks unset" "$ROOT/unset.yaml"
payload AskUserQuestion "$LANE" | want deny-json  "a lane session, owner.asks page" "$ROOT/page.yaml"
payload AskUserQuestion "$CWD/skills/x" | want allow "a subdirectory of the concertmaster's own worktree, owner.asks menu" "$ROOT/menu.yaml"
payload AskUserQuestion "$LANE" | CM_LANE_MENUS=allow want allow "hooks.lane_menus allow (env) turns the lane rule off" "$ROOT/menu.yaml"
printf 'owner:\n  asks: menu\nworktrees:\n  self_name: dev-sweeper\n' > "$ROOT/self.yaml"
payload AskUserQuestion "$LANE" | want allow      "worktrees.self_name names that session: it is the concertmaster" "$ROOT/self.yaml"
payload AskUserQuestion "$CWD" | want deny-json  "...and then the old concertmaster path is a lane" "$ROOT/self.yaml"
payload AskUserQuestion /home/user/other-project | want allow "a lane outside the project is never touched" "$ROOT/menu.yaml"
echo "--- cannot decide: the menu tool is denied (exit 2, reason on stderr)"
payload AskUserQuestion "$CWD" | want deny-exit2 "owner.asks is neither menu nor page" "$ROOT/typo.yaml"
payload AskUserQuestion "$CWD" | want deny-exit2 "the config does not parse" "$ROOT/broken.yaml"
printf '{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","cwd":"%s","tool_input":{"questions":[' "$CWD" | want deny-exit2 "a truncated payload that names the menu tool" "$ROOT/menu.yaml"
HOOKRUN=(env PATH="$ROOT/nojq" bash "$HOOK")
payload AskUserQuestion "$CWD" | want deny-exit2 "jq is not installed" "$ROOT/menu.yaml"
payload Bash "$CWD"            | want allow       "jq is not installed, but the tool is unrelated" "$ROOT/page.yaml"
HOOKRUN=("$HOOK")
mkdir -p "$ROOT/nolib/scripts/hooks"; cp "$SCRIPTS/hooks/no-menu-hook.sh" "$ROOT/nolib/scripts/hooks/"
HOOKRUN=("$ROOT/nolib/scripts/hooks/no-menu-hook.sh")
payload AskUserQuestion "$CWD" | want deny-exit2 "lib.sh is not beside the hook" "$ROOT/menu.yaml"
payload Bash "$CWD"            | want allow       "lib.sh is missing, but the tool is unrelated" "$ROOT/menu.yaml"
mkdir -p "$ROOT/badlib/scripts/hooks"; cp "$SCRIPTS/hooks/no-menu-hook.sh" "$ROOT/badlib/scripts/hooks/"; printf 'return 1\n' > "$ROOT/badlib/scripts/lib.sh"
HOOKRUN=("$ROOT/badlib/scripts/hooks/no-menu-hook.sh")
payload AskUserQuestion "$CWD" | want deny-exit2 "lib.sh does not load" "$ROOT/menu.yaml"
printf 'x=1\n' > "$ROOT/badlib/scripts/lib.sh"
payload AskUserQuestion "$CWD" | want deny-exit2 "lib.sh loads but is not the expected library" "$ROOT/menu.yaml"
HOOKRUN=("$HOOK")
echo "--- round 2 fix 3: no cwd, an escaped tool name, and an unrelated tool with no jq"
payload AskUserQuestion "$CWD" | jq -c 'del(.cwd)' | want deny-exit2 "the menu tool with NO cwd (the session cannot be placed)" "$ROOT/page.yaml"
payload AskUserQuestion "$CWD" | jq -c '.cwd = ""' | want deny-exit2 "the menu tool with an empty cwd" "$ROOT/page.yaml"
printf '{"hook_event_name":"PreToolUse","tool_name":"AskUser\\u0051uestion","cwd":"%s","tool_input":{}}' "$CWD" | want deny-json "an escaped spelling of the menu tool (AskUser\\u0051uestion), owner.asks page" "$ROOT/page.yaml"
HOOKRUN=(env PATH="$ROOT/nojq" bash "$HOOK")
printf '{"hook_event_name":"PreToolUse","tool_name":"AskUser\\u0051uestion","cwd":"%s","tool_input":{}}' "$CWD" | want deny-exit2 "an escaped spelling of the menu tool with no jq (cannot be decoded)" "$ROOT/menu.yaml"
jq -n --arg w "$CWD" '{hook_event_name:"PreToolUse",tool_name:"Bash",cwd:$w,tool_input:{command:"echo {\"tool_name\":\"AskUserQuestion\"}",tool_name:"AskUserQuestion"}}' | want deny-exit2 "no jq: a nested tool_name of the menu tool inside another tool's input is denied (ruled: refuses too much, never too little)" "$ROOT/page.yaml"
HOOKRUN=("$HOOK")
printf '{"hook_event_name":"PreToolUse","tool_name":"Ba\\u0073h","cwd":"%s","tool_input":{"command":"ls"}}' "$CWD" | want allow "an escaped spelling of an unrelated tool (Ba\\u0073h) with jq" "$ROOT/page.yaml"

echo "--- round 3 fix 1: decide on the top-level tool_name with jq, on ANY tool_name value without it, both key orders"
INFIRST_MENU='{"hook_event_name":"PreToolUse","tool_input":{"tool_name":"Bash","command":"ls"},"tool_name":"AskUserQuestion","cwd":"'"$CWD"'"}'
INFIRST_BASH='{"hook_event_name":"PreToolUse","tool_input":{"tool_name":"AskUserQuestion","command":"ls"},"tool_name":"Bash","cwd":"'"$CWD"'"}'
TOPFIRST_MENU='{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","tool_input":{"tool_name":"Bash"},"cwd":"'"$CWD"'"}'
TOPFIRST_BASH='{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"tool_name":"AskUserQuestion"},"cwd":"'"$CWD"'"}'
NESTED_ONLY_OTHER='{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"tool_name":"Read","command":"ls"},"cwd":"'"$CWD"'"}'
printf '%s' "$INFIRST_MENU"  | want deny-json "jq: tool_input first with a nested tool_name of another tool, then the top-level menu tool (the menu must not slip through)" "$ROOT/page.yaml"
printf '%s' "$TOPFIRST_MENU" | want deny-json "jq: the top-level menu tool first, a nested other tool_name after" "$ROOT/page.yaml"
printf '%s' "$INFIRST_BASH"  | want allow     "jq: tool_input first holding a nested menu name, the top-level tool is Bash (top level decides)" "$ROOT/page.yaml"
printf '%s' "$TOPFIRST_BASH" | want allow     "jq: top-level Bash first, a nested menu name after (top level decides)" "$ROOT/page.yaml"
HOOKRUN=(env PATH="$ROOT/nojq" bash "$HOOK")
printf '%s' "$INFIRST_MENU"  | want deny-exit2 "no jq: tool_input first with a nested other tool_name, then the top-level menu tool" "$ROOT/page.yaml"
printf '%s' "$TOPFIRST_MENU" | want deny-exit2 "no jq: the top-level menu tool first" "$ROOT/page.yaml"
printf '%s' "$INFIRST_BASH"  | want deny-exit2 "no jq: ANY tool_name value that is the menu denies, even a nested one with Bash on top (never too little)" "$ROOT/page.yaml"
printf '%s' "$TOPFIRST_BASH" | want deny-exit2 "no jq: the same with the nested menu name after" "$ROOT/page.yaml"
printf '%s' "$NESTED_ONLY_OTHER" | want allow "no jq: tool_name values that are none of them the menu tool, nor escaped, are allowed" "$ROOT/page.yaml"
printf '{"tool_input":{"tool_name":"Ba\\u0073h"},"tool_name":"Bash","cwd":"%s"}' "$CWD" | want deny-exit2 "no jq: ANY escaped tool_name value denies (it cannot be compared as text)" "$ROOT/page.yaml"
HOOKRUN=("$HOOK")

echo "--- unrelated input is never blocked"
[ "$(printf 'not json' | CM_CONFIG="$ROOT/page.yaml" "$HOOK" 2>/dev/null; echo "rc=$?")" = "rc=0" ] && echo "ok   garbage input that does not name the menu tool is allowed" || { echo "FAIL garbage input"; fail=1; }
echo "--- the refusal"
out="$(payload AskUserQuestion "$CWD" | CM_CONFIG="$ROOT/page.yaml" "$HOOK")"
printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'owner-ask.sh add' && echo "ok   the refusal points to owner-ask.sh" || { echo "FAIL refusal text"; fail=1; }
err="$(payload AskUserQuestion "$CWD" | CM_CONFIG="$ROOT/typo.yaml" "$HOOK" 2>&1 >/dev/null)"
printf '%s' "$err" | grep -q 'cannot decide' && echo "ok   a cannot-decide denial says why on stderr" || { echo "FAIL stderr reason"; fail=1; }
[ "$fail" = 0 ] && [ ! -e "$ROOT/failed" ]
