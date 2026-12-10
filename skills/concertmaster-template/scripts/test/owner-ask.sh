#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# owner-ask.sh (test): an ask is recorded in $CM_HOME/asks.jsonl, the configured page command is called with the
# question and the default (the text reaches it as environment, never as command text), an ask past its deadline is
# listed as "apply default" and one not yet due is not, a closed ask is gone, a failed or missing page command still
# records the ask and exits 1, a credential-shaped text or a bad deadline is refused and records nothing.
# Touches nothing outside a mktemp dir.
#
#   scripts/test/owner-ask.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER CM_OWNER_PAGE_COMMAND CM_OWNER_PAGE_TO
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-owner-ask.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME"
PAGED="$ROOT/paged.txt"
CFG="$ROOT/config.yaml"
{ cat "$HERE/fixtures/config.test.yaml"
  printf 'owner:\n  page_to: owner-handle\n  page_command: '"'"'printf "%%s|%%s\\n" {to} {text} >> %s'"'"'\n' "$PAGED"; } > "$CFG"
export CM_CONFIG="$CFG"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
A="$SCRIPTS/owner-ask.sh"
F="$CM_HOME/asks.jsonl"
T0=1800000000

echo "--- add"
OUT="$(CM_NOW=$T0 "$A" add "Ship the config change to staging?" --default "hold, do not ship" --deadline 30 2>&1)"; RC=$?
check "add exits 0" '[ "$RC" = 0 ]'
check "the ask is one line in asks.jsonl with the due time 30 minutes on" '[ "$(wc -l < "$F" | tr -d " ")" = 1 ] && [ "$(jq -r ".ev + \" \" + (.due | tostring) + \" \" + .default" "$F")" = "ask 1800001800 hold, do not ship" ]'
check "the page command was called once, with the handle, question and default" '[ "$(wc -l < "$PAGED" | tr -d " ")" = 1 ] && grep -q "^owner-handle|\[ask-.*\] Ship the config change to staging? Default if no answer in 30 min: hold, do not ship$" "$PAGED"'
ID="$(jq -r .id "$F")"

echo "--- overdue"
check "not yet due: overdue prints nothing" '[ -z "$(CM_NOW=$((T0 + 1799)) "$A" overdue)" ]'
check "past the deadline: overdue prints apply default with the default and the question" '[ "$(CM_NOW=$((T0 + 1800 + 120)) "$A" overdue)" = "apply default: $ID: hold, do not ship (asked: Ship the config change to staging?; 2 min overdue)" ]'
check "list shows the open ask" 'CM_NOW=$T0 "$A" list | grep -q "^$ID	"'

echo "--- close"
"$A" close "$ID" "yes, ship" >/dev/null
check "a closed ask is no longer overdue or listed" '[ -z "$(CM_NOW=$((T0 + 9999)) "$A" overdue)" ] && [ -z "$("$A" list)" ]'
check "close of an unknown id exits 2" '"$A" close ask-nope >/dev/null 2>&1; [ "$?" = 2 ]'
check "close is a line in the file, nothing rewritten" '[ "$(wc -l < "$F" | tr -d " ")" = 2 ] && [ "$(sed -n 2p "$F" | jq -r .answer)" = "yes, ship" ]'

echo "--- the text never runs"
: > "$PAGED"
CM_NOW=$T0 "$A" add 'quoted "$(touch '"$ROOT"'/pwned)" `id` ; done?' --default 'wait' --deadline 5 >/dev/null 2>&1
check "command substitution in the question is paged as text and never runs" '[ ! -e "$ROOT/pwned" ] && grep -qF "touch" "$PAGED"'

echo "--- page failure and no command"
N0="$(wc -l < "$F" | tr -d ' ')"
OUT="$(CM_OWNER_PAGE_COMMAND='exit 7' CM_NOW=$T0 "$A" add "second ask" --default "skip" --deadline 10 2>&1)"; RC=$?
check "a failing page command: exit 1, the ask is still recorded, the message says not paged" '[ "$RC" = 1 ] && [ "$(wc -l < "$F" | tr -d " ")" = $((N0 + 1)) ] && printf "%s" "$OUT" | grep -q "NOT paged"'
OUT="$(CM_OWNER_PAGE_COMMAND='' CM_NOW=$T0 "$A" add "third ask" --default "skip" --deadline 10 2>&1)"; RC=$?
check "no page command: exit 1, recorded, not paged" '[ "$RC" = 1 ] && [ "$(wc -l < "$F" | tr -d " ")" = $((N0 + 2)) ] && printf "%s" "$OUT" | grep -q "NOT paged"'

echo "--- refusals record nothing"
N1="$(wc -l < "$F" | tr -d ' ')"
"$A" add "q" --default "d" --deadline 0 >/dev/null 2>&1; R1=$?
"$A" add "q" --default "d" --deadline soon >/dev/null 2>&1; R2=$?
"$A" add "q" --default "d" --deadline 10081 >/dev/null 2>&1; R3=$?
"$A" add "q" --deadline 10 >/dev/null 2>&1; R4=$?
TOK="ghp_$(printf 'a%.0s' $(seq 1 36))"   # built at run time: no token-shaped literal in the file
"$A" add "use token $TOK" --default "d" --deadline 10 >/dev/null 2>&1; R5=$?
check "a zero, non-numeric or too long deadline and a missing default exit 2; a credential-shaped question exits 3" '[ "$R1" = 2 ] && [ "$R2" = 2 ] && [ "$R3" = 2 ] && [ "$R4" = 2 ] && [ "$R5" = 3 ]'
check "none of them wrote a line" '[ "$(wc -l < "$F" | tr -d " ")" = "$N1" ]'
check "an unknown subcommand exits 2" '"$A" frobnicate >/dev/null 2>&1; [ "$?" = 2 ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
