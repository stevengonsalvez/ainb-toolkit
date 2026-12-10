#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# ready-gate.sh (test): a stub gh serves the head of each pull request. A clean pre-flight plus a clean parity diff writes a clean
# receipt bound to org/repo#number and the head, and --check passes; a red check, a parity difference, no parity pair, a multi-document
# pre-flight file, an unreadable head or a head that moves during the run leave a red receipt or none; a failed rerun REMOVES an earlier
# green receipt; a receipt for another pull request, repo or head is refused; a hand-written receipt, one with clean true beside a failed
# check or parity, one with no checks and one with an extra key are refused; no receipt and a stale one are refused; command output
# is not kept in the receipt. Touches nothing outside a mktemp dir.
#
#   scripts/test/ready-gate.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER CM_NOW
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-ready-gate.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME" "$ROOT/pre" "$ROOT/bin"
H1="$(printf '1%.0s' $(seq 1 40))"; H2="$(printf '2%.0s' $(seq 1 40))"
# stub gh: the head of acme-app#12 comes from head.acme-app.12; a seq.<repo>.<n> file, when present, serves one head per call (to move the head during a run)
cat > "$ROOT/bin/gh" <<STUB
#!/usr/bin/env bash
case "\$*" in
  "api repos/AcmeOrg/"*"/pulls/"*" --jq .head.sha")
    p="\${2#repos/AcmeOrg/}"; repo="\${p%%/*}"; n="\${p##*/}"
    if [ -s "$ROOT/seq.\$repo.\$n" ]; then head -n 1 "$ROOT/seq.\$repo.\$n"; tail -n +2 "$ROOT/seq.\$repo.\$n" > "$ROOT/seq.tmp"; mv "$ROOT/seq.tmp" "$ROOT/seq.\$repo.\$n"; exit 0; fi
    [ -f "$ROOT/head.\$repo.\$n" ] && { cat "$ROOT/head.\$repo.\$n"; [ -z "\${STUB_HEAD_FAIL:-}" ] || exit 7; exit 0; }
    echo "HTTP 404: Not Found" >&2; exit 1 ;;
  *) echo "unexpected gh call: \$*" >&2; exit 1 ;;
esac
STUB
chmod +x "$ROOT/bin/gh"; export PATH="$ROOT/bin:$PATH" CM_TEST=1
printf '%s\n' "$H1" > "$ROOT/head.acme-app.12"; printf '%s\n' "$H1" > "$ROOT/head.acme-app.13"; printf '%s\n' "$H1" > "$ROOT/head.acme-web.12"
printf 'A=1\nB=2\n' > "$ROOT/a.env"; printf 'A=x\nB=y\n' > "$ROOT/b.env"; printf 'A=x\n' > "$ROOT/short.env"
cfg() { # $1 = a.env side file, $2 = b.env side file (parity pair)
  { cat "$HERE/fixtures/config.test.yaml"
    printf 'ready_gate:\n  dir: %s\n  max_age_min: 60\n  check_timeout_s: 1\n' "$ROOT/pre"
    if [ -n "${1:-}" ]; then printf 'parity:\n  pairs:\n    - { name: p, a: { file: %s }, b: { file: %s } }\n' "$1" "$2"; fi
  } > "$ROOT/c.yaml"; export CM_CONFIG="$ROOT/c.yaml"
}
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
G="$SCRIPTS/ready-gate.sh"
R="$CM_HOME/receipts"
T0=1800000000
SUBJ=(--repo acme-app --pr 12)
rc_file() { printf '%s/%s.acmeorg_acme-app_%s.json' "$R" "$1" "$2"; }   # <step> <number>
cat > "$ROOT/pre/good.yaml" <<'YAML'
checks:
  - { name: exact, cmd: "echo '  ready  '", expect: "ready" }
  - { name: regex, cmd: "echo staging-ok-42", expect_re: '^staging-ok-[0-9]+$' }
YAML

