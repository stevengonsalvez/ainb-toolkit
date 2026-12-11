#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# merge.sh (test, #247 P-T12): the gate and the merge in one call, pinned to one head. Every step is a stub command named
# in a test config, so the test proves the order and the stops: evidence not ready or a failed ci gate merges nothing; a
# merge command without --match-head-commit {head} is refused; a failed merge command that does not verify is exit 3 and one that
# verifies (gh failed after the server merged) is exit 0; a merge that does not verify is exit 4; a good run merges once with the exact pr and head filled in and writes the journal; --dry-run merges nothing.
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
cfg() { # cfg <evidence> <ci> <merge> <verify> [env_prefix]; ORG_V and READY_V override the org and the ready value
  cat > "$ROOT/config.yaml" <<CFG
schema: concertmaster.config/v1
github: { org: "${ORG_V:-Acme}", main_repo: app, only_repos: [app] }
worktrees: { path_match: "/acme/", plugly_repo: app }
merge:
  command: "$3"
  env_prefix: "${5:-}"
  gates: { evidence: "$1", ready_value: "${READY_V-MERGE_READY}", ci_gate: "$2", verify_merged: "$4" }
CFG
  export CM_CONFIG="$ROOT/config.yaml"; : > "$L"
}
H=0123456789abcdef0123456789abcdef01234567
TOK=ghp_abcdefghijklmnop0123456789   # a fake token, never real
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
cfg "$GOOD_E" "$GOOD_C" "false --match-head-commit {head}" "echo verify {pr} >> $L; echo NOT_MERGED; exit 1"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q '^REFUSED #12: merge' <<<"$OUT" && grep -q '^verify 12' "$L" && ! grep -q '^merged #' <<<"$OUT" && pass "a failed merge that does not verify (a moved head) is exit 3, and verify ran" || fail "merge fail" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "false --match-head-commit {head}" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -qx 'merge: the command failed but the PR is merged' <<<"$OUT" && grep -qx "merged #12 at ${H:0:12}" <<<"$OUT" && grep -rq "merged #12 at $H" "$CM_HOME/lanes" \
  && pass "a merge command that fails after the server merged: verified, journalled, exit 0" || fail "failed but merged" "rc=$RC $OUT"
# a journal that cannot be written: the merge stands (exit 0) and the failure is the LAST line of the output
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
mkdir -p "$ROOT/home2"; : > "$ROOT/home2/lanes"
OUT="$(CM_HOME="$ROOT/home2" "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -qx "merged #12 at ${H:0:12}" <<<"$OUT" && [ "$(tail -n 1 <<<"$OUT" | cut -c1-13)" = "journal: FAIL" ] && pass "a journal failure is the last line of the output (the merge stands)" || fail "journal last" "rc=$RC $OUT"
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
for bad in "12 abc" "x $H" "12 ${H^^}" "12" "0012 $H" "0 $H" "12345678901 $H" "12 $H --dry-run extra" "12 $H foo" "12 $H --dry-run --dry-run"; do
  # shellcheck disable=SC2086  # the arguments are split on purpose
  "$M" $bad >/dev/null 2>&1; [ $? = 2 ] || { fail "usage '$bad'" "not exit 2"; continue; }
done; pass "a bad pr number or a non-40-hex head is a usage error (exit 2)"
[ ! -s "$L" ] && pass "usage errors run nothing" || fail "usage ran" "$(cat "$L")"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 1234567890 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -qx "merged #1234567890 at ${H:0:12}" <<<"$OUT" && pass "a ten-digit pr number is the longest accepted" || fail "pr ten digits" "rc=$RC $OUT"

# names that reach a command line or a path are plain: an org with a space, a double dot, a broken yaml: refused, nothing run
ORG_V="a b" cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: org or repo is not a plain name' <<<"$OUT" && [ ! -s "$L" ] && pass "an org with a space is refused, nothing run" || fail "org space" "rc=$RC $OUT"
ORG_V="Ac..me" cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: org or repo is not a plain name' <<<"$OUT" && [ ! -s "$L" ] && pass "an org holding .. is refused, nothing run" || fail "org dots" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; sed -i 's/main_repo: app/main_repo: a..b/' "$ROOT/config.yaml"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: org or repo is not a plain name' <<<"$OUT" && [ ! -s "$L" ] && pass "a repo holding .. is refused, nothing run" || fail "repo dots" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; printf 'merge: [unclosed\n  - x: : :\n' >> "$ROOT/config.yaml"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: config unreadable' <<<"$OUT" && [ ! -s "$L" ] && pass "a broken yaml is refused, nothing run" || fail "broken yaml" "rc=$RC $OUT"

