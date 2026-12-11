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
  # the table names the same rules as the Rules section, in the same order, each once
  [ "$(grep -oE '^[0-9]+\. \[[^]]+\]' <<<"$rules" | sed 's/^[0-9]*\. //')" = "$(grep -oE '^\| [0-9]+ \[[^]]+\]' <<<"$table" | sed 's/^| [0-9]* //')" ] \
    || echo "## Enforcement ids differ from the ## Rules ids (order, a duplicate or a missing row)"
  # P-R6: only the SKILL.md Autonomy exceptions; E-R15: the actor per lane; E-R16: the hook and the outward approval
  local flat; flat="$(tr '\n`' '  ' <<<"$rules" | tr -s ' ')"
  for need in 'The only exceptions are the SKILL.md § Autonomy and guardrails rows as written' \
              'which still waits for the window, the rails and the native-release gates' \
              'the concertmaster sets every idle lane it owns' 'a lead does the same for its own children in its lead loop' \
              'in the test-room hook of references/project-local.md' 'after the outward-message approval in § Messaging' \
              'with no test room named, no probe is sent anywhere'; do
    grep -qF -- "$need" <<<"$flat" || echo "## Rules lacks: $need"
  done
  ! grep -qF 'with clear rails or a class listed in' <<<"$flat" || echo "P-R6 still lets a listed class skip the window"
  grep -qx '<!-- project-local: test-room -->' "$K" || echo "SKILL.md lacks the test-room hook point"
  grep -qF '| `test-room` |' "$1/references/overlay.md" || echo "overlay.md does not document the test-room hook"
  "$1/scripts/rules-lint.sh" --strict --section Rules "$R" >/dev/null 2>&1 || echo "rules-lint --strict --section Rules fails"
  ! grep -qF -- "$(printf '\342\200\224')" "$R" || echo "practice-rules.md has an em-dash"
  grep -qF 'references/practice-rules.md' "$K" || echo "SKILL.md does not name references/practice-rules.md"
  ! grep -qF 'you or a single-task worker' "$K" || echo "lessons loop still says 'you or a single-task worker'"
  ! grep -qF 'store the replacement handle' "$K" || echo "edge-case row still says 'store the replacement handle'"
}

OUT="$(lint "$SK")"
[ -z "$OUT" ] && pass "practice-rules.md and SKILL.md hold every rule" || fail "lint" "$OUT"

mutate() { # mutate <label> <python transform of the file text> [file, default references/practice-rules.md] [message the lint must print]
  local m="$ROOT/m$PASS$FAIL" f="${3:-references/practice-rules.md}" out; mkdir -p "$m/references" "$m/scripts"
  cp "$SK/SKILL.md" "$m/"; cp "$SK/scripts/rules-lint.sh" "$m/scripts/"; cp "$SK/references/practice-rules.md" "$SK/references/overlay.md" "$m/references/"
  python3 -c "import re,sys; s=open(sys.argv[1]).read(); b=s; $2; sys.exit(1) if s == b else open(sys.argv[1],'w').write(s)" \
    "$m/$f" || { fail "$1" "the edit did not apply"; return; }
  out="$(lint "$m")"
  [ -n "$out" ] && { [ -z "${4:-}" ] || grep -qF -- "$4" <<<"$out"; } && pass "the lint fails on: $1" || fail "the lint missed: $1" "${out:-nothing}"
}
mutate "a rule's text and provenance deleted (its table row kept)" "s=re.sub(r'^2\. \[P-R2\].*\n.*\n', '', s, flags=re.M)"
mutate "a rule id renamed in the rule only" "s=s.replace('2. [P-R2]', '2. [P-R4]')"
mutate "a provenance line dropped" "s=s.replace('\n   Provenance:', '\n', 1)"
mutate "an enforcement row dropped" "s=re.sub(r'^\| 3 \[P-R3\].*\n', '', s, flags=re.M)"
# round 2 of the review (#254): each edit below passed the round-2 lint
mutate "a duplicate row stands in for another (count unchanged)" "s=s.replace('| 3 [P-R3] |', '| 2 [P-R2] |')" "" "Enforcement ids differ"
mutate "two table rows swapped" "s=s.replace('| 1 [P-R1] |', '| 1 [P-RX] |').replace('| 2 [P-R2] |', '| 2 [P-R1] |').replace('| 1 [P-RX] |', '| 1 [P-R2] |')" "" "Enforcement ids differ"
mutate "P-R6 back to a listed class skipping the window" "s=s.replace(' The only exceptions are the SKILL.md § Autonomy and guardrails rows as written: a deploy inside an open deploy window with every rail clear, and one drive-ladder answer for a class listed in \`drive.delegated_classes\`, which still waits for the window, the rails and the native-release gates (\`references/drive-ladder.md\`).', ', unless it is the deploy of an open deploy window with clear rails or a class listed in \`drive.delegated_classes\`.')" "" "P-R6 still lets a listed class skip the window"
mutate "P-R6 loses the window wait" "s=s.replace(', which still waits for the window, the rails and the native-release gates', '')" "" "which still waits for the window"
mutate "E-R15 without its actor" "s=s.replace('the concertmaster sets every idle lane it owns', 'set every idle lane')" "" "the concertmaster sets every idle lane it owns"
mutate "E-R15 without the lead's own children" "s=s.replace('; a lead does the same for its own children in its lead loop, and the concertmaster steps in there only when the lead is stuck or blocked', '')" "" "a lead does the same for its own children"
mutate "E-R16 without the outward approval" "s=s.replace(', after the outward-message approval in § Messaging', '')" "" "after the outward-message approval"
mutate "E-R16 sends a probe with no room named" "s=s.replace('; with no test room named, no probe is sent anywhere', '')" "" "no probe is sent anywhere"
mutate "the test-room hook point removed" "s=s.replace('<!-- project-local: test-room -->\n', '')" SKILL.md "SKILL.md lacks the test-room hook point"
mutate "the test-room hook undocumented" "s=re.sub(r'^\| \`test-room\` \|.*\n', '', s, flags=re.M)" references/overlay.md "overlay.md does not document the test-room hook"
mutate "an em-dash in a rule" "s=s.replace('quote its file and line', 'quote its file '+chr(0x2014)+' and line')" "" "has an em-dash"
mutate "SKILL.md loses its pointer" "s=s.replace('references/practice-rules.md', 'references/practice.md')" SKILL.md "SKILL.md does not name references/practice-rules.md"
mutate "the lessons loop back to 'you or a single-task worker'" "s=s.replace('Otherwise open ONE skill PR through a single-task worker', 'Otherwise open ONE skill PR (you or a single-task worker)', 1)" SKILL.md "you or a single-task worker"
mutate "the edge-case row back to storing the replacement handle" "s=s.replace('| ', '| store the replacement handle ', 1)" SKILL.md "store the replacement handle"
mutate "rules-lint failing is reported" "s='#!/usr/bin/env bash\nexit 1\n'" scripts/rules-lint.sh "rules-lint --strict --section Rules fails"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