echo "--- clean"
cfg "$ROOT/a.env" "$ROOT/b.env"
OUT="$(CM_NOW=$T0 "$G" good "${SUBJ[@]}")"; RC=$?
check "a clean pre-flight and a clean parity: exit 0" '[ "$RC" = 0 ] && printf "%s" "$OUT" | grep -q "clean: receipt written"'
GF="$(rc_file good 12)"
check "the receipt is clean and holds the key, the head, each check by name and the parity lines" 'jq -e ".clean == true and .version == 1 and .step == \"good\" and .key == \"acmeorg/acme-app#12\" and .head == \"$H1\" and .at == 1800000000 and (.checks | map(.name) == [\"exact\", \"regex\"]) and .parity.ok == true" "$GF" >/dev/null'
check "--check passes inside the age limit" 'CM_NOW=$((T0 + 3000)) "$G" --check good "${SUBJ[@]}" >/dev/null'
check "--check refuses a stale receipt (61 minutes)" 'O="$(CM_NOW=$((T0 + 3660)) "$G" --check good "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "older than 60 minutes"'
check "--check refuses a step with no receipt" 'O="$("$G" --check never "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "no receipt"'

echo "--- the receipt belongs to its subject"
check "another pull request (#13) has no receipt: refused" 'O="$(CM_NOW=$T0 "$G" --check good --repo acme-app --pr 13)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "no receipt"'
check "another repo (acme-web#12) has no receipt: refused" 'O="$(CM_NOW=$T0 "$G" --check good --repo acme-web --pr 12)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "no receipt"'
cp "$GF" "$(rc_file good 13)"
check "a copy of #12's receipt put under #13's name is refused: the key inside is for #12" 'O="$(CM_NOW=$T0 "$G" --check good --repo acme-app --pr 13)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "another pull request"'
rm -f "$(rc_file good 13)"
printf '%s\n' "$H2" > "$ROOT/head.acme-app.12"
check "the head moved after the run: the receipt is for an older head, refused" 'O="$(CM_NOW=$T0 "$G" --check good "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "older head"'
printf '%s\n' "$H1" > "$ROOT/head.acme-app.12"
check "...and passes again when the head is the one the receipt names" 'CM_NOW=$T0 "$G" --check good "${SUBJ[@]}" >/dev/null'
rm -f "$ROOT/head.acme-app.99"
check "--check with a head that cannot be read is refused, not passed" 'O="$(CM_NOW=$T0 "$G" --check good --repo acme-app --pr 99)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "could not be read"'

echo "--- a receipt that was not written by a clean run is refused"
mk() { # $1 = jq filter applied to the good receipt
  jq -c "$1" "$GF" > "$GF.new" && mv "$GF.new" "$GF.edit" && cp "$GF" "$GF.orig" && cp "$GF.edit" "$GF"
  O="$(CM_NOW=$T0 "$G" --check good "${SUBJ[@]}")"; RCX=$?; cp "$GF.orig" "$GF"; rm -f "$GF.edit" "$GF.orig"; [ "$RCX" = 1 ]
}
check "a hand-written receipt of {step, at, clean: true} is refused" 'printf "{\"step\":\"good\",\"at\":1800000000,\"clean\":true}" > "$GF"; O="$(CM_NOW=$T0 "$G" --check good "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "unreadable or not of the expected shape"'
CM_NOW=$T0 "$G" good "${SUBJ[@]}" >/dev/null
check "clean: true beside a failed check is refused" 'mk ".checks[0].ok = false" && printf "%s" "$O" | grep -q "not all ok"'
check "clean: true with parity.ok false is refused" 'mk ".parity.ok = false" && printf "%s" "$O" | grep -q "not all ok"'
check "clean: true with an empty checks list is refused" 'mk ".checks = []" && printf "%s" "$O" | grep -q "not all ok"'
check "a check that is ok but has no name is refused" 'mk ".checks[0].name = \"\"" && printf "%s" "$O" | grep -q "not all ok"'
check "an extra key in the receipt is refused" 'mk ". + {extra: 1}" && printf "%s" "$O" | grep -q "unreadable or not of the expected shape"'
check "a missing key (no head) is refused" 'mk "del(.head)" && printf "%s" "$O" | grep -q "unreadable or not of the expected shape"'
check "a wrong version is refused" 'mk ".version = 2" && printf "%s" "$O" | grep -q "unreadable or not of the expected shape"'
check "the real receipt still passes after all that" 'CM_NOW=$T0 "$G" --check good "${SUBJ[@]}" >/dev/null'

echo "--- red"
cat > "$ROOT/pre/wrong.yaml" <<'YAML'
checks:
  - { name: wrong-output, cmd: "echo nope", expect: "ready" }
