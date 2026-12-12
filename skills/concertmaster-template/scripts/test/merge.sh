#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# merge.sh (test, #247 P-T12): the gate and the merge in one call, pinned to one head. Every step is a stub command named
# in a test config, and a stub gh answers the PR read, so the test proves the order and the stops: evidence not ready or a
# failed ci gate merges nothing; merge.sh appends the pin and refuses a merge line that carries one or could drop it; a failed
# merge command is exit 0 only when the PR is MERGED at this head and verifies, else exit 3; a merge that does not verify is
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
# a stub gh on PATH: `pr view` answers $ROOT/view.json (no file: the read fails); anything else records its argv
mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/gh" <<GH
#!/usr/bin/env bash
if [ "\$1 \$2" = "pr view" ]; then printf '%s\n' "\${GH_HOST:-}" > "$ROOT/view.env"; printf '%s|' "\$@" >> "$ROOT/view.args"; echo >> "$ROOT/view.args"
  # view.seq, when it has lines, answers one read per line (OPEN, then MERGED ...); else view.json answers every read
  if [ -s "$ROOT/view.seq" ]; then head -n 1 "$ROOT/view.seq"; sed -i 1d "$ROOT/view.seq"; exit 0; fi; [ -z "\${GH_NOTICE:-}" ] || echo "a notice from gh" >&2; [ -r "$ROOT/view.json" ] || { echo "gh: network" >&2; exit 1; }; cat "$ROOT/view.json"; exit 0; fi
printf '%s\n' "\$@" > "\${CM_TEST_ARGV:-$ROOT/gh.argv}"; printf '%s\n' "\$*" >> "$L"
[ -z "\${GH_MERGE_RUN:-}" ] || exec bash "\$GH_MERGE_RUN"
exit "\${GH_MERGE_RC:-0}"
GH
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %s\n' "$L" > "$ROOT/bin/rec"
chmod +x "$ROOT/bin/gh" "$ROOT/bin/rec"; export PATH="$ROOT/bin:$PATH"
MC=fedcba9876543210fedcba9876543210fedcba98   # the merge commit the stub reports
view() { printf '{"state":"%s","headRefOid":"%s","mergeCommit":{"oid":"%s"}}\n' "$1" "$2" "$MC" > "$ROOT/view.json"; }   # view <state> <head>: what gh pr view answers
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
  export CM_CONFIG="$ROOT/config.yaml"; : > "$L"; : > "$ROOT/view.args"; : > "$ROOT/rv.args"; : > "$ROOT/view.seq"; view MERGED "$H"   # the PR read after the merge: MERGED at this head unless a test says otherwise
}
H=0123456789abcdef0123456789abcdef01234567
TOK=ghp_abcdefghijklmnop0123456789   # a fake token, never real
export CM_MERGE_REREAD_S=0
# merge.sh runs from a copy of the scripts folder whose review-verdict.sh and pr-evidence.sh are recording stubs: the review
# step passes unless RV_RC says otherwise, and the default evidence command prints ready JSON
CP="$ROOT/copy"; mkdir -p "$CP"; cp -R "$S/." "$CP/"
printf '#!/usr/bin/env bash\nprintf "%%s|" "$@" > %s\nsleep "${RV_SLEEP:-0}"\necho "CLEAN codex=APPROVED head=$2"\nexit "${RV_RC:-0}"\n' "$ROOT/rv.args" > "$CP/review-verdict.sh"
printf '#!/usr/bin/env bash\nprintf "%%s|" "$@" > %s\necho "{\\"result\\":\\"MERGE_READY\\"}"\n' "$ROOT/pe.args" > "$CP/pr-evidence.sh"
chmod +x "$CP/review-verdict.sh" "$CP/pr-evidence.sh"
M="$CP/merge.sh"
GOOD_E="echo evidence {pr} {head} >> $L; echo MERGE_READY"
GOOD_C="echo ci {pr} >> $L"
GOOD_M="gh pr merge {pr} -R {org}/{repo}"   # merge.sh appends --match-head-commit <head>
GOOD_V="echo verify {pr} >> $L; echo MERGED"

cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -qx "merged #12 at ${H:0:12}" <<<"$OUT" && pass "a good run merges and says so (exit 0)" || fail "good" "rc=$RC $OUT"
[ "$(cat "$L")" = "evidence 12 $H
ci 12
pr merge 12 -R Acme/app --match-head-commit $H
verify 12" ] && pass "steps run in order, each once, with the pr, head, org and repo filled" || fail "order" "$(cat "$L")"
grep -rq "merged #12 at $H" "$CM_HOME/lanes" 2>/dev/null && pass "the merge is journalled in the pr-sweeper lane journal" || fail "journal" "$(ls -R "$CM_HOME" 2>&1 | head -5)"

cfg "echo NOT_READY review=NONE" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: evidence' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "evidence not ready: refused, nothing merged" || fail "not ready" "rc=$RC $OUT"
cfg "echo MERGE_READY; exit 1" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ! grep -q '^pr merge' "$L" && pass "evidence that says ready but exits non-zero: refused" || fail "ready rc" "rc=$RC $OUT"
cfg "$GOOD_E" "exit 1" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: ci gate' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "a failed ci gate: refused, nothing merged" || fail "ci" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "gh pr merge {pr} -R {org}/{repo} --match-head-commit {head}" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'carries --match-head-commit' <<<"$OUT" && [ ! -s "$L" ] && pass "a merge command that carries the pin itself is refused (merge.sh appends it)" || fail "pin in config" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "echo verify {pr} >> $L; echo MERGED"; view OPEN "$H"
OUT="$(GH_MERGE_RC=1 "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q '^REFUSED #12: merge' <<<"$OUT" && ! grep -q '^verify 12' "$L" && ! grep -q '^merged #' <<<"$OUT" && pass "a failed merge with the PR still open is exit 3" || fail "merge fail" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; view MERGED 89abcdef0123456789abcdef0123456789abcdef
J0="$(cat "$CM_HOME"/lanes/*/* 2>/dev/null | grep -c 'merged #12')"
OUT="$(GH_MERGE_RC=1 "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q 'merged by someone else' <<<"$OUT" && ! grep -q '^merged #' <<<"$OUT" && [ "$(cat "$CM_HOME"/lanes/*/* 2>/dev/null | grep -c 'merged #12')" = "$J0" ] \
  && pass "a failed merge after someone else merged ANOTHER head is exit 3 and journals nothing" || fail "other head merged" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; rm -f -- "$ROOT/view.json"
OUT="$(GH_MERGE_RC=1 "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q 'outcome unknown' <<<"$OUT" && ! grep -q '^merged #' <<<"$OUT" && pass "a failed merge whose PR cannot be read is exit 3, outcome unknown" || fail "unknown outcome" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; view MERGED "$H"
OUT="$(GH_MERGE_RC=1 "$M" 12 "$H" 2>&1)"; RC=$?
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
# the PR is read after EVERY merge command: a 0 exit is not proof that this head merged
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; view MERGED 89abcdef0123456789abcdef0123456789abcdef
J0="$(cat "$CM_HOME"/lanes/*/* 2>/dev/null | grep -c 'merged #12')"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q 'merged by someone else' <<<"$OUT" && ! grep -q '^merged #' <<<"$OUT" && [ "$(cat "$CM_HOME"/lanes/*/* 2>/dev/null | grep -c 'merged #12')" = "$J0" ] \
  && pass "a merge command that exits 0 while the PR was merged by someone else at another head is exit 3, nothing journaled" || fail "ok but other head" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; view OPEN "$H"
J0="$(cat "$CM_HOME"/lanes/*/* 2>/dev/null | grep -c 'merged #12')"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q 'not merged at this head' <<<"$OUT" && ! grep -q '^merged #' <<<"$OUT" && ! grep -q '^verify 12' "$L" && [ "$(wc -l < "$ROOT/view.args")" = 3 ] \
  && [ "$(cat "$CM_HOME"/lanes/*/* 2>/dev/null | grep -c 'merged #12')" = "$J0" ] \
  && pass "a merge command that exits 0 but leaves the PR open (--auto, a queue) is read 3 times, then exit 3: no verify, nothing journaled" || fail "ok but open" "rc=$RC reads=$(wc -l < "$ROOT/view.args") $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; rm -f -- "$ROOT/view.json"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q 'outcome unknown' <<<"$OUT" && ! grep -q '^verify 12' "$L" && [ "$(cat "$CM_HOME"/lanes/*/* 2>/dev/null | grep -c 'merged #12')" = "$J0" ] \
  && pass "a merge command that exits 0 whose PR cannot be read is exit 3, outcome unknown: no verify, nothing journaled" || fail "ok but unread" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; printf '{"state":"OPEN","headRefOid":"%s"}\n{"state":"MERGED","headRefOid":"%s"}\n' "$H" "$H" > "$ROOT/view.json"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q 'outcome unknown' <<<"$OUT" && pass "a PR read that holds two JSON objects is exit 3, outcome unknown (never the last one)" || fail "two objects" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$(GH_NOTICE=1 "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -qx "merged #12 at ${H:0:12}" <<<"$OUT" && pass "a notice gh prints on stderr does not break the PR read" || fail "gh notice" "rc=$RC $OUT"
[ "$(head -n 1 "$ROOT/view.args")" = "pr|view|12|-R|Acme/app|--json|state,headRefOid,mergeCommit|" ] && grep -rq "merged #12 at $H as $MC" "$CM_HOME/lanes" \
  && pass "the read asks this PR in this repo, and the journal records the head it proved and the merge commit" || fail "read args" "args=$(cat "$ROOT/view.args")"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "echo NOT_MERGED; exit 1"
OUT="$(GH_MERGE_RC=1 "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 4 ] && grep -q 'NOT VERIFIED' <<<"$OUT" && pass "a failed merge command, MERGED at this head, then not verified, is exit 4 (merged: look now)" || fail "failed merged unverified" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V" "GH_HOST=ghe-test.example.net"
OUT="$(env -u GH_HOST "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(cat "$ROOT/view.env")" = ghe-test.example.net ] && pass "the PR read after the merge runs with env_prefix (same host and token)" || fail "view prefix" "rc=$RC env=$(cat "$ROOT/view.env" 2>&1)"
# 1b: the review of record runs always, also behind a custom evidence command, and a failing one merges nothing
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$(RV_RC=1 "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: review' <<<"$OUT" && ! grep -q '^pr merge' "$L" && [ "$(cat "$ROOT/rv.args")" = "12|$H|" ] \
  && pass "a custom evidence command that says ready, with a failing review of record: refused at review, nothing merged" || fail "review step" "rc=$RC args=$(cat "$ROOT/rv.args") $OUT"
cfg "$GOOD_E" "$GOOD_C" "gh pr merge {pr} --repo {org}/{repo}" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && pass "the repo named as --repo {org}/{repo} is accepted" || fail "--repo form" "rc=$RC $OUT"
cfg "$GOOD_E" "none" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q '^ci gate: skipped' <<<"$OUT" && pass "a ci gate of none is skipped and says so" || fail "ci none" "rc=$RC $OUT"
cfg "$GOOD_E" "" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: ci gate' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "an empty ci gate is refused (fail closed), nothing merged" || fail "ci empty" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; sed -i 's/, ci_gate: "[^"]*"//' "$ROOT/config.yaml"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: ci gate' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "an absent ci gate is refused, nothing merged" || fail "ci absent" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" --dry-run 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q "^merge: would run: .*--match-head-commit $H" <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "--dry-run runs the gates and merges nothing" || fail "dry" "rc=$RC $OUT"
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
ORG_V="." cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: org or repo is not a plain name' <<<"$OUT" && [ ! -s "$L" ] && pass "an org that is a single dot is refused, nothing run" || fail "org dot" "rc=$RC $OUT"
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
  [ "$RC" = 1 ] && grep -q '^REFUSED #12: evidence' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "exit 0 and $1: refused" || fail "$1" "rc=$RC $OUT"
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
refused_at_evidence "the value and a reason after a space" 'MERGE_READY not: review BLOCK'
refused_at_evidence "two result keys, the last ready" '{"result":"NOT_READY","result":"MERGE_READY"}'
refused_at_evidence "the value, then a second line" "MERGE_READY
NOT_READY: review=BLOCK"
refused_at_evidence "the value and a parenthesis that is not the billing line" 'MERGE_READY (review=BLOCK)'
refused_at_evidence "JSON ready with reasons false" '{"result":"MERGE_READY","reasons":false}'
refused_at_evidence "JSON ready with two reasons keys" '{"result":"MERGE_READY","reasons":["review=BLOCK"],"reasons":[]}'
refused_at_evidence "a CR inside the value" "$(printf 'MERGE_\rREADY')"
refused_at_evidence "JSON ready with an escaped second reasons key" '{"result":"MERGE_READY","reasons":[],"re\u0061sons":["review=BLOCK"]}'
refused_at_evidence "JSON ready with an escaped reasons key before a plain empty one (jq keeps the last)" '{"result":"MERGE_READY","re\u0061sons":["review=BLOCK"],"reasons":[]}'
refused_at_evidence "JSON ready with reasons null" '{"result":"MERGE_READY","reasons":null}'
refused_at_evidence "JSON ready with a reason" '{"result":"MERGE_READY","reasons":["review=BLOCK"]}'
cfg "echo MERGE_READY >&2; echo NOT_READY" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: evidence' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "the value on stderr and NOT_READY on stdout: refused (stdout only is read)" || fail "stderr ready" "rc=$RC $OUT"
printf '#!/usr/bin/env bash\necho checking >&2\necho "{\\"result\\":\\"MERGE_READY\\"}"\n' > "$ROOT/bin/diag.sh"; chmod +x "$ROOT/bin/diag.sh"
cfg "bash $ROOT/bin/diag.sh" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q '^pr merge' "$L" && pass "a diagnostic on stderr before ready JSON on stdout: ready" || fail "stderr diag" "rc=$RC $OUT"
READY_V=READY; refused_at_evidence "ready_value READY and the output NOT_READY" 'NOT_READY'; unset READY_V
READY_V=""; printf 'MERGE_READY\n' > "$ROOT/ev.out"; cfg "$EV" "$GOOD_C" "$GOOD_M" "$GOOD_V"; unset READY_V
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: evidence' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "an empty ready_value is refused" || fail "empty ready" "rc=$RC $OUT"
accepted_at_evidence() { # accepted_at_evidence <label> <output>
  evout "$2"; cfg "$EV" "$GOOD_C" "$GOOD_M" "$GOOD_V"
  OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
  [ "$RC" = 0 ] && grep -q '^pr merge' "$L" && pass "$1: ready" || fail "$1" "rc=$RC $OUT"
}
accepted_at_evidence "JSON .result MERGE_READY" '{"pr":12,"result":"MERGE_READY","reasons":[]}'
accepted_at_evidence "pretty JSON over several lines" '{
  "result": "MERGE_READY",
  "reasons": []
}'
accepted_at_evidence "the bare value" 'MERGE_READY'
accepted_at_evidence "the billing line" 'MERGE_READY (billing mode, waived 1, never-start 0)'
accepted_at_evidence "the bare value with a CRLF ending" "$(printf 'MERGE_READY\r')"
accepted_at_evidence "the bare value and a blank line" "MERGE_READY
"
READY_V=READY; accepted_at_evidence "ready_value READY and the output READY" 'READY'; unset READY_V

# a repo name may start with a dot (.github): the .. check is per name, not on the two joined
ORG_V="Acme." cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; sed -i 's/main_repo: app/main_repo: .github/' "$ROOT/config.yaml"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && pass "an org ending in a dot and a repo starting with one are not a .." || fail "dot join" "rc=$RC $OUT"
READY_V="   "; evout "   "; cfg "$EV" "$GOOD_C" "$GOOD_M" "$GOOD_V"; unset READY_V
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^evidence: FAIL merge.gates.ready_value is empty' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "a blank ready_value is refused" || fail "blank ready" "rc=$RC $OUT"

# the pin: merge.command and env_prefix are one plain command. A character that could drop the pin is refused before any gate runs.
refused_merge_line() { # refused_merge_line <label> <merge.command> [env_prefix]
  cfg "$GOOD_E" "$GOOD_C" "$2" "$GOOD_V" "${3:-}"
  OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
  [ "$RC" = 1 ] && grep -q '^REFUSED #12: merge' <<<"$OUT" && [ ! -s "$L" ] && pass "refused before any gate: $1" || fail "$1" "rc=$RC calls=$(cat "$L") $OUT"
}
PIN='--match-head-commit {head}'
refused_merge_line "a # that comments the appended pin out" "gh pr merge {pr} -R {org}/{repo} #"
refused_merge_line "a ; that hands the pin to another command" "gh pr merge {pr} -R {org}/{repo}; echo"
refused_merge_line "a pipe" "gh pr merge {pr} -R {org}/{repo} | cat"
refused_merge_line "an & (a background job or &&)" "gh pr merge {pr} -R {org}/{repo} && echo"
refused_merge_line "a \$( substitution" "gh pr merge {pr} -R {org}/{repo} \$(echo x)"
refused_merge_line "a backtick substitution" "gh pr merge {pr} -R {org}/{repo} \`echo x\`"
refused_merge_line "a newline" "gh pr merge {pr} -R {org}/{repo}\ntouch $ROOT/x"
refused_merge_line "a # in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "FOO=1 #"
refused_merge_line "a ; in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "FOO=1; echo hi"
refused_merge_line "a pin glued to another word" "gh pr merge {pr} -R {org}/{repo} x--match-head-commit {head}"
refused_merge_line "the pin with a different value" "gh pr merge {pr} -R {org}/{repo} --match-head-commit abc"
refused_merge_line "two pins" "gh pr merge {pr} -R {org}/{repo} $PIN --match-head-commit ffffffffffffffffffffffffffffffffffffffff"
refused_merge_line "a pin inside a quoted body" "gh pr merge {pr} -R {org}/{repo} --squash --body ' $PIN '"
refused_merge_line "an open quote that would swallow the appended pin" "gh pr merge {pr} -R {org}/{repo} --body 'x"
refused_merge_line "a process substitution" "cat <(gh pr merge {pr} -R {org}/{repo} --squash)"
refused_merge_line "a heredoc" "gh pr merge {pr} -R {org}/{repo} --squash <<END"
refused_merge_line "a redirection" "gh pr merge {pr} -R {org}/{repo} --squash >/dev/null"
refused_merge_line "a backslash that glues the pin to a word" "gh pr merge {pr} -R {org}/{repo} --body x\\\\"
refused_merge_line "a subshell" "(gh pr merge {pr} -R {org}/{repo})"
refused_merge_line "an open paren alone" "gh pr merge {pr} -R {org}/{repo} --body x("
refused_merge_line "a double quote that would swallow the appended pin" 'gh pr merge {pr} -R {org}/{repo} --body \"x'
refused_merge_line "a pin in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "X=--match-head-commit"
refused_merge_line "an empty merge command" "   "
refused_merge_line "another repo after -R" "gh pr merge {pr} -R Acme/other --merge"
refused_merge_line "no repo named" "gh pr merge {pr} --merge"
refused_merge_line "a -- word before the appended pin" "gh pr merge {pr} -R {org}/{repo} --merge --"
refused_merge_line "a second repo glued to -R" "gh pr merge {pr} -RAcme/x -R {org}/{repo}"
refused_merge_line "a --repo= with another repo" "gh pr merge {pr} -R {org}/{repo} --repo=Acme/x"
refused_merge_line "no {pr} word" "gh pr merge 12 -R {org}/{repo}"
refused_merge_line "another PR as the first positional, {pr} later" "gh pr merge 99 -R {org}/{repo} --body {pr}"
refused_merge_line "{pr} twice" "gh pr merge {pr} -R {org}/{repo} --subject {pr}"
refused_merge_line "-R inside a flag cluster" "gh pr merge {pr} -R {org}/{repo} -mRAcme/x"
refused_merge_line "a bare \$ variable" "gh pr merge {pr} -R {org}/{repo} \$X"
refused_merge_line "a brace expansion" "gh pr merge {pr} -R {org}/{repo} {--auto,--merge}"
refused_merge_line "GH_REPO in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "GH_REPO=Acme/other"
refused_merge_line "--repo in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "--repo Acme/other"
refused_merge_line "an env_prefix word that is not NAME=value" "gh pr merge {pr} -R {org}/{repo}" "FOO"
# round 1 of the review of #266: the allowlist refuses each bypass the review named, word for word
refused_merge_line "--body {pr} then another PR" "gh pr merge --body {pr} 99 -R {org}/{repo} --squash"
refused_merge_line "-t {pr} then another PR" "gh pr merge -t {pr} 99 -R {org}/{repo}"
refused_merge_line "a trailing -b that would swallow the pin" "gh pr merge -R {org}/{repo} -t {pr} --squash -b"
refused_merge_line "-b after {pr} (it would take the pin as its value)" "gh pr merge {pr} -R {org}/{repo} -b"
refused_merge_line "--admin" "gh pr merge {pr} -R {org}/{repo} --squash --admin"
refused_merge_line "GH_MERGE_BYPASS in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "GH_MERGE_BYPASS=1"
refused_merge_line "sudo before gh" "sudo gh pr merge {pr} -R {org}/{repo}"
refused_merge_line "a glob that could spell --admin" "gh pr merge {pr} -R {org}/{repo} --[a]dmin"
refused_merge_line "a bare glob" "gh pr merge {pr} -R {org}/{repo} -*"
refused_merge_line "a ? glob" "gh pr merge {pr} -R {org}/{repo} --squas?"
refused_merge_line "a ~ word" "gh pr merge {pr} -R {org}/{repo} ~"
refused_merge_line "echo instead of gh" "echo {pr} -R {org}/{repo}"
refused_merge_line "env before gh" "env gh pr merge {pr} -R {org}/{repo}"
refused_merge_line "a NAME= word before gh" "GH_HOST=other.example gh pr merge {pr} -R {org}/{repo}"
refused_merge_line "-m-R (a cluster with a dash inside)" "gh pr merge {pr} -R {org}/{repo} -m-R"
refused_merge_line "the repo twice" "gh pr merge {pr} -R {org}/{repo} --repo {org}/{repo}"
refused_merge_line "a \$ in an env_prefix value" "gh pr merge {pr} -R {org}/{repo}" "GH_HOST=\$EVIL"
refused_merge_line "a \${} in an env_prefix value" "gh pr merge {pr} -R {org}/{repo}" "GH_TOKEN=\${OTHER_TOKEN}"
refused_merge_line "a ~ in an env_prefix value" "gh pr merge {pr} -R {org}/{repo}" "GH_HOST=~/y"
refused_merge_line "a * in an env_prefix value" "gh pr merge {pr} -R {org}/{repo}" "GH_HOST=*"
refused_merge_line "PATH in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "PATH=/tmp/evil:/usr/bin"
refused_merge_line "LD_PRELOAD in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "LD_PRELOAD=/tmp/x.so"
refused_merge_line "a name outside the list in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "FOO=1"
refused_merge_line "a CR in the env_prefix" "gh pr merge {pr} -R {org}/{repo}" "GH_HOST=a$(printf '\r')b"
cfg "$GOOD_E" "$GOOD_C" "gh pr merge {pr} -R {org}/{repo} --squash --admin" "$GOOD_V"; sed -i 's/^merge:$/merge:\n  allow_admin: true/' "$ROOT/config.yaml"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'never merges past branch protection' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "--admin is refused even with merge.allow_admin: true in the config" || fail "allow_admin" "rc=$RC $OUT $(cat "$L")"
# reads in sequence: OPEN after a 0 exit, then MERGED on the second read: merged, read twice
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; rm -f -- "$ROOT/view.json"
printf '{"state":"OPEN","headRefOid":"%s"}\n{"state":"MERGED","headRefOid":"%s","mergeCommit":{"oid":"%s"}}\n' "$H" "$H" "$MC" > "$ROOT/view.seq"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -qx "merged #12 at ${H:0:12}" <<<"$OUT" && [ "$(wc -l < "$ROOT/view.args")" = 2 ] && pass "an OPEN read then a MERGED read: merged, after two reads" || fail "seq reads" "rc=$RC reads=$(wc -l < "$ROOT/view.args") $OUT"
# a step that times out says so and is never ready: the review step here
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$(RV_SLEEP=5 CM_MERGE_STEP_TIMEOUT=1 "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^review: FAIL timed out after 1s' <<<"$OUT" && grep -q '^REFUSED #12: review' <<<"$OUT" && ! grep -q '^pr merge' "$L" \
  && pass "a review step that times out is named (timed out after 1s) and refused, nothing merged" || fail "review timeout" "rc=$RC $OUT"
cfg "$GOOD_E" "$GOOD_C" "gh pr merge {pr} --squash -R {org}/{repo} --delete-branch --auto" "$GOOD_V" "GH_HOST=ghe-test.example.net GH_TOKEN=x1"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && pass "allowlisted flags around the repo and an env_prefix of allowlisted names are accepted" || fail "allowlist ok" "rc=$RC $OUT"

cfg "$GOOD_E" "$GOOD_C" "gh pr merge {pr} -R {org}/{repo} $TOK" "$GOOD_V"
OUT="$("$M" 12 "$H" --dry-run 2>&1)"; RC=$?
[ "$RC" = 1 ] && ! grep -q 'ghp_' <<<"$OUT" && grep -q 'a word not shown' <<<"$OUT" && pass "a token inside merge.command is refused and never echoed" || fail "dry token" "rc=$RC $OUT"
# the fake gh records its real argv: the pin merge.sh appended arrives as the last two arguments, the flag and the full head
ARGV="$ROOT/gh.argv"
cfg "$GOOD_E" "$GOOD_C" "gh pr merge {pr} -R {org}/{repo} --merge" "$GOOD_V"
OUT="$(CM_TEST_ARGV="$ARGV" "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(cat "$ARGV")" = "pr
merge
12
-R
Acme/app
--merge
--match-head-commit
$H" ] && pass "gh gets --match-head-commit and the 40-hex head as two arguments" || fail "gh argv" "rc=$RC argv=$(tr '\n' ' ' < "$ARGV" 2>&1) $OUT"

# what a lead's context receives: --dry-run shows a fixed <env_prefix> marker, never its value; every printed command output has its
# escape sequences dropped, CR and other non-printable bytes replaced, its GitHub tokens masked, and is cut to 200 characters after the mask
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V" "GH_TOKEN=$TOK"
OUT="$("$M" 12 "$H" --dry-run 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -qx "merge: would run: <env_prefix> gh pr merge 12 -R Acme/app --match-head-commit $H" <<<"$OUT" && ! grep -qE 'ghp_|GH_TOKEN' <<<"$OUT" \
  && pass "--dry-run prints the <env_prefix> marker, never the prefix" || fail "dry prefix" "rc=$RC $OUT"
cat > "$ROOT/bin/noisy.sh" <<NOISY
#!/usr/bin/env bash
printf 'start \033[31mred\033[0m\rafter-CR $TOK gho_ABCDEFGHIJKLMNOP12 github_pat_ABCDEFGHIJ1234567 \303\251 end\n'
exit 1
NOISY
chmod +x "$ROOT/bin/noisy.sh"
no_raw_bytes() { # no_raw_bytes <output>: no ESC, CR, token or token prefix; the masked token and "?" are there
  ! LC_ALL=C grep -q $'\033' <<<"$1" && ! LC_ALL=C grep -q $'\r' <<<"$1" && ! grep -qE 'ghp_|gho_|github_pat_|abcdefghijklmnop' <<<"$1" && grep -q 'gh?_\*\*\*' <<<"$1" && grep -q 'start red' <<<"$1"
}
cfg "bash $ROOT/bin/noisy.sh" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && no_raw_bytes "$OUT" && pass "a failed evidence prints no escape, CR or token" || fail "evidence noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
cfg "$GOOD_E" "bash $ROOT/bin/noisy.sh" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && no_raw_bytes "$OUT" && pass "a failed ci gate prints no escape, CR or token" || fail "ci noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "echo NOT_MERGED; exit 1"; view OPEN "$H"
OUT="$(GH_MERGE_RUN="$ROOT/bin/noisy.sh" "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 3 ] && no_raw_bytes "$OUT" && pass "a failed merge command prints no escape, CR or token" || fail "merge noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "bash $ROOT/bin/noisy.sh"; view MERGED "$H"
OUT="$(GH_MERGE_RC=1 "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 4 ] && no_raw_bytes "$OUT" && pass "a failed verify after a failed merge command prints no escape, CR or token" || fail "verify-after-merge noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "bash $ROOT/bin/noisy.sh"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 4 ] && no_raw_bytes "$OUT" && pass "a failed verify prints no escape, CR or token" || fail "verify noise" "rc=$RC $(printf '%s' "$OUT" | od -c | head -5)"
printf '#!/usr/bin/env bash\nprintf "MERGED \\033[31m %s\\n" %s\n' "$TOK" "$TOK" > "$ROOT/bin/okline.sh"; chmod +x "$ROOT/bin/okline.sh"
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "bash $ROOT/bin/okline.sh"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ! LC_ALL=C grep -q $'\033' <<<"$OUT" && ! grep -q 'ghp_' <<<"$OUT" && grep -q '^verify: ok MERGED  gh?_\*\*\*' <<<"$OUT" && pass "the verify line of a good run is cleaned too" || fail "verify ok noise" "rc=$RC $OUT"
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

# one merge.sh per PR: a symlink to the holder's pid keyed by org, repo and PR, removed on every exit, refused while held (and
# then left alone); a holder that is gone is named, never taken over
LOCKD="$CM_HOME/merge-Acme-app-12.lock"
sleep 30 & HOLD=$!; ln -s "$HOLD" "$LOCKD"; cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "^REFUSED #12: another merge.sh for this PR holds .* (pid $HOLD)" <<<"$OUT" && [ ! -s "$L" ] && [ "$(readlink "$LOCKD")" = "$HOLD" ] \
  && pass "a held lock refuses the run, names the pid, runs nothing and stays" || fail "lock held" "rc=$RC calls=$(cat "$L") $OUT"
OUT="$("$M" 13 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && pass "a lock on one PR does not hold another PR" || fail "lock other pr" "rc=$RC $OUT"
ORG_V=Other cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && pass "a lock on PR 12 of one repo does not hold PR 12 of another org" || fail "lock other org" "rc=$RC $OUT"
kill "$HOLD" 2>/dev/null; wait "$HOLD" 2>/dev/null; cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "held by pid $HOLD, which is gone" <<<"$OUT" && [ ! -s "$L" ] && [ -L "$LOCKD" ] && pass "a lock whose pid is gone is named as stale and left for a person" || fail "lock stale" "rc=$RC $OUT"
rm -f -- "$LOCKD"
for how in "good|$GOOD_E|$GOOD_C|$GOOD_M|$GOOD_V|0" "evidence|echo NOT_READY|$GOOD_C|$GOOD_M|$GOOD_V|1" "ci|$GOOD_E|false|$GOOD_M|$GOOD_V|1" \
           "merge|$GOOD_E|$GOOD_C|$GOOD_M|false|3" "verify|$GOOD_E|$GOOD_C|$GOOD_M|false|4"; do
  IFS='|' read -r name e c m v want <<<"$how"
  cfg "$e" "$c" "$m" "$v"; mrc=0; [ "$name" != merge ] || { view OPEN "$H"; mrc=1; }; GH_MERGE_RC=$mrc "$M" 12 "$H" >/dev/null 2>&1; rc=$?
  [ "$rc" = "$want" ] && [ ! -L "$LOCKD" ] && pass "the lock is gone after a run that ends at $name (exit $want)" || fail "lock left ($name)" "rc=$rc want=$want"
done
cfg "$GOOD_E" "$GOOD_C" "$GOOD_M" "$GOOD_V"; "$M" 12 "$H" --dry-run >/dev/null 2>&1
[ ! -L "$LOCKD" ] && pass "the lock is gone after --dry-run" || fail "lock left (dry)" ""
# two runs for one PR overlap in time: the second is refused while the first holds the lock, then the first finishes
cfg "sleep 3; echo MERGE_READY" "$GOOD_C" "$GOOD_M" "$GOOD_V"
"$M" 12 "$H" > "$ROOT/first.out" 2>&1 & FIRST=$!
for _ in $(seq 1 50); do [ -L "$LOCKD" ] && break; sleep 0.1; done
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
wait "$FIRST"; RC1=$?
[ "$RC" = 1 ] && grep -q 'another merge.sh for this PR holds' <<<"$OUT" && [ "$RC1" = 0 ] && grep -qx "merged #12 at ${H:0:12}" "$ROOT/first.out" && [ "$(grep -c '^pr merge ' "$L")" = 1 ] && [ ! -L "$LOCKD" ] \
  && pass "two runs for one PR never overlap: one merges once, the other is refused" || fail "overlap" "second rc=$RC first rc=$RC1 calls=$(cat "$L") $OUT"

# the default evidence command (empty merge.gates.evidence) is pr-evidence.sh {pr} {head} --json: the recording stubs in the
# scripts copy prove the call is made, and that the review step (review-verdict.sh) runs behind it too
cfg "" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$CP/merge.sh" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(cat "$ROOT/pe.args" 2>/dev/null)" = "12|$H|--json|" ] && [ "$(cat "$ROOT/rv.args")" = "12|$H|" ] && pass "an empty evidence setting runs pr-evidence.sh {pr} {head} --json, and the review step still runs" || fail "default evidence" "rc=$RC args=$(cat "$ROOT/pe.args" 2>&1) $OUT"
# credentials beyond GitHub tokens are masked, and an escape sequence inside a token cannot split it past the mask
# fake AWS key ids, joined at run time so no key-shaped literal sits in this file (nothing to rotate)
AWS_AK="AKI""AABCDEFGHIJKLMNOP"; AWS_AS="ASI""AQRSTUVWXYZABCDEF"
cat > "$ROOT/bin/creds.sh" <<CREDS
#!/usr/bin/env bash
printf 'a Authorization: Bearer s3cr3tvalue1 b https://bob:pw0rd99@tail5ecret@git.example.com/x c x-access-token:tok9secret@h d $AWS_AK e ghp_\033[0mabcdefghijklmnop0123 f authorization: bearer s3cr3tvalue2 g $AWS_AS h GH_TOKEN=v1.s3cr3tvalue3 end\n'
exit 1
CREDS
chmod +x "$ROOT/bin/creds.sh"
cat > "$ROOT/bin/creds2.sh" <<'CREDS'
#!/usr/bin/env bash
printf 'i AUTHORIZATION:\tBearer\ts3cr3tvalue4 j {"Authorization":"Bearer s3cr3tvalue5"} k gh_token=s3cr3tvalue6 l https://:s3cr3tvalue7@h m ghp_abcd\001efghijklmnopqrst end\n'
exit 1
CREDS
chmod +x "$ROOT/bin/creds2.sh"
cfg "bash $ROOT/bin/creds2.sh" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ! grep -qE 's3cr3tvalue[4-7]|efghijklmnopqrst' <<<"$OUT" && grep -q 'gh?_\*\*\*' <<<"$OUT" && grep -q 'AUTHORIZATION: Bearer \*\*\*' <<<"$OUT" \
  && pass "an Authorization with tabs, one inside JSON, a lower-case *_token=, a url password with no user and a token with a control byte inside are masked" || fail "creds2" "rc=$RC $OUT"
cfg "bash $ROOT/bin/creds.sh" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ! grep -qE 's3cr3tvalue[123]|pw0rd99|tail5ecret|tok9secret|'"$AWS_AK|$AWS_AS"'|abcdefghijklmnop0123' <<<"$OUT" && grep -q 'Bearer \*\*\*' <<<"$OUT" && grep -q 'bob:\*\*\*@' <<<"$OUT" \
  && grep -q 'd AKIA\*\*\* e ' <<<"$OUT" && grep -q ' g ASIA\*\*\* h ' <<<"$OUT" \
  && pass "bearer headers in any case, a url password holding @, an x-access-token, a GH_TOKEN value, AWS key ids and a token split by an escape are masked" || fail "creds" "rc=$RC $OUT"
cat > "$ROOT/bin/creds4.sh" <<'CREDS'
#!/usr/bin/env bash
printf 'a password=pw0000001 b {"secret":"pw0000002"} c api_key=pw0000003 d aws_secret_access_key=pw0000004 e sk-ant-pw0000005 f eyJpw0000006abcdef.eyJx.sig g Cookie: session=pw0000007 h x-api-key: pw0000008 i --token pw0000009 j token=pwA,pw000000A k GH_TOKEN = pw000000B end\n'
exit 1
CREDS
chmod +x "$ROOT/bin/creds4.sh"
cfg "bash $ROOT/bin/creds4.sh" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ! grep -qE 'pw000000[0-9A-B]' <<<"$OUT" && pass "password, secret, api key, aws secret, sk-ant, a JWT, a cookie, x-api-key, --token, a comma token and a spaced = are masked" || fail "creds4" "rc=$RC $OUT"
cat > "$ROOT/bin/creds3.sh" <<'CREDS'
#!/usr/bin/env bash
printf 'n Authorization: Bearer "s3cr3tvalue8" o Authorization = Bearer s3cr3tvalue9 p GH_TOKEN: s3cr3tvalueA q {"token":"s3cr3tvalueB"} r ghp_abcd\303\251efghijklmnopqrst end\n'
exit 1
CREDS
chmod +x "$ROOT/bin/creds3.sh"
cfg "bash $ROOT/bin/creds3.sh" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ! grep -qE 's3cr3tvalue[89AB]|efghijklmnopqrst' <<<"$OUT" && grep -q 'gh?_\*\*\*' <<<"$OUT" \
  && pass "a quoted bearer value, Authorization with =, GH_TOKEN with a colon, a JSON token and a token split by a high byte are masked" || fail "creds3" "rc=$RC $OUT"
# every step is bounded: a step that outlives CM_MERGE_STEP_TIMEOUT fails, nothing merged
cfg "sleep 5; echo MERGE_READY" "$GOOD_C" "$GOOD_M" "$GOOD_V"
OUT="$(CM_MERGE_STEP_TIMEOUT=1 "$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^REFUSED #12: evidence' <<<"$OUT" && ! grep -q '^pr merge' "$L" && pass "a step that outlives CM_MERGE_STEP_TIMEOUT fails, nothing merged" || fail "timeout" "rc=$RC $OUT"
READY_V="$TOK"; evout "$TOK"; cfg "$EV" "$GOOD_C" "$GOOD_M" "$GOOD_V"; unset READY_V
OUT="$("$M" 12 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ! grep -q 'ghp_' <<<"$OUT" && grep -q '^evidence: ok gh?_\*\*\*' <<<"$OUT" && pass "the evidence ok line prints the ready value cleaned" || fail "ready raw" "rc=$RC $OUT"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
