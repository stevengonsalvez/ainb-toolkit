#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016,SC2015  # check bodies are single-quoted on purpose; "A && ok || bad": ok never fails
# go-line-hook.sh test: a Bash command that comments on the approval thread (go_line.thread) with text matching
# go_line.pattern is refused; the same text on another thread, status text on the thread, other tools, a session outside
# the project, and a config with no thread or no pattern are allowed. Touches nothing outside a mktemp dir.
#
#   scripts/test/go-line-hook.sh        # exit 0 when every case passes
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
fail=0
export CM_PATH_MATCH="/acme-app/" CM_ORG=acme
unset CM_GO_LINE_THREAD CM_GO_LINE_PATTERN
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-goline.XXXXXX")" || exit 1
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
mkdir -p "$ROOT/noproj/scripts/hooks"; cp "$SCRIPTS/lib.sh" "$ROOT/noproj/scripts/"; cp "$SCRIPTS/hooks/go-line-hook.sh" "$ROOT/noproj/scripts/hooks/"
HOOK="$ROOT/noproj/scripts/hooks/go-line-hook.sh"
export CM_HOME="$ROOT/home"; mkdir -p "$CM_HOME"
printf 'go_line:\n  thread: "acme-app#99"\n  pattern: "^(go|approved|ship it)([ .!]|$)"\n' > "$ROOT/on.yaml"
printf 'go_line:\n  pattern: "^go$"\n' > "$ROOT/nothread.yaml"
printf 'go_line:\n  thread: "99"\n' > "$ROOT/nopattern.yaml"
printf 'go_line:\n  thread: "99"\n  pattern: "(unclosed"\n' > "$ROOT/badre.yaml"
CWD="/home/user/plugly/workspaces/acme-app/lane"
run() { # $1 = config, $2 = tool, $3 = command, $4 = cwd
  jq -n --arg t "$2" --arg c "$3" --arg w "${4:-$CWD}" '{hook_event_name:"PreToolUse",tool_name:$t,cwd:$w,tool_input:{command:$c}}' | CM_CONFIG="$1" "$HOOK" 2>/dev/null
}
want() { # $1 = deny|allow, $2 = config, $3 = command, $4 = tool, $5 = cwd
  local out got=allow
  out="$(run "$2" "${4:-Bash}" "$3" "${5:-}")"
  [ -n "$out" ] && got=deny
  if [ "$got" = deny ] && [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" != deny ]; then got=malformed; fi
  if [ "$got" = "$1" ]; then echo "ok   $1: $3"; else echo "FAIL want $1 got $got: $3"; fail=1; fi
}
ON="$ROOT/on.yaml"
want deny  "$ON" 'gh issue comment 99 --body "go"'
want deny  "$ON" 'gh pr comment 99 -b "Approved. ship it"'
want deny  "$ON" "gh issue comment 99 --body 'GO'"
want deny  "$ON" 'gh api repos/acme/acme-app/issues/99/comments -f body="go"'
want deny  "$ON" 'gh api repos/acme/acme-app/issues/99/comments -f body=go'
want deny  "$ON" 'scripts/cm-post.sh comment acme-app 99 "ship it"'
want deny  "$ON" 'cd x && gh issue comment 99 --body "  go  "'
want allow "$ON" 'gh issue comment 99 --body "status: gates green, waiting for the owner go"'
want allow "$ON" 'gh issue comment 98 --body "go"'
want allow "$ON" 'gh api repos/acme/acme-app/issues/990/comments -f body="go"'
want allow "$ON" 'gh issue view 99'
want allow "$ON" 'echo go'
want allow "$ON" 'gh issue comment 99 --body-file notes.md'
want allow "$ON" 'gh issue comment 99 --body "go" ' Read
want allow "$ON" 'gh issue comment 99 --body "go"' Bash /home/user/other-project
want allow "$ROOT/nothread.yaml" 'gh issue comment 99 --body "go"'
want allow "$ROOT/nopattern.yaml" 'gh issue comment 99 --body "go"'
want allow "$ROOT/badre.yaml" 'gh issue comment 99 --body "go"'
out="$(CM_GO_LINE_THREAD=7 CM_GO_LINE_PATTERN='^go$' run "$ROOT/nothread.yaml" Bash 'gh pr comment 7 --body "go"')"
[ -n "$out" ] && echo "ok   deny: env thread and pattern win over the config" || { echo "FAIL env override"; fail=1; }
[ -z "$(printf 'not json' | CM_CONFIG="$ON" "$HOOK" 2>/dev/null)" ] && echo "ok   garbage input allowed" || { echo "FAIL garbage"; fail=1; }
out="$(run "$ON" Bash 'gh issue comment 99 --body "go"')"
printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'acme-app#99' && echo "ok   the refusal names the thread" || { echo "FAIL refusal text"; fail=1; }
exit $fail
