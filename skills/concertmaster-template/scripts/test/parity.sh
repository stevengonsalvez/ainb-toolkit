#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# parity.sh (test): a key set in environment A and not in B is reported by name; a value never reaches the output; a
# pair with the same names is clean; a key only in B is not reported; comments, export prefixes and malformed lines
# are handled; a command side works; an unreadable side, no pair and an unknown pair name exit 2.
# Touches nothing outside a mktemp dir.
#
#   scripts/test/parity.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-parity.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
P="$SCRIPTS/parity.sh"
SECRET="value-sentinel-$$"
cat > "$ROOT/a.env" <<ENV
# staging
API_URL=https://staging.example.test
export FEATURE_X=$SECRET
ONLY_IN_A=$SECRET
ALSO_ONLY_IN_A
  INDENTED_KEY = spaced
not a key line
9BAD=1
ENV
cat > "$ROOT/b.env" <<ENV
API_URL=https://prod.example.test
FEATURE_X=other
ONLY_IN_B=1
ENV
cp "$ROOT/a.env" "$ROOT/same.env"
cfg() { { cat "$HERE/fixtures/config.test.yaml"; printf 'parity:\n  pairs:\n%s\n' "$1"; } > "$ROOT/c.yaml"; export CM_CONFIG="$ROOT/c.yaml"; }

echo "--- a key in A and not in B"
cfg "    - { name: stg-prod, a: { file: $ROOT/a.env }, b: { file: $ROOT/b.env } }"
OUT="$("$P")"; RC=$?
check "exit 1 and the missing keys are named, sorted" '[ "$RC" = 1 ] && [ "$OUT" = "parity stg-prod: A sets, B does not: ALSO_ONLY_IN_A INDENTED_KEY ONLY_IN_A" ]'
check "no value reaches the output" '! printf "%s" "$OUT" | grep -q "$SECRET\|staging.example\|spaced"'
check "a key only in B is not reported, nor a malformed line" '! printf "%s" "$OUT" | grep -q "ONLY_IN_B\|9BAD\|not a key"'

echo "--- clean, command side, several pairs"
cfg "    - { name: same, a: { file: $ROOT/a.env }, b: { file: $ROOT/same.env } }"
check "identical names: clean, exit 0" 'OUT="$("$P")"; RC=$?; [ "$RC" = 0 ] && [ "$OUT" = "parity same: clean" ]'
cfg "    - { name: viacmd, a: { cmd: \"printf 'K1=v\\nK2=v\\nK3\\n'\" }, b: { cmd: \"printf 'K1=x\\n'\" } }"
check "a command side is read, names only" 'OUT="$("$P")"; [ "$OUT" = "parity viacmd: A sets, B does not: K2 K3" ]'
cfg "    - { name: one, a: { file: $ROOT/a.env }, b: { file: $ROOT/same.env } }
    - { name: two, a: { file: $ROOT/a.env }, b: { file: $ROOT/b.env } }"
check "two pairs: one line each, exit 1; a named pair prints only that pair" 'OUT="$("$P")"; RC=$?; [ "$RC" = 1 ] && [ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 2 ] && [ "$("$P" one)" = "parity one: clean" ]'

echo "--- fail closed"
cfg "    - { name: gone, a: { file: $ROOT/a.env }, b: { file: $ROOT/missing.env } }"
OUT="$("$P")"; RC=$?
check "an unreadable side exits 2 and says which" '[ "$RC" = 2 ] && printf "%s" "$OUT" | grep -q "side B could not be read"'
cfg "    - { name: failcmd, a: { file: $ROOT/a.env }, b: { cmd: \"exit 3\" } }"
"$P" >/dev/null 2>&1; check "a failing command side exits 2" '[ "$?" = 2 ]'
cfg "    - { name: ok, a: { file: $ROOT/a.env }, b: { file: $ROOT/same.env } }"
"$P" nothere >/dev/null 2>&1; check "an unknown pair name exits 2" '[ "$?" = 2 ]'
export CM_CONFIG="$HERE/fixtures/config.test.yaml"
"$P" >/dev/null 2>&1; check "no parity.pairs configured exits 2 (never read as clean)" '[ "$?" = 2 ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
