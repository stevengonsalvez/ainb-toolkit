#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# parity.sh (test): a key set in environment A and not in B is reported by name, and so is one set only in B; a value
# never reaches the output; a pair with the same names is clean; comments, export prefixes and malformed lines are
# handled; a bare word is never a name; a continuation line of a multi-line quoted value never yields a name; an empty
# readable side is an empty set; a command side works; an unreadable side, a failed comparison, no pair and an unknown
# pair name exit 2.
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

echo "--- a key in A and not in B, and the other way round"
cfg "    - { name: stg-prod, a: { file: $ROOT/a.env }, b: { file: $ROOT/b.env } }"
OUT="$("$P")"; RC=$?
check "exit 1 and the keys only in A are named, sorted (a bare word is not a name)" '[ "$RC" = 1 ] && [ "$(printf "%s\n" "$OUT" | sed -n 1p)" = "parity stg-prod: A sets, B does not: INDENTED_KEY ONLY_IN_A" ]'
check "the keys only in B are reported on a second line" '[ "$(printf "%s\n" "$OUT" | sed -n 2p)" = "parity stg-prod: B sets, A does not: ONLY_IN_B" ] && [ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 2 ]'
check "no value reaches the output" '! printf "%s" "$OUT" | grep -q "$SECRET\|staging.example\|spaced"'
check "a malformed line and a bare word are not reported" '! printf "%s" "$OUT" | grep -q "9BAD\|not a key\|ALSO_ONLY_IN_A"'
cfg "    - { name: onlyb, a: { cmd: \"printf 'K1=v\n'\" }, b: { cmd: \"printf 'K1=v\nK3=v\n'\" } }"
check "a name set only in B alone is a difference (exit 1)" 'OUT="$("$P")"; RC=$?; [ "$RC" = 1 ] && [ "$OUT" = "parity onlyb: B sets, A does not: K3" ]'

echo "--- multi-line values do not leak"
LEAKWORD="CONTINUATION_SENTINEL_$$"
printf 'REAL_KEY=1\nSECRET_KEY="line one\n%s\nHIDDEN_ASSIGN=bar\nline three"\nAFTER_KEY=2\nSQ_KEY=\x27first\n%s_SQ\nSQ_HIDDEN=x\x27\nLAST_KEY=3\n' "$LEAKWORD" "$LEAKWORD" > "$ROOT/multi.env"
printf 'REAL_KEY=1\n' > "$ROOT/multi-b.env"
cfg "    - { name: multi, a: { file: $ROOT/multi.env }, b: { file: $ROOT/multi-b.env } }"
OUT="$("$P")"; RC=$?
check "a continuation line (bare word or FOO=bar look-alike) never appears as a name" '! printf "%s" "$OUT" | grep -q "$LEAKWORD\|HIDDEN_ASSIGN\|SQ_HIDDEN"'
check "the keys around the multi-line values are still named" '[ "$RC" = 1 ] && [ "$OUT" = "parity multi: A sets, B does not: AFTER_KEY LAST_KEY SECRET_KEY SQ_KEY" ]'

echo "--- an empty readable side is an empty set"
: > "$ROOT/empty.env"
cfg "    - { name: emptya, a: { file: $ROOT/empty.env }, b: { file: $ROOT/b.env } }"
check "empty A: exit 1, says A sets no names and lists what B sets" 'OUT="$("$P")"; RC=$?; [ "$RC" = 1 ] && [ "$(printf "%s\n" "$OUT" | sed -n 1p)" = "parity emptya: A sets no names" ] && [ "$(printf "%s\n" "$OUT" | sed -n 2p)" = "parity emptya: B sets, A does not: API_URL FEATURE_X ONLY_IN_B" ]'
cfg "    - { name: emptyb, a: { file: $ROOT/b.env }, b: { file: $ROOT/empty.env } }"
check "empty B: exit 1, lists what A sets and says B sets no names" 'OUT="$("$P")"; RC=$?; [ "$RC" = 1 ] && [ "$(printf "%s\n" "$OUT" | sed -n 1p)" = "parity emptyb: A sets, B does not: API_URL FEATURE_X ONLY_IN_B" ] && [ "$(printf "%s\n" "$OUT" | sed -n 2p)" = "parity emptyb: B sets no names" ]'
cfg "    - { name: bothempty, a: { file: $ROOT/empty.env }, b: { cmd: \"printf ''\" } }"
check "both empty: exit 0 and the empty sets are visible" 'OUT="$("$P")"; RC=$?; [ "$RC" = 0 ] && [ "$OUT" = "parity bothempty: clean (A and B set no names)" ]'

echo "--- clean, command side, several pairs"
cfg "    - { name: same, a: { file: $ROOT/a.env }, b: { file: $ROOT/same.env } }"
check "identical names: clean, exit 0" 'OUT="$("$P")"; RC=$?; [ "$RC" = 0 ] && [ "$OUT" = "parity same: clean" ]'
cfg "    - { name: viacmd, a: { cmd: \"printf 'K1=v\\nK2=v\\nK3\\n'\" }, b: { cmd: \"printf 'K1=x\\n'\" } }"
check "a command side is read, names only (a bare word is not a name)" 'OUT="$("$P")"; [ "$OUT" = "parity viacmd: A sets, B does not: K2" ]'
cfg "    - { name: one, a: { file: $ROOT/a.env }, b: { file: $ROOT/same.env } }
    - { name: two, a: { file: $ROOT/a.env }, b: { file: $ROOT/b.env } }"
check "two pairs: a clean pair one line, a differing one two lines, exit 1; a named pair prints only that pair" 'OUT="$("$P")"; RC=$?; [ "$RC" = 1 ] && [ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 3 ] && [ "$("$P" one)" = "parity one: clean" ]'

echo "--- fail closed"
cfg "    - { name: gone, a: { file: $ROOT/a.env }, b: { file: $ROOT/missing.env } }"
OUT="$("$P")"; RC=$?
check "an unreadable side exits 2 and says which" '[ "$RC" = 2 ] && printf "%s" "$OUT" | grep -q "side B could not be read"'
cfg "    - { name: failcmd, a: { file: $ROOT/a.env }, b: { cmd: \"exit 3\" } }"
"$P" >/dev/null 2>&1; check "a failing command side exits 2" '[ "$?" = 2 ]'
mkdir -p "$ROOT/shim"; printf '#!/bin/sh\nexit 1\n' > "$ROOT/shim/comm"; chmod +x "$ROOT/shim/comm"
cfg "    - { name: cmpfail, a: { file: $ROOT/a.env }, b: { file: $ROOT/b.env } }"
OUT="$(PATH="$ROOT/shim:$PATH" "$P" 2>&1)"; RC=$?
check "a failed comparison is red (exit 2, a message), never clean" '[ "$RC" = 2 ] && printf "%s" "$OUT" | grep -q "comparison failed" && ! printf "%s" "$OUT" | grep -q clean'
cfg "    - { name: ok, a: { file: $ROOT/a.env }, b: { file: $ROOT/same.env } }"
"$P" nothere >/dev/null 2>&1; check "an unknown pair name exits 2" '[ "$?" = 2 ]'
export CM_CONFIG="$HERE/fixtures/config.test.yaml"
"$P" >/dev/null 2>&1; check "no parity.pairs configured exits 2 (never read as clean)" '[ "$?" = 2 ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
