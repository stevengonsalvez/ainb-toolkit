#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# tick-delta.sh (test): the first report prints in full and writes the state; the same report with only the ages changed
# and nothing moved prints the ONE unchanged line and leaves the state alone; a changed question, a new, a cleared or a
# reordered Blocked row, a Moved row other than "nothing", and a changed next line each print in full and rewrite the
# state; a report missing a part is printed unchanged with exit 1; a damaged state prints in full and is rewritten; the
# state is written atomically (no temp file left). Touches nothing outside a mktemp dir.
#
#   scripts/test/tick-delta.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER CM_NOW
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-tick-delta.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm" CM_CONFIG="$HERE/fixtures/config.test.yaml"
mkdir -p "$HOME" "$CM_HOME"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
S="$SCRIPTS/tick-delta.sh"
ST="$CM_HOME/report-last.json"
[ -f "$S" ] || { bad "scripts/tick-delta.sh exists"; printf '%s passed, %s failed\n' "$PASS" "$FAIL"; exit 1; }

# mk <file> <blocked rows> <moved rows> <next line>: a report as SKILL.md § Reporting shapes it
mk() {
  { printf 'Blocked on you\n| feature | what you need to do |\n|---------|---------------------|\n%s\n\n' "$2"
    printf 'Moved this tick\n| what | result |\n|------|--------|\n%s\n\n%s\n' "$3" "$4"; } > "$1"
}
B1='| app-a go-live (legal sign-off) | WAITING: owner, record the legal sign-off on the issue, 1h05m |
| spec-b interview | WAITING: owner, answer Q4 (consent scope), 38m |
| sending quota (owner cloud account) | open the support case in the console, 3h12m |'
B1AGED='| app-a go-live (legal sign-off) | WAITING: owner, record the legal sign-off on the issue, 2h |
| spec-b interview | WAITING: owner, answer Q4 (consent scope), 1h02m |
| sending quota (owner cloud account) | open the support case in the console, 3h45m |'
M1='| PR 98 roster fix | merged at 9f3e2c1, review at head |'
MQ='| nothing | quiet |'
N1='next: record the legal sign-off on the issue'
R="$ROOT/r"; mkdir -p "$R"
mk "$R/base" "$B1" "$M1" "$N1"
mk "$R/aged-quiet" "$B1AGED" "$MQ" "$N1"
mk "$R/question" "$(sed 's/answer Q4 (consent scope)/answer Q5 (retention)/' <<<"$B1AGED")" "$MQ" "$N1"
mk "$R/newrow" "$B1
| infra-c | WAITING: owner, approve the spend, 5m |" "$MQ" "$N1"
mk "$R/cleared" "$(sed 2d <<<"$B1")" "$MQ" "$N1"
mk "$R/reordered" "$(awk 'NR==2{a=$0} NR==1{b=$0} NR==3{c=$0} END{print a; print b; print c}' <<<"$B1")" "$MQ" "$N1"
mk "$R/moved" "$B1" "$M1" "$N1"
mk "$R/nextchg" "$B1" "$MQ" 'next: answer Q4'
mk "$R/quiet-same" "$B1" "$MQ" "$N1"
{ printf 'Blocked on you\n| feature | what |\n|---|---|\n%s\n\n%s\n' "$B1" "$N1"; } > "$R/nomoved"
{ printf 'Blocked on you\n| feature | what |\n|---|---|\n%s\n\nMoved this tick\n| what | result |\n|---|---|\n%s\n' "$B1" "$MQ"; } > "$R/nonext"
{ printf 'Moved this tick\n| what | result |\n|---|---|\n%s\n\n%s\n' "$MQ" "$N1"; } > "$R/noblocked"

reset() { "$S" "$R/base" >/dev/null 2>&1; }   # the baseline has a Moved row, so it always prints in full and writes the state

echo "--- first report"
OUT="$("$S" "$R/base" 2>&1)"; RC=$?
check "no state: the report prints in full, exit 0" '[ "$RC" = 0 ] && [ "$OUT" = "$(cat "$R/base")" ]'
check "the state is written: at, 3 normalised blocked rows, next" '[ "$(jq -r "(.at | type) + \" \" + (.blocked | length | tostring) + \" \" + .next" "$ST")" = "string 3 $N1" ]'
check "the stored rows have the age cut" '! jq -r ".blocked[]" "$ST" | grep -Eq "[0-9]+(h|m)[[:space:]]*\|$" && jq -r ".blocked[1]" "$ST" | grep -qF "answer Q4 (consent scope) |"'