YAML
OUT="$(CM_NOW=$((T0 + 10)) "$G" wrong "${SUBJ[@]}")"; RC=$?
check "a wrong output: exit 1, a red receipt, --check refuses with red" '[ "$RC" = 1 ] && jq -e ".clean == false" "$(rc_file wrong 12)" >/dev/null && O="$(CM_NOW=$((T0 + 11)) "$G" --check wrong "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "is red"'
cat > "$ROOT/pre/failcmd.yaml" <<'YAML'
checks:
  - { name: good-one, cmd: "echo ok", expect: "ok" }
  - { name: failing, cmd: "echo ok; exit 4", expect: "ok" }
YAML
check "a command that exits non-zero is red even with the right output" 'O="$("$G" failcmd "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "red: failing (the command exited 4)" && jq -e "(.checks | map(.ok) == [true, false]) and .clean == false" "$(rc_file failcmd 12)" >/dev/null'
cat > "$ROOT/pre/slow.yaml" <<'YAML'
checks:
  - { name: too-slow, cmd: "sleep 5; echo ok", expect: "ok" }
YAML
check "a check past check_timeout_s is red" '"$G" slow "${SUBJ[@]}" >/dev/null; [ "$?" = 1 ]'
cat > "$ROOT/pre/noexpect.yaml" <<'YAML'
checks:
  - { name: no-expectation, cmd: "echo ok" }
YAML
check "a check with no expect or expect_re is red" 'O="$("$G" noexpect "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "needs a name, a cmd and an expect"'
printf 'checks: []\n' > "$ROOT/pre/empty.yaml"
check "no checks is red" '"$G" empty "${SUBJ[@]}" >/dev/null; [ "$?" = 1 ]'
check "a missing preflight file is red and still writes a red receipt" 'O="$("$G" absent "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "no preflight file" && jq -e ".clean == false" "$(rc_file absent 12)" >/dev/null'
cat > "$ROOT/pre/multi.yaml" <<'YAML'
checks:
  - { name: first, cmd: "echo ok", expect: "ok" }
---
checks:
  - { name: second, cmd: "echo nope", expect: "ok" }
YAML
check "a pre-flight file of more than one YAML document is red (its checks are not silently skipped)" 'O="$("$G" multi "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "not exactly one YAML document" && jq -e ".clean == false" "$(rc_file multi 12)" >/dev/null'

echo "--- a failed rerun never leaves the earlier green receipt in place"
CM_NOW=$T0 "$G" good "${SUBJ[@]}" >/dev/null; [ -f "$GF" ] || echo "setup: no green receipt"
cp "$ROOT/pre/good.yaml" "$ROOT/pre/good.keep"; cp "$ROOT/pre/wrong.yaml" "$ROOT/pre/good.yaml"
check "the check now fails: the rerun replaces the green receipt with a red one" '"$G" good "${SUBJ[@]}" >/dev/null; [ "$?" = 1 ] && jq -e ".clean == false" "$GF" >/dev/null && ! CM_NOW=$T0 "$G" --check good "${SUBJ[@]}" >/dev/null'
cp "$ROOT/pre/good.keep" "$ROOT/pre/good.yaml"; CM_NOW=$T0 "$G" good "${SUBJ[@]}" >/dev/null
mv "$ROOT/head.acme-app.12" "$ROOT/head.keep"
check "the head cannot be read on the rerun: it fails (exit 1) and the earlier green receipt is GONE, not left behind" '"$G" good "${SUBJ[@]}" >/dev/null 2>&1; [ "$?" = 1 ] && [ ! -e "$GF" ]'
mv "$ROOT/head.keep" "$ROOT/head.acme-app.12"
CM_NOW=$T0 "$G" good "${SUBJ[@]}" >/dev/null
printf '%s\n%s\n' "$H1" "$H2" > "$ROOT/seq.acme-app.12"
check "the head moves while the checks run (H1 then H2): refused, exit 1, no receipt written, the earlier green one gone" 'O="$("$G" good "${SUBJ[@]}")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "moved from" && [ ! -e "$GF" ]'
rm -f "$ROOT/seq.acme-app.12"

