#!/usr/bin/env bash
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# tick-card.sh (test): references/tick-card.md stays small enough to re-read every tick (150 lines, 25600 bytes),
# keeps one line per hard rule of SKILL.md with the same number, names only scripts that exist, carries the one
# stall ladder, and SKILL.md § The tick points at it. A text lint, so a template edit cannot let the card drift.
# Reads the skill's own files only; no network, no git.
#
#   scripts/test/tick-card.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SK="$HERE/../.."
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
# the text of one "## <heading>" section of a file (exact heading text)
sect() { awk -v h="## $2" '$0 == h {on=1; next} /^## / {on=0} on' "$1"; }
# the rule numbers of a Hard rules section: lines starting "<n>. " or "12a. " at column 0
nums() { sed -n 's/^\([0-9][0-9]*a\{0,1\}\)\. .*/\1/p'; }

CARD="$SK/references/tick-card.md"; SKILLMD="$SK/SKILL.md"
[ -r "$SKILLMD" ] || { echo "cannot read $SKILLMD" >&2; exit 1; }
MAX_LINES=150; MAX_BYTES=25600

if [ -r "$CARD" ]; then
  pass "references/tick-card.md exists"
  n="$(wc -l < "$CARD")"; b="$(wc -c < "$CARD")"
  [ "$n" -le "$MAX_LINES" ] && pass "card is $n lines (max $MAX_LINES)" || fail "card lines" "$n lines, max $MAX_LINES"
  [ "$b" -le "$MAX_BYTES" ] && pass "card is $b bytes (max $MAX_BYTES)" || fail "card bytes" "$b bytes, max $MAX_BYTES"

  want="$(sect "$SKILLMD" 'Hard rules' | nums)"; have="$(sect "$CARD" 'Hard rules' | nums)"
  [ -n "$want" ] || fail "SKILL.md hard rules" "no numbered rule found"
  for r in $want; do
    grep -qx -- "$r" <<<"$have" && pass "card has a line for hard rule $r" || fail "hard rule $r" "no line starting '$r. ' in the card's ## Hard rules"
  done
  for r in $have; do
    grep -qx -- "$r" <<<"$want" && continue
    fail "card rule $r" "SKILL.md has no hard rule $r"
  done
  dup="$(sort <<<"$have" | uniq -d)"
  [ -z "$dup" ] && pass "no hard rule number appears twice in the card" || fail "duplicate rule numbers" "$dup"

  missing=""
  for p in $(grep -oE 'scripts/[A-Za-z0-9_./-]*\.(sh|jq|py)' "$CARD" | sort -u); do
    [ -f "$SK/$p" ] || missing="$missing $p"
  done
  [ -z "$missing" ] && pass "every script the card names exists" || fail "missing script" "$missing"

  lad="$(sect "$CARD" 'Stall ladder (one)')"
  grep -qF 'scripts/stall.sh' <<<"$lad" && pass "card has a '## Stall ladder (one)' section naming scripts/stall.sh" || fail "stall ladder" "section missing or does not name scripts/stall.sh"

  EMD="$(printf '\342\200\224')"  # the em-dash, spelled in octal so this file holds none
  ! grep -qF -- "$EMD" "$CARD" && pass "card has no em-dash" || fail "em-dash" "found in tick-card.md"
else
  fail "references/tick-card.md exists" "missing"
fi

grep -qF 'references/tick-card.md' <<<"$(sect "$SKILLMD" 'The tick')" && pass "SKILL.md § The tick names references/tick-card.md" || fail "SKILL.md pointer" "§ The tick does not name references/tick-card.md"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
