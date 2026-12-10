#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# review-round.sh (test): rounds are counted per repo and pull request, one per head. Round 3 passes and round 4 is
# refused with "cap reached: rule the residual risk or stop"; the same head twice is one round; another PR or repo has
# its own count; review.max_rounds in the config sets the cap; bad input exits 2 and records nothing.
# Touches nothing outside a mktemp dir.
#
#   scripts/test/review-round.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER CM_REVIEW_MAX_ROUNDS
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-review-round.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME"
export CM_CONFIG="$HERE/fixtures/config.test.yaml"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
R="$SCRIPTS/review-round.sh"
F="$CM_HOME/review-rounds.jsonl"
H1=1111111; H2=2222222; H3=3333333; H4=4444444

echo "--- three rounds pass, the fourth is refused (default cap 3)"
OUT1="$("$R" acme-app 7 $H1)"; RC1=$?
OUT2="$("$R" acme-app 7 $H2)"; RC2=$?
OUT3="$("$R" acme-app 7 $H3)"; RC3=$?
OUT4="$("$R" acme-app 7 $H4)"; RC4=$?
check "round 1 passes and says threat model and full acceptance list" '[ "$RC1" = 0 ] && printf "%s" "$OUT1" | grep -q "round 1 of 3" && printf "%s" "$OUT1" | grep -q "threat model and the full acceptance list"'
check "round 2 passes and says delta only" '[ "$RC2" = 0 ] && printf "%s" "$OUT2" | grep -q "round 2 of 3" && printf "%s" "$OUT2" | grep -q "delta"'
check "round 3 passes and says it is the last round" '[ "$RC3" = 0 ] && printf "%s" "$OUT3" | grep -q "round 3 of 3" && printf "%s" "$OUT3" | grep -q "last round"'
check "round 4 is refused with the cap line, exit 1" '[ "$RC4" = 1 ] && printf "%s" "$OUT4" | grep -q "cap reached: rule the residual risk or stop"'
check "the refused round is not recorded" '[ "$(wc -l < "$F" | tr -d " ")" = 3 ]'

echo "--- read, repeat, scope"
check "the bare count says rounds 3 of 3 and cap reached" 'O="$("$R" acme-app 7)"; printf "%s" "$O" | grep -q "rounds 3 of 3" && printf "%s" "$O" | grep -q "cap reached: rule the residual risk or stop"'
check "a head already recorded is no new round and still exits 0 at the cap" '"$R" acme-app 7 $H2 >/dev/null; [ "$?" = 0 ] && [ "$(wc -l < "$F" | tr -d " ")" = 3 ]'
check "another PR has its own count" 'O="$("$R" acme-app 8 $H1)"; printf "%s" "$O" | grep -q "round 1 of 3"'
check "another repo has its own count" 'O="$("$R" acme-web 7 $H1)"; printf "%s" "$O" | grep -q "round 1 of 3"'
check "below the cap the bare count prints no cap line" '! "$R" acme-app 8 | grep -q "cap reached"'

echo "--- config and env cap"
check "CM_REVIEW_MAX_ROUNDS=1 refuses a second round" 'CM_REVIEW_MAX_ROUNDS=1 "$R" acme-app 9 $H1 >/dev/null; CM_REVIEW_MAX_ROUNDS=1 "$R" acme-app 9 $H2 >/dev/null; [ "$?" = 1 ]'
printf 'review:\n  max_rounds: 2\n' > "$ROOT/cap2.yaml"
check "review.max_rounds in the config sets the cap" 'CM_CONFIG="$ROOT/cap2.yaml"; export CM_CONFIG; "$R" acme-app 10 $H1 >/dev/null; "$R" acme-app 10 $H2 >/dev/null; "$R" acme-app 10 $H3 >/dev/null; [ "$?" = 1 ]'

echo "--- bad input"
N0="$(wc -l < "$F" | tr -d ' ')"
"$R" "bad repo" 1 $H1 >/dev/null 2>&1; A=$?
"$R" acme-app x $H1 >/dev/null 2>&1; B=$?
"$R" acme-app 1 NOTHEX >/dev/null 2>&1; C=$?
"$R" acme-app >/dev/null 2>&1; D=$?
CM_REVIEW_MAX_ROUNDS=0 "$R" acme-app 1 >/dev/null 2>&1; E=$?
check "a bad repo, pr, head, a missing argument and a zero cap all exit 2" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$C" = 2 ] && [ "$D" = 2 ] && [ "$E" = 2 ]'
check "none of them wrote a line" '[ "$(wc -l < "$F" | tr -d " ")" = "$N0" ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
