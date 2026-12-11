#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# practice-rules.sh (test): references/practice-rules.md holds every rule id in its Rules section (not only in the enforcement
# table), as 16 numbered rules each led by its bracketed id and followed by its provenance, with one enforcement row per
# rule; it passes the provenance lint and holds no em-dash; SKILL.md points at it and carries the two text fixes. It proves
# itself on contradicting edits made to a scratch copy. A text lint; no network, no git.
#
#   scripts/test/practice-rules.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SK="$(cd "$HERE/../.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-practice.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then echo "temp dir missing" >&2; exit 1; fi
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
IDS="P-R1 P-R2 P-R3 P-R5 P-R6 P-R7 P-R8 W-R10 W-R13 I-R11 E-R15 D-R18 E-R16 D-R15 D-R16 D-T30 P-T9"
N=16

# lint <skill dir>: one line per broken rule, nothing when the text holds
lint() {
  local R="$1/references/practice-rules.md" K="$1/SKILL.md" rules table id n
  [ -r "$R" ] || { echo "references/practice-rules.md is missing"; return; }
  rules="$(awk 'index($0, "## Rules") == 1 {on=1; next} /^## / {on=0} on' "$R")"
  table="$(awk 'index($0, "## Enforcement") == 1 {on=1; next} /^## / {on=0} on' "$R")"
  for id in $IDS; do
    grep -qE "^[0-9]+\. \[([A-Z]-[RT][0-9]+, )*$id(, [A-Z]-[RT][0-9]+)*\] [^ ]" <<<"$rules" || echo "rule id $id is not the lead of a numbered rule in ## Rules"
  done
  n="$(grep -cE '^[0-9]+\. \[[A-Z]-[RT][0-9]+' <<<"$rules")"; [ "$n" = "$N" ] || echo "## Rules holds $n numbered rules, not $N"
  n="$(grep -cE '^[[:space:]]+Provenance: who: [^;]+; when: [0-9]{4}-[0-9]{2}-[0-9]{2}; link: ' <<<"$rules")"; [ "$n" = "$N" ] || echo "## Rules holds $n provenance lines, not $N"
  n="$(grep -cE '^\| [0-9]+ \[' <<<"$table")"; [ "$n" = "$N" ] || echo "## Enforcement holds $n rule rows, not $N"
  "$1/scripts/rules-lint.sh" --strict --section Rules "$R" >/dev/null 2>&1 || echo "rules-lint --strict --section Rules fails"
  ! grep -qF -- "$(printf '\342\200\224')" "$R" || echo "practice-rules.md has an em-dash"
  grep -qF 'references/practice-rules.md' "$K" || echo "SKILL.md does not name references/practice-rules.md"
  ! grep -qF 'you or a single-task worker' "$K" || echo "lessons loop still says 'you or a single-task worker'"
  ! grep -qF 'store the replacement handle' "$K" || echo "edge-case row still says 'store the replacement handle'"
}

OUT="$(lint "$SK")"
[ -z "$OUT" ] && pass "practice-rules.md and SKILL.md hold every rule" || fail "lint" "$OUT"

mutate() { # mutate <label> <python transform of the file text>
  local m="$ROOT/m$PASS$FAIL"; mkdir -p "$m/references" "$m/scripts"
  cp "$SK/SKILL.md" "$m/"; cp "$SK/scripts/rules-lint.sh" "$m/scripts/"
  python3 -c "import re,sys; s=open(sys.argv[1]).read(); $2; open(sys.argv[2],'w').write(s)" \
    "$SK/references/practice-rules.md" "$m/references/practice-rules.md" || { fail "$1" "transform failed"; return; }
  [ -n "$(lint "$m")" ] && pass "the lint fails on: $1" || fail "the lint missed: $1" "$2"
}
mutate "a rule's text and provenance deleted (its table row kept)" "s=re.sub(r'^2\. \[P-R2\].*\n.*\n', '', s, flags=re.M)"
mutate "a rule id renamed in the rule only" "s=s.replace('2. [P-R2]', '2. [P-R4]')"
mutate "a provenance line dropped" "s=s.replace('\n   Provenance:', '\n', 1)"
mutate "an enforcement row dropped" "s=re.sub(r'^\| 3 \[P-R3\].*\n', '', s, flags=re.M)"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
