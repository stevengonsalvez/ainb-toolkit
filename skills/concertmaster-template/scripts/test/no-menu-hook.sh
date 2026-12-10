#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # "A && ok || bad": ok never fails
# no-menu-hook.sh test: feeds tool calls to the hook as Claude Code does. The question-menu tool is refused with
# owner.asks set to page (the message points to owner-ask.sh) and allowed with it off, unset or set to menu; other
# tools, a session outside the project, an event other than PreToolUse and garbage input are always allowed.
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
export CM_HOME="$ROOT/home"; mkdir -p "$CM_HOME"
printf 'owner:\n  asks: page\n' > "$ROOT/page.yaml"
printf 'owner:\n  asks: menu\n' > "$ROOT/menu.yaml"
printf 'project:\n  name: x\n' > "$ROOT/unset.yaml"
CWD="/home/user/plugly/workspaces/acme-app/lane"
run() { # $1 = config, $2 = tool, $3 = cwd, $4 = event
  jq -n --arg t "$2" --arg w "$3" --arg e "${4:-PreToolUse}" '{hook_event_name:$e,tool_name:$t,cwd:$w,tool_input:{questions:[{question:"which?"}]}}' | CM_CONFIG="$1" "$HOOK"
}
want() { # $1 = deny|allow, $2 = label, then the run args
  local exp="$1" label="$2" out got=allow; shift 2
  out="$(run "$@")"
  [ -n "$out" ] && got=deny
  if [ "$got" = deny ] && [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" != deny ]; then got=malformed; fi
  if [ "$got" = "$exp" ]; then echo "ok   $exp: $label"; else echo "FAIL want $exp got $got: $label"; fail=1; fi
}
want deny  "menu tool with owner.asks page" "$ROOT/page.yaml" AskUserQuestion "$CWD"
want allow "menu tool with owner.asks menu" "$ROOT/menu.yaml" AskUserQuestion "$CWD"
want allow "menu tool with owner.asks unset" "$ROOT/unset.yaml" AskUserQuestion "$CWD"
want allow "another tool with owner.asks page" "$ROOT/page.yaml" Bash "$CWD"
want allow "menu tool, session outside the project" "$ROOT/page.yaml" AskUserQuestion /home/user/other-project
want allow "menu tool, PostToolUse event" "$ROOT/page.yaml" AskUserQuestion "$CWD" PostToolUse
out="$(CM_OWNER_ASKS=menu run "$ROOT/page.yaml" AskUserQuestion "$CWD")"
[ -z "$out" ] && echo "ok   allow: env CM_OWNER_ASKS=menu beats the config" || { echo "FAIL env override"; fail=1; }
out="$(CM_OWNER_ASKS=page run "$ROOT/unset.yaml" AskUserQuestion "$CWD")"
[ -n "$out" ] && echo "ok   deny: env CM_OWNER_ASKS=page beats the config" || { echo "FAIL env override page"; fail=1; }
[ -z "$(printf 'not json' | CM_CONFIG="$ROOT/page.yaml" "$HOOK")" ] && echo "ok   garbage input allowed" || { echo "FAIL garbage input"; fail=1; }
out="$(run "$ROOT/page.yaml" AskUserQuestion "$CWD")"
printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'owner-ask.sh add' && echo "ok   the refusal points to owner-ask.sh" || { echo "FAIL refusal text"; fail=1; }
exit $fail