# the evidence must BE the ready value: JSON .result equal to it, else the whole first line (or it and a space). Never a substring.
evout() { printf '%s\n' "$1" > "$ROOT/ev.out"; }   # what the evidence stub prints; it always exits 0
EV="cat $ROOT/ev.out"
refused_at_evidence() { # refused_at_evidence <label> <output>: exit 0 and this output is NOT ready: refused, nothing merged
  evout "$2"; cfg "$EV" "$GOOD_C" "$GOOD_M" "$GOOD_V"
  OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
  [ "$RC" = 1 ] && grep -q '^REFUSED #12: evidence' <<<"$OUT" && ! grep -q '^merge' "$L" && pass "exit 0 and $1: refused" || fail "$1" "rc=$RC $OUT"
}
refused_at_evidence "NOT_MERGE_READY as text" 'NOT_MERGE_READY'
refused_at_evidence "NOT_MERGE_READY as JSON" '{"result":"NOT_MERGE_READY","reasons":["review=NONE"]}'
refused_at_evidence "the value in a JSON reason, result NOT_READY" '{"result":"NOT_READY","reason":"MERGE_READY"}'
refused_at_evidence "the value in a JSON reasons list" '{"result":"NOT_READY","reasons":["MERGE_READY"]}'
refused_at_evidence "the value on a later line" "NOT_READY
MERGE_READY"
refused_at_evidence "the value after other words" 'status is MERGE_READY'
refused_at_evidence "the value glued to more letters" 'MERGE_READYX'
refused_at_evidence "a PR title holding the value" 'title: MERGE_READY please'
refused_at_evidence "two JSON documents, one ready" '{"result":"MERGE_READY"} {"result":"NOT_READY"}'
refused_at_evidence "a JSON array holding the value" '["MERGE_READY"]'
refused_at_evidence "empty output" ''
READY_V=READY; refused_at_evidence "ready_value READY and the output NOT_READY" 'NOT_READY'; unset READY_V
READY_V=""; printf 'MERGE_READY\n' > "$ROOT/ev.out"; cfg "$EV" "$GOOD_C" "$GOOD_M" "$GOOD_V"; unset READY_V
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: evidence' <<<"$OUT" && ! grep -q '^merge' "$L" && pass "an empty ready_value is refused" || fail "empty ready" "rc=$RC $OUT"
accepted_at_evidence() { # accepted_at_evidence <label> <output>
  evout "$2"; cfg "$EV" "$GOOD_C" "$GOOD_M" "$GOOD_V"
  OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
  [ "$RC" = 0 ] && grep -q '^merge' "$L" && pass "$1: ready" || fail "$1" "rc=$RC $OUT"
}
accepted_at_evidence "JSON .result MERGE_READY" '{"pr":12,"result":"MERGE_READY","reasons":[]}'
accepted_at_evidence "pretty JSON over several lines" '{
  "result": "MERGE_READY",
  "reasons": []
}'
accepted_at_evidence "the bare value" 'MERGE_READY'
accepted_at_evidence "the value and a space, then a detail" 'MERGE_READY head=abc'
READY_V=READY; accepted_at_evidence "ready_value READY and the output READY" 'READY'; unset READY_V

# a repo name may start with a dot (.github): the .. check is per name, not on the two joined
ORG_V="Acme." cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; sed -i 's/main_repo: app/main_repo: .github/' "$ROOT/config.yaml"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && pass "an org ending in a dot and a repo starting with one are not a .." || fail "dot join" "rc=$RC $OUT"
READY_V="   "; evout "   "; cfg "$EV" "$GOOD_C" "$GOOD_M" "$GOOD_V"; unset READY_V
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^evidence: FAIL merge.gates.ready_value is empty' <<<"$OUT" && ! grep -q '^merge' "$L" && pass "a blank ready_value is refused" || fail "blank ready" "rc=$RC $OUT"

