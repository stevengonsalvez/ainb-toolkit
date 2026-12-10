#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# ready-gate.sh (test): a clean pre-flight plus a clean parity diff writes a clean receipt and --check passes; a red
# check (wrong output, a failing command, a timeout, a missing file, no checks), a parity difference or no parity pair
# writes a red receipt and --check refuses; no receipt and a stale receipt are refused; a red run replaces an older clean
# receipt; command output is not kept in the receipt. Touches nothing outside a mktemp dir.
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
mkdir -p "$HOME" "$CM_HOME" "$ROOT/pre"
printf 'A=1\nB=2\n' > "$ROOT/a.env"; printf 'A=x\nB=y\n' > "$ROOT/b.env"; printf 'A=x\n' > "$ROOT/short.env"
cfg() { # $1 = a.env side file, $2 = b.env side file (parity pair), rest of the config in $3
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
cat > "$ROOT/pre/good.yaml" <<'YAML'
checks:
  - { name: exact, cmd: "echo '  ready  '", expect: "ready" }
  - { name: regex, cmd: "echo staging-ok-42", expect_re: '^staging-ok-[0-9]+$' }
YAML

echo "--- clean"
cfg "$ROOT/a.env" "$ROOT/b.env"
OUT="$(CM_NOW=$T0 "$G" good)"; RC=$?
check "a clean pre-flight and a clean parity: exit 0" '[ "$RC" = 0 ] && printf "%s" "$OUT" | grep -q "clean: receipt written"'
check "the receipt is clean, holds each check by name and the parity lines" 'jq -e ".clean == true and .step == \"good\" and .at == 1800000000 and (.checks | map(.name) == [\"exact\", \"regex\"]) and .parity.ok == true" "$R/good.json" >/dev/null'
check "--check passes inside the age limit" 'CM_NOW=$((T0 + 3000)) "$G" --check good >/dev/null'
check "--check refuses a stale receipt (61 minutes)" 'O="$(CM_NOW=$((T0 + 3660)) "$G" --check good)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "older than 60 minutes"'
check "--check refuses a step with no receipt" 'O="$("$G" --check never)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "no receipt"'

echo "--- red"
cat > "$ROOT/pre/wrong.yaml" <<'YAML'
checks:
  - { name: wrong-output, cmd: "echo nope", expect: "ready" }
YAML
OUT="$(CM_NOW=$((T0 + 10)) "$G" wrong)"; RC=$?
check "a wrong output: exit 1, a red receipt, --check refuses with red" '[ "$RC" = 1 ] && jq -e ".clean == false" "$R/wrong.json" >/dev/null && O="$(CM_NOW=$((T0 + 11)) "$G" --check wrong)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "is red"'
cat > "$ROOT/pre/failcmd.yaml" <<'YAML'
checks:
  - { name: good-one, cmd: "echo ok", expect: "ok" }
  - { name: failing, cmd: "echo ok; exit 4", expect: "ok" }
YAML
check "a command that exits non-zero is red even with the right output" 'O="$("$G" failcmd)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "red: failing (the command exited 4)" && jq -e "(.checks | map(.ok) == [true, false]) and .clean == false" "$R/failcmd.json" >/dev/null'
cat > "$ROOT/pre/slow.yaml" <<'YAML'
checks:
  - { name: too-slow, cmd: "sleep 5; echo ok", expect: "ok" }
YAML
check "a check past check_timeout_s is red" '"$G" slow >/dev/null; [ "$?" = 1 ]'
cat > "$ROOT/pre/noexpect.yaml" <<'YAML'
checks:
  - { name: no-expectation, cmd: "echo ok" }
YAML
check "a check with no expect or expect_re is red" 'O="$("$G" noexpect)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "needs a name, a cmd and an expect"'
printf 'checks: []\n' > "$ROOT/pre/empty.yaml"
check "no checks is red" '"$G" empty >/dev/null; [ "$?" = 1 ]'
check "a missing preflight file is red and still writes a red receipt" 'O="$("$G" absent)"; [ "$?" = 1 ] && printf "%s" "$O" | grep -q "no preflight file" && jq -e ".clean == false" "$R/absent.json" >/dev/null'
check "a red run replaces an older clean receipt" 'CM_NOW=$T0 "$G" good >/dev/null; cp "$ROOT/pre/wrong.yaml" "$ROOT/pre/good.yaml"; CM_NOW=$((T0 + 5)) "$G" good >/dev/null; [ "$?" = 1 ] && jq -e ".clean == false" "$R/good.json" >/dev/null'

echo "--- parity decides too"
cat > "$ROOT/pre/good.yaml" <<'YAML'
checks:
  - { name: exact, cmd: "echo ready", expect: "ready" }
YAML
cfg "$ROOT/a.env" "$ROOT/short.env"
OUT="$("$G" good)"; RC=$?
check "a key in A and not in B: pre-flight green, parity red, exit 1" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "parity: parity p: A sets, B does not: B" && printf "%s" "$OUT" | grep -q "red: parity" && jq -e ".clean == false and .parity.ok == false" "$R/good.json" >/dev/null'
cfg ""
check "no parity pair configured is red, never clean" '"$G" good >/dev/null; [ "$?" = 1 ] && jq -e ".clean == false" "$R/good.json" >/dev/null'

echo "--- no command output in the receipt"
cfg "$ROOT/a.env" "$ROOT/b.env"
cat > "$ROOT/pre/leak.yaml" <<'YAML'
checks:
  - { name: prints-a-secret-shaped-value, cmd: "echo hunter2-sentinel", expect: "hunter2-sentinel" }
YAML
"$G" leak >/dev/null
check "the receipt does not hold what a check printed" '! grep -q "hunter2-sentinel" "$R/leak.json" && jq -e ".clean == true" "$R/leak.json" >/dev/null'

echo "--- usage"
"$G" >/dev/null 2>&1; A=$?; "$G" "Bad Step" >/dev/null 2>&1; B=$?; "$G" --check >/dev/null 2>&1; C=$?; "$G" ../x >/dev/null 2>&1; D=$?
check "no step, a bad step name, --check with no step and a path all exit 2" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$C" = 2 ] && [ "$D" = 2 ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