echo "--- parity decides too"
cat > "$ROOT/pre/good.yaml" <<'YAML'
checks:
  - { name: exact, cmd: "echo ready", expect: "ready" }
YAML
cfg "$ROOT/a.env" "$ROOT/short.env"
OUT="$("$G" good "${SUBJ[@]}")"; RC=$?
check "a key in A and not in B: pre-flight green, parity red, exit 1" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "parity: parity p: A sets, B does not: B" && printf "%s" "$OUT" | grep -q "red: parity" && jq -e ".clean == false and .parity.ok == false" "$GF" >/dev/null'
cfg ""
check "no parity pair configured is red, never clean" '"$G" good "${SUBJ[@]}" >/dev/null; [ "$?" = 1 ] && jq -e ".clean == false" "$GF" >/dev/null'

echo "--- no command output in the receipt"
cfg "$ROOT/a.env" "$ROOT/b.env"
cat > "$ROOT/pre/leak.yaml" <<'YAML'
checks:
  - { name: prints-a-secret-shaped-value, cmd: "echo hunter2-sentinel", expect: "hunter2-sentinel" }
YAML
"$G" leak "${SUBJ[@]}" >/dev/null
check "the receipt does not hold what a check printed" '! grep -q "hunter2-sentinel" "$(rc_file leak 12)" && jq -e ".clean == true" "$(rc_file leak 12)" >/dev/null'

echo "--- the head: gh's exit status is kept, and --check may be given the head it was already read"
CM_NOW=$T0 "$G" good "${SUBJ[@]}" >/dev/null
STUB_HEAD_FAIL=1 CM_NOW=$T0 "$G" --check good "${SUBJ[@]}" >/dev/null 2>&1; A=$?
check "gh prints the right sha and then exits non-zero (a timeout, a broken pipe): the head is refused, not accepted" '[ "$A" = 1 ]'
STUB_HEAD_FAIL=1 "$G" good "${SUBJ[@]}" >/dev/null 2>&1; A=$?
check "...and a run with such a head exits 1 and writes no receipt" '[ "$A" = 1 ] && [ ! -e "$GF" ]'
CM_NOW=$T0 "$G" good "${SUBJ[@]}" >/dev/null
printf '#!/usr/bin/env bash\nexit 9\n' > "$ROOT/bin/gh.off"; mkdir -p "$ROOT/nogh"; ln -sf "$(command -v jq)" "$ROOT/nogh/jq"
check "--check with --head <the sha the caller read> passes without calling gh at all (gh that always fails)" 'cp "$ROOT/bin/gh" "$ROOT/bin/gh.real"; cp "$ROOT/bin/gh.off" "$ROOT/bin/gh"; CM_NOW=$T0 "$G" --check good "${SUBJ[@]}" --head "$H1" >/dev/null; A=$?; cp "$ROOT/bin/gh.real" "$ROOT/bin/gh"; [ "$A" = 0 ]'
check "--check --head with another sha refuses (the receipt names H1)" 'O="$(CM_NOW=$T0 "$G" --check good "${SUBJ[@]}" --head "$H2")"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "older head"'
"$G" good "${SUBJ[@]}" --head "$H1" >/dev/null 2>&1; A=$?; "$G" --check good "${SUBJ[@]}" --head short >/dev/null 2>&1; B=$?
check "--head is refused for a run, and a malformed --head is refused (exit 2)" '[ "$A" = 2 ] && [ "$B" = 2 ]'

echo "--- usage"
"$G" >/dev/null 2>&1; A=$?; "$G" "Bad Step" "${SUBJ[@]}" >/dev/null 2>&1; B=$?; "$G" --check >/dev/null 2>&1; C=$?; "$G" ../x "${SUBJ[@]}" >/dev/null 2>&1; D=$?
"$G" good >/dev/null 2>&1; E=$?; "$G" good --repo acme-app >/dev/null 2>&1; F=$?; "$G" good --repo "bad repo" --pr 1 >/dev/null 2>&1; G2=$?; "$G" good --repo acme-app --pr 0 >/dev/null 2>&1; H=$?
check "no step, a bad step, --check with no step, a path, and a missing, bad or zero repo or number all exit 2" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$C" = 2 ] && [ "$D" = 2 ] && [ "$E" = 2 ] && [ "$F" = 2 ] && [ "$G2" = 2 ] && [ "$H" = 2 ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