# the pin: merge.command and env_prefix are one plain command. A character that could drop the pin is refused before any gate runs.
refused_merge_line() { # refused_merge_line <label> <merge.command> [env_prefix]
  cfg "$GOOD_E" "$GOOD_C" "$2" "$GOOD_V" "${3:-}"
  OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
  [ "$RC" = 1 ] && grep -q '^REFUSED #12: merge' <<<"$OUT" && [ ! -s "$L" ] && pass "refused before any gate: $1" || fail "$1" "rc=$RC calls=$(cat "$L") $OUT"
}
PIN='--match-head-commit {head}'
refused_merge_line "a # that comments the pin out" "gh pr merge {pr} # $PIN"
refused_merge_line "a ; that runs the pin as an argument of another command" "gh pr merge {pr}; echo '$PIN'"
refused_merge_line "a pipe" "gh pr merge {pr} $PIN | cat"
refused_merge_line "an & (a background job or &&)" "gh pr merge {pr} $PIN && echo done"
refused_merge_line "a \$( substitution" "gh pr merge {pr} $PIN \$(echo x)"
refused_merge_line "a backtick substitution" "gh pr merge {pr} $PIN \`echo x\`"
refused_merge_line "a newline" "gh pr merge {pr}\ntouch $ROOT/x $PIN"
refused_merge_line "a # in the env_prefix" "gh pr merge {pr} $PIN" "FOO=1 #"
refused_merge_line "a ; in the env_prefix" "gh pr merge {pr} $PIN" "FOO=1; echo hi"
refused_merge_line "a pin glued to another word" "gh pr merge {pr} x--match-head-commit {head}"
refused_merge_line "the pin with a different value" "gh pr merge {pr} --match-head-commit abc"

cfg "$GOOD_E" "$GOOD_C" "echo $TOK --match-head-commit {head}" "$GOOD_V"
OUT="$("$M" 12 "$H" --dry-run 2>&1)"; RC=$?
[ "$RC" = 0 ] && ! grep -q 'ghp_' <<<"$OUT" && grep -q '^merge: would run: <env_prefix> echo gh?_\*\*\* ' <<<"$OUT" && pass "--dry-run masks a token inside merge.command" || fail "dry token" "rc=$RC $OUT"
# a fake gh records its real argv: the pin arrives as two arguments, the flag and the full 40-hex head
mkdir -p "$ROOT/bin"; ARGV="$ROOT/gh.argv"
cat > "$ROOT/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${CM_TEST_ARGV:?}"
GH
chmod +x "$ROOT/bin/gh"
cfg "$GOOD_E" "$GOOD_C" "gh pr merge {pr} -R {org}/{repo} --merge --match-head-commit {head}" "$GOOD_V"
OUT="$(PATH="$ROOT/bin:$PATH" CM_TEST_ARGV="$ARGV" "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(cat "$ARGV")" = "pr
merge
12
-R
Acme/app
--merge
--match-head-commit
$H" ] && pass "gh gets --match-head-commit and the 40-hex head as two arguments" || fail "gh argv" "rc=$RC argv=$(tr '\n' ' ' < "$ARGV" 2>&1) $OUT"

# what a lead's context receives: --dry-run shows a fixed <env_prefix> marker, never its value; every printed command output has its
# escape sequences, CR and other non-printable bytes replaced, its GitHub tokens masked, and is cut to 200 characters after the mask
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V" "GH_TOKEN=$TOK"
OUT="$("$M" 12 "$H" --dry-run 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -qx "merge: would run: <env_prefix> echo merge Acme/app 12 --match-head-commit $H >> $L" <<<"$OUT" && ! grep -qE 'ghp_|GH_TOKEN' <<<"$OUT" \
  && pass "--dry-run prints the <env_prefix> marker, never the prefix" || fail "dry prefix" "rc=$RC $OUT"
