#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# merge.sh (test, #247 P-T12): the gate and the merge in one call, pinned to one head. Every step is a stub command named
# in a test config, so the test proves the order and the stops: evidence not ready or a failed ci gate merges nothing; a
# merge command without --match-head-commit {head} is refused; a failed merge is exit 3; a merge that does not verify is
# exit 4; a good run merges once with the exact pr and head filled in and writes the journal; --dry-run merges nothing.
#
#   scripts/test/merge.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/.."
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-merge-t.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then echo "temp dir missing" >&2; exit 1; fi
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
export CM_HOME="$ROOT/home"; mkdir -p "$CM_HOME"
L="$ROOT/calls.log"
cfg() { # cfg <evidence> <ci> <merge> <verify>
  cat > "$ROOT/config.yaml" <<CFG
schema: concertmaster.config/v1
github: { org: Acme, main_repo: app, only_repos: [app] }
worktrees: { path_match: "/acme/", plugly_repo: app }
merge:
  command: "$3"
  env_prefix: ""
  gates: { evidence: "$1", ready_value: MERGE_READY, ci_gate: "$2", verify_merged: "$4" }
CFG
  export CM_CONFIG="$ROOT/config.yaml"; : > "$L"
}
H=0123456789abcdef0123456789abcdef01234567
M="$S/merge.sh"
GOOD_E="echo evidence {pr} {head} >> $L; echo MERGE_READY"
GOOD_C="echo ci {pr} >> $L"
GOOD_M="echo merge {org}/{repo} {pr} --match-head-commit {head} >> $L"
GOOD_V="echo verify {pr} >> $L; echo MERGED"

cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -qx "merged #12 at ${H:0:12}" <<<"$OUT" && pass "a good run merges and says so (exit 0)" || fail "good" "rc=$RC $OUT"
[ "$(cat "$L")" = "evidence 12 $H
ci 12
merge Acme/app 12 --match-head-commit $H
verify 12" ] && pass "steps run in order, each once, with the pr, head, org and repo filled" || fail "order" "$(cat "$L")"
grep -rq "merged #12 at $H" "$CM_HOME/lanes" 2>/dev/null && pass "the merge is journalled in the pr-sweeper lane journal" || fail "journal" "$(ls -R "$CM_HOME" 2>&1 | head -5)"

cfg "echo NOT_READY review=NONE" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: evidence' <<<"$OUT" && ! grep -q '^merge' "$L" && pass "evidence not ready: refused, nothing merged" || fail "not ready" "rc=$RC $OUT"
cfg "echo MERGE_READY; exit 1" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ! grep -q '^merge' "$L" && pass "evidence that says ready but exits non-zero: refused" || fail "ready rc" "rc=$RC $OUT"
cfg "$GOOD_E" "exit 1" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: ci gate' <<<"$OUT" && ! grep -q '^merge' "$L" && pass "a failed ci gate: refused, nothing merged" || fail "ci" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "echo merge {pr} >> $L" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'no --match-head-commit' <<<"$OUT" && ! grep -q '^merge' "$L" && pass "a merge command without --match-head-commit {head} is refused" || fail "match-head" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "echo head moved --match-head-commit {head} >&2; exit 1" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q '^REFUSED #12: merge' <<<"$OUT" && ! grep -q '^verify' "$L" && pass "a failed merge (a moved head) is exit 3 and nothing is verified" || fail "merge fail" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "echo NOT_MERGED; exit 1"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 4 ] && grep -q 'NOT VERIFIED' <<<"$OUT" && pass "a merge that does not verify is exit 4: look now" || fail "verify" "rc=$RC $OUT"
cfg "$GOOD_E" "" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q '^ci gate: skipped' <<<"$OUT" && pass "an empty ci gate is skipped and says so" || fail "ci empty" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" --dry-run 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q "^merge: would run: .*--match-head-commit $H" <<<"$OUT" && ! grep -q '^merge' "$L" && pass "--dry-run runs the gates and merges nothing" || fail "dry" "rc=$RC $OUT"
: > "$L"
for bad in "12 abc" "x $H" "12 ${H^^}" "12"; do
  # shellcheck disable=SC2086  # the arguments are split on purpose
  "$M" $bad >/dev/null 2>&1; [ $? = 2 ] || { fail "usage '$bad'" "not exit 2"; continue; }
done; pass "a bad pr number or a non-40-hex head is a usage error (exit 2)"
[ ! -s "$L" ] && pass "usage errors run nothing" || fail "usage ran" "$(cat "$L")"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
