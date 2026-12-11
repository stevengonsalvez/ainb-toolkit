#!/usr/bin/env bash
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# practice-rules.sh (test): references/practice-rules.md exists, passes the provenance lint, names every
# rule id, holds no em-dash, and SKILL.md points at it and carries the two text fixes. A text lint, so a
# template edit cannot drop a rule or bring the old wording back. No network, no git.
#
#   scripts/test/practice-rules.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SK="$HERE/../.."
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

RULES="$SK/references/practice-rules.md"; SKILLMD="$SK/SKILL.md"
[ -r "$SKILLMD" ] || { echo "cannot read $SKILLMD" >&2; exit 1; }

if [ -r "$RULES" ]; then
  pass "references/practice-rules.md exists"
  out="$("$SK/scripts/rules-lint.sh" --strict --section Rules "$RULES" 2>&1)" \
    && pass "rules-lint --strict --section Rules passes" || fail "rules-lint" "$out"
  for id in P-R1 P-R2 P-R3 P-R5 P-R6 P-R7 P-R8 W-R10 W-R13 I-R11 E-R15 D-R18 E-R16 D-R15 D-R16 D-T30 P-T9; do
    grep -qF -- "$id" "$RULES" && pass "rule id $id present" || fail "rule id $id" "missing from practice-rules.md"
  done
  EMD="$(printf '\342\200\224')"  # the em-dash, spelled in octal so this file holds none
  ! grep -qF -- "$EMD" "$RULES" && pass "practice-rules.md has no em-dash" || fail "em-dash" "found in practice-rules.md"
else
  fail "references/practice-rules.md exists" "missing"
fi

grep -qF 'references/practice-rules.md' "$SKILLMD" && pass "SKILL.md names references/practice-rules.md" || fail "SKILL.md pointer" "missing"
! grep -qF 'you or a single-task worker' "$SKILLMD" && pass "lessons loop no longer says 'you or a single-task worker'" || fail "lessons loop" "old wording still there"
! grep -qF 'store the replacement handle' "$SKILLMD" && pass "edge-case row no longer says 'store the replacement handle'" || fail "edge-case row" "old wording still there"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