cat > "$ROOT/bin/noisy.sh" <<NOISY
#!/usr/bin/env bash
printf 'start \033[31mred\033[0m\rafter-CR $TOK gho_ABCDEFGHIJKLMNOP12 github_pat_ABCDEFGHIJ1234567 \303\251 end\n'
exit 1
NOISY
chmod +x "$ROOT/bin/noisy.sh"
no_raw_bytes() { # no_raw_bytes <output>: no ESC, CR, token or token prefix; the masked token and "?" are there
  ! LC_ALL=C grep -q $'\033' <<<"$1" && ! LC_ALL=C grep -q $'\r' <<<"$1" && ! grep -qE 'ghp_|gho_|github_pat_|abcdefghijklmnop' <<<"$1" && grep -q 'gh?_\*\*\*' <<<"$1" && grep -q 'start ?\[31mred' <<<"$1"
}
cfg "bash $ROOT/bin/noisy.sh" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && no_raw_bytes "$OUT" && pass "a failed evidence prints no escape, CR or token" || fail "evidence noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
cfg "$GOOD_E" "bash $ROOT/bin/noisy.sh" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && no_raw_bytes "$OUT" && pass "a failed ci gate prints no escape, CR or token" || fail "ci noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
cfg "$GOOD_E" "$GOOD_C" "bash $ROOT/bin/noisy.sh --match-head-commit {head}" "echo NOT_MERGED; exit 1"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && no_raw_bytes "$OUT" && pass "a failed merge command prints no escape, CR or token" || fail "merge noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
cfg "$GOOD_E" "$GOOD_C" "false --match-head-commit {head}" "bash $ROOT/bin/noisy.sh"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && no_raw_bytes "$OUT" && pass "a failed verify after a failed merge command prints no escape, CR or token" || fail "verify-after-merge noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "bash $ROOT/bin/noisy.sh"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 4 ] && no_raw_bytes "$OUT" && pass "a failed verify prints no escape, CR or token" || fail "verify noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
printf '#!/usr/bin/env bash\nprintf "MERGED \\033[31m %s\\n" %s\n' "$TOK" "$TOK" > "$ROOT/bin/okline.sh"; chmod +x "$ROOT/bin/okline.sh"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "bash $ROOT/bin/okline.sh"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ! LC_ALL=C grep -q $'\033' <<<"$OUT" && ! grep -q 'ghp_' <<<"$OUT" && grep -q '^verify: ok MERGED ?\[31m gh?_\*\*\*' <<<"$OUT" && pass "the verify line of a good run is cleaned too" || fail "verify ok noise" "rc=$RC $OUT"
# a token that straddles character 200 is masked first and cut after, so no half of it shows
cat > "$ROOT/bin/long.sh" <<LONG
#!/usr/bin/env bash
printf '%0196d $TOK tail\n' 0
exit 1
LONG
chmod +x "$ROOT/bin/long.sh"
cfg "bash $ROOT/bin/long.sh" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
LINE="$(grep '^evidence: FAIL' <<<"$OUT")"
[ "$RC" = 1 ] && ! grep -q 'ghp' <<<"$OUT" && [ "${#LINE}" -le 215 ] && pass "a token across the 200-character cut is masked before the cut" || fail "cut order" "rc=$RC $OUT"

# one merge.sh per PR: a lock folder, removed on every exit, refused while held (and then left alone)
LOCKD="$CM_HOME/merge-12.lock"
mkdir -p "$LOCKD"; cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: another merge.sh for this PR holds' <<<"$OUT" && [ ! -s "$L" ] && [ -d "$LOCKD" ] && pass "a held lock refuses the run, runs nothing and stays" || fail "lock held" "rc=$RC calls=$(cat "$L") $OUT"
OUT="$("$M" 13 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && pass "a lock on one PR does not hold another PR" || fail "lock other pr" "rc=$RC $OUT"
rmdir "$LOCKD"
for how in "good|$GOOD_E|$GOOD_C|$GOOD_M|$GOOD_V|0" "evidence|echo NOT_READY|$GOOD_C|$GOOD_M|$GOOD_V|1" "ci|$GOOD_E|false|$GOOD_M|$GOOD_V|1" \
           "merge|$GOOD_E|$GOOD_C|false --match-head-commit {head}|false|3" "verify|$GOOD_E|$GOOD_C|$GOOD_M|false|4"; do
  IFS='|' read -r name e c m v want <<<"$how"
  cfg "$e" "$c" "$m" "$v"; "$M" 12 "$H" >/dev/null 2>&1; rc=$?
  [ "$rc" = "$want" ] && [ ! -e "$LOCKD" ] && pass "the lock is gone after a run that ends at $name (exit $want)" || fail "lock left ($name)" "rc=$rc want=$want"
done
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; "$M" 12 "$H" --dry-run >/dev/null 2>&1
[ ! -e "$LOCKD" ] && pass "the lock is gone after --dry-run" || fail "lock left (dry)" ""
# two runs for one PR overlap in time: the second is refused while the first holds the lock, then the first finishes
cfg "sleep 3; echo MERGE_READY" "$GOOD_C" "$GOOD_M" "$GOOD_V"
"$M" 12 "$H" > "$ROOT/first.out" 2>&1 & FIRST=$!
for _ in $(seq 1 50); do [ -d "$LOCKD" ] && break; sleep 0.1; done
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
wait "$FIRST"; RC1=$?
[ "$RC" = 1 ] && grep -q 'another merge.sh for this PR holds' <<<"$OUT" && [ "$RC1" = 0 ] && grep -qx "merged #12 at ${H:0:12}" "$ROOT/first.out" && [ "$(grep -c '^merge ' "$L")" = 1 ] && [ ! -e "$LOCKD" ] \
  && pass "two runs for one PR never overlap: one merges once, the other is refused" || fail "overlap" "second rc=$RC first rc=$RC1 calls=$(cat "$L") $OUT"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
