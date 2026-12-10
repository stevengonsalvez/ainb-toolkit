#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# rules-lint.sh (test): a rule with who, when and a link passes; a rule with none, or missing one of the three, is listed
# by number with what it lacks; a date that is not YYYY-MM-DD fails; only the named section is read; --strict exits 1 on
# any warning and 0 when clean; the real SKILL.md is readable and has a Hard rules section. Touches nothing outside a mktemp dir.
#
#   scripts/test/rules-lint.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-rules-lint.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
L="$SCRIPTS/rules-lint.sh"
cat > "$ROOT/rules.md" <<'MD'
# Title

## Hard rules

1. **Complete rule.** Text over two lines
   that goes on.
   Provenance: who: owner; when: 2026-12-10; link: https://example.test/issues/1
2. **No provenance at all.** Just text.
3. **Missing the link.** Text.
   Provenance: who: concertmaster; when: 2026-12-01; link:
4. **Bad date.** Text. Provenance: who: owner; when: yesterday; link: #12
5. **Missing who and when.** Text.
   Provenance: link: https://example.test/pull/9
6. **Same line.** Text. Provenance: who: lead; when: 2026-11-30; link: abc1234

## Other section

1. **Not read.** No provenance, but in another section.
MD
OUT="$("$L" "$ROOT/rules.md")"; RC=$?
check "the warnings list each lacking rule by number with what it lacks" '[ "$(printf "%s\n" "$OUT" | grep -c "^rule ")" = 4 ] && printf "%s" "$OUT" | grep -qx "rule 2: missing who, when, link" && printf "%s" "$OUT" | grep -qx "rule 3: missing link" && printf "%s" "$OUT" | grep -qx "rule 4: missing when" && printf "%s" "$OUT" | grep -qx "rule 5: missing who, when"'
check "complete rules (a block form and the same-line form) are not listed" '! printf "%s" "$OUT" | grep -q "^rule 1:\|^rule 6:"'
check "the count line says 4 of 6 and only the named section was read" 'printf "%s" "$OUT" | grep -qx "rules-lint: 4 of 6 rules lack provenance (who, when, link)"'
check "it warns and exits 0 by default" '[ "$RC" = 0 ]'
"$L" --strict "$ROOT/rules.md" >/dev/null; check "--strict exits 1 with warnings" '[ "$?" = 1 ]'
check "--section reads another section" '"$L" --section "Other section" "$ROOT/rules.md" | grep -qx "rules-lint: 1 of 1 rules lack provenance (who, when, link)"'
cat > "$ROOT/clean.md" <<'MD'
## Hard rules

1. **One.** Text.
   Provenance: who: owner; when: 2026-12-10; link: #247
MD
"$L" --strict "$ROOT/clean.md" >/dev/null; check "a clean file passes --strict" '[ "$?" = 0 ]'
"$L" "$ROOT/missing.md" >/dev/null 2>&1; check "an unreadable file exits 2" '[ "$?" = 2 ]'
printf '## Something else\n\n1. text\n' > "$ROOT/nosec.md"
"$L" "$ROOT/nosec.md" >/dev/null 2>&1; check "a file with no rules in the section exits 2" '[ "$?" = 2 ]'
"$L" --frobnicate >/dev/null 2>&1; check "an unknown flag exits 2" '[ "$?" = 2 ]'
check "the real SKILL.md has a Hard rules section that is read" 'O="$("$L")"; RC=$?; [ "$RC" = 0 ] && printf "%s" "$O" | grep -Eq "^rules-lint: [0-9]+ of [0-9]+ rules lack"'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