echo "--- nothing moved, ages only"
cp "$ST" "$ROOT/st.before"
OUT="$("$S" "$R/aged-quiet" 2>&1)"; RC=$?
check "ages changed, Moved is nothing: ONE line, exit 0" '[ "$RC" = 0 ] && [ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 1 ] && printf "%s" "$OUT" | grep -Eq "^unchanged since [0-9T:Z-]+ \| blocked 3 \| next: record the legal sign-off on the issue$"'
check "the unchanged line names the time of the stored full report" '[ "$(printf "%s" "$OUT" | sed -E "s/^unchanged since ([^ ]+) .*/\1/")" = "$(jq -r .at "$ST")" ]'
check "the state is left as it was" 'cmp -s "$ROOT/st.before" "$ST"'
OUT="$("$S" "$R/quiet-same" 2>&1)"
check "an identical quiet report prints the one line too" 'printf "%s" "$OUT" | grep -q "^unchanged since "'

echo "--- anything that changed prints in full"
check "a changed question text prints in full and rewrites the state" 'reset; OUT="$("$S" "$R/question" 2>&1)"; [ "$OUT" = "$(cat "$R/question")" ] && jq -r ".blocked[1]" "$ST" | grep -qF "Q5 (retention)"'
check "a new Blocked row prints in full" 'reset; OUT="$("$S" "$R/newrow" 2>&1)"; [ "$OUT" = "$(cat "$R/newrow")" ] && [ "$(jq ".blocked | length" "$ST")" = 4 ]'
check "a cleared Blocked row prints in full" 'reset; OUT="$("$S" "$R/cleared" 2>&1)"; [ "$OUT" = "$(cat "$R/cleared")" ] && [ "$(jq ".blocked | length" "$ST")" = 2 ]'
check "the same rows in another order print in full" 'reset; OUT="$("$S" "$R/reordered" 2>&1)"; [ "$OUT" = "$(cat "$R/reordered")" ]'
check "a Moved row other than nothing prints in full, same Blocked rows" 'reset; OUT="$("$S" "$R/moved" 2>&1)"; [ "$OUT" = "$(cat "$R/moved")" ]'
check "a changed next line prints in full and rewrites the state" 'reset; OUT="$("$S" "$R/nextchg" 2>&1)"; [ "$OUT" = "$(cat "$R/nextchg")" ] && [ "$(jq -r .next "$ST")" = "next: answer Q4" ]'
check "after a full print the same quiet report is unchanged against the new state" 'OUT="$("$S" "$R/nextchg" 2>&1)"; printf "%s" "$OUT" | grep -q "^unchanged since .* | next: answer Q4$"'

echo "--- a report it cannot read is never shortened"
reset; cp "$ST" "$ROOT/st.before"
for p in nomoved nonext noblocked; do
  OUT="$("$S" "$R/$p" 2>/dev/null)"; RC=$?
  check "missing part ($p): printed unchanged, exit 1, state untouched" '[ "$RC" = 1 ] && [ "$OUT" = "$(cat "$R/$p")" ] && cmp -s "$ROOT/st.before" "$ST"'
done
check "an unreadable file exits 1" '"$S" "$R/nope" >/dev/null 2>&1; [ "$?" = 1 ]'
check "no argument exits 2" '"$S" >/dev/null 2>&1; [ "$?" = 2 ]'
check "two arguments exit 2" '"$S" "$R/base" "$R/base" >/dev/null 2>&1; [ "$?" = 2 ]'

echo "--- damaged state"
printf 'not json{' > "$ST"
OUT="$("$S" "$R/quiet-same" 2>&1)"; RC=$?
check "garbage state: the full report, exit 0, state rewritten as valid" '[ "$RC" = 0 ] && [ "$OUT" = "$(cat "$R/quiet-same")" ] && jq -e ".blocked | length == 3" "$ST" >/dev/null'
printf '{"at":1,"blocked":"x","next":[]}' > "$ST"
OUT="$("$S" "$R/quiet-same" 2>&1)"
check "wrong-shaped state: the full report and a valid rewrite" '[ "$OUT" = "$(cat "$R/quiet-same")" ] && jq -e "(.at | type) == \"string\" and (.blocked | type) == \"array\"" "$ST" >/dev/null'
: > "$ST"
OUT="$("$S" "$R/quiet-same" 2>&1)"
check "empty state file: the full report" '[ "$OUT" = "$(cat "$R/quiet-same")" ]'

echo "--- atomic write"
check "no temp file is left next to the state" '[ "$(ls -A "$CM_HOME")" = "report-last.json" ]'

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
