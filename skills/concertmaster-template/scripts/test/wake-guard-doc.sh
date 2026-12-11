#!/usr/bin/env bash
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# wake-guard-doc.sh (test, #247 W-T21): the Stop hook that checks hard rule 10 is named where an adopter looks: a
# "The wake guard" section in references/hooks-install.md that names the public plugin, its hook file and its self-test,
# and hard rule 10 in SKILL.md points at that section. A text lint; no network, no git.
#
#   scripts/test/wake-guard-doc.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SK="$HERE/../.."
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
SEC="$(awk 'index($0, "## The wake guard") == 1 {on=1; next} /^## / {on=0} on' "$SK/references/hooks-install.md")"
[ -n "$SEC" ] && pass "hooks-install.md has a wake guard section" || fail "section" "missing"
for need in 'ainb-hooks' 'stevengonsalvez/agents-in-a-box' 'stall_guard.py' '--self-test'; do
  grep -qF -- "$need" <<<"$SEC" && pass "the wake guard section names $need" || fail "names $need" "missing"
done
grep -A1 -E '^10\. Every wait is bounded' "$SK/SKILL.md" | grep -qF '§ The wake guard' && pass "hard rule 10 points at the wake guard" || fail "rule 10" "no pointer"
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
