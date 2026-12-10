#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# state.sh (test): init makes a valid state file and never overwrites; set and get work on dotted paths under pins,
# budgets and threads and keep the shape; JSON and string values; a bad path, a credential-shaped value and a path outside
# the three sections are refused; the log names who and when and ROTATES to an archive at the configured size; check
# refuses a state path that does not exist (and a file that is not state); JSON false and null keep their type; a failed
# rename is an error; the lock keeps two writers from losing an update, a dead owner's lock is cleared, and init never
# overwrites an update made after its own check. Touches nothing outside a mktemp dir.
#
#   scripts/test/state.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER CM_STATE_FILE CM_STATE_LOG CM_WHO
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-state.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'state:\n  log_max_bytes: 200\n'; } > "$ROOT/c.yaml"; export CM_CONFIG="$ROOT/c.yaml"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
# waitfor <file>: wait up to 10s for a file to appear (the test-only gates of state.sh touch <prefix>.ready)
waitfor() { local n=0; while [ ! -e "$1" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done; [ -e "$1" ]; }
S="$SCRIPTS/state.sh"
F="$CM_HOME/state.json"; L="$CM_HOME/state.log"; A="$CM_HOME/state-archive"

echo "--- the tick refuses a path that does not exist"
OUT="$("$S" check)"; RC=$?
check "check: no state file: exit 1 and the path is named" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "the state path does not exist: $F"'
check "get and set refuse too, and create nothing" '"$S" get pins.x >/dev/null 2>&1; A1=$?; "$S" set pins.x 1 >/dev/null 2>&1; A2=$?; [ "$A1" = 1 ] && [ "$A2" = 1 ] && [ ! -e "$F" ]'
CM_STATE_FILE="$ROOT/nodir/deeper/state.json" "$S" check >/dev/null; check "a state path in a directory that does not exist is refused" '[ "$?" = 1 ]'
printf '{"hello":"world"}\n' > "$ROOT/other.json"
CM_STATE_FILE="$ROOT/other.json" "$S" check >/dev/null; check "a file that is not a state file is refused" '[ "$?" = 1 ]'

{ cat "$HERE/fixtures/config.test.yaml"; printf 'state:\n  path: "~/tilde-state.json"\n'; } > "$ROOT/tilde.yaml"
check "a ~/ path in the config is expanded under HOME" 'CM_CONFIG="$ROOT/tilde.yaml" "$S" init >/dev/null && [ -f "$HOME/tilde-state.json" ]'

echo "--- init, set, get"
"$S" init >/dev/null
check "init writes the empty shape and check passes" '"$S" check >/dev/null && [ "$(jq -c . "$F")" = "{\"version\":1,\"pins\":{},\"budgets\":{},\"threads\":{}}" ]'
"$S" set pins.release v1.2.3 >/dev/null; "$S" set budgets.lane-a.hours 12 >/dev/null; "$S" set threads.t1 '{"title":"open ask","owner":"lane-a"}' >/dev/null
check "a string, a number and an object are stored with their types" '[ "$("$S" get pins.release)" = "\"v1.2.3\"" ] && [ "$("$S" get budgets.lane-a.hours)" = 12 ] && [ "$("$S" get threads.t1.owner)" = "\"lane-a\"" ]'
check "get with no path prints the whole file" '[ "$("$S" get | jq -r ".pins.release")" = v1.2.3 ]'
check "init does not overwrite an existing state" '"$S" init >/dev/null && [ "$("$S" get pins.release)" = "\"v1.2.3\"" ]'
check "a missing value is exit 1" '"$S" get pins.nothing >/dev/null 2>&1; [ "$?" = 1 ]'
TOK="ghp_$(printf 'a%.0s' $(seq 1 36))"   # built at run time: no token-shaped literal in the file
"$S" set ../x 1 >/dev/null 2>&1; A1=$?; "$S" set version 2 >/dev/null 2>&1; A2=$?; "$S" set pins 1 >/dev/null 2>&1; A3=$?; "$S" set pins.tok "$TOK" >/dev/null 2>&1; A4=$?; "$S" set 'pins.a b' 1 >/dev/null 2>&1; A5=$?
check "a path outside the sections, a bare section, a bad path and a credential-shaped value are refused" '[ "$A1" = 2 ] && [ "$A2" = 2 ] && [ "$A3" = 2 ] && [ "$A4" = 1 ] && [ "$A5" = 2 ]'
check "the shape survived all of them" '"$S" check >/dev/null && ! grep -q "$TOK" "$F"'

echo "--- JSON false and null keep their type"
"$S" set pins.f false >/dev/null; "$S" set pins.n null >/dev/null; "$S" set pins.t true >/dev/null; "$S" set pins.e "" >/dev/null; "$S" set pins.v v1.2.3 >/dev/null
check "false and null are stored as JSON, not as strings" '[ "$(jq -c ".pins.f" "$F")" = false ] && [ "$(jq -c ".pins.n" "$F")" = null ] && [ "$(jq -c ".pins | has(\"n\")" "$F")" = true ] && [ "$(jq -c ".pins.t" "$F")" = true ]'
check "an empty value and a non-JSON value stay strings" '[ "$(jq -c ".pins.e" "$F")" = "\"\"" ] && [ "$(jq -c ".pins.v" "$F")" = "\"v1.2.3\"" ]'
check "get of a stored false prints false and exits 0" 'OUT="$("$S" get pins.f)"; [ "$?" = 0 ] && [ "$OUT" = false ]'
check "get of a stored null prints null and exits 0" 'OUT="$("$S" get pins.n)"; [ "$?" = 0 ] && [ "$OUT" = null ]'
check "get of a path that does not exist still exits 1 and says so" 'ERR="$("$S" get pins.nope 2>&1 >/dev/null)"; [ "$?" = 1 ] && printf "%s" "$ERR" | grep -q "no value at pins.nope" && "$S" get pins.f.x >/dev/null 2>&1; [ "$?" = 1 ]'

echo "--- the lock: no lost update, a dead owner is cleared, a live owner is waited for"
G="$ROOT/g-set"
CM_TEST=1 CM_STATE_GATE_HELD="$G" "$S" set pins.held 1 >/dev/null 2>&1 & PA=$!
waitfor "$G.ready"; R1=$?
"$S" set pins.other 2 >/dev/null 2>&1 & PB=$!
sleep 0.5; : > "$G.go"
wait "$PA"; RA=$?; wait "$PB"; RB=$?
check "two concurrent sets on different keys: both keys survive (fails with the lock removed)" '[ "$R1" = 0 ] && [ "$RA" = 0 ] && [ "$RB" = 0 ] && [ "$("$S" get pins.held)" = 1 ] && [ "$("$S" get pins.other)" = 2 ]'
check "the lock and its temp files are gone afterwards" '[ ! -e "$F.lock" ] && [ -z "$(ls "$CM_HOME" | grep "^state.json\." )" ]'

DEAD="$(sh -c 'echo $$')"
mkdir "$F.lock" && printf '%s\n' "$DEAD" > "$F.lock/pid"
check "a lock left by a dead owner is cleared and the write goes through" '"$S" set pins.after-dead 1 >/dev/null 2>&1 && [ "$("$S" get pins.after-dead)" = 1 ] && [ ! -e "$F.lock" ]'
mkdir "$F.lock" && printf '%s\n' "$DEAD" > "$F.lock/pid"
"$S" set pins.d1 1 >/dev/null 2>&1 & PA=$!; "$S" set pins.d2 2 >/dev/null 2>&1 & PB=$!
wait "$PA"; RA=$?; wait "$PB"; RB=$?
check "two writers finding the same dead lock both succeed and both keys are stored" '[ "$RA" = 0 ] && [ "$RB" = 0 ] && [ "$("$S" get pins.d1)" = 1 ] && [ "$("$S" get pins.d2)" = 2 ] && [ ! -e "$F.lock" ]'
mkdir "$F.lock" && printf '%s\n' "$$" > "$F.lock/pid"
ERR="$(CM_STATE_LOCK_TRIES=2 "$S" set pins.live 1 2>&1)"; RC=$?
check "a lock held by a live owner is refused after the wait, naming the lock, and left in place" '[ "$RC" = 1 ] && printf "%s" "$ERR" | grep -q "$F.lock" && [ -e "$F.lock/pid" ] && ! "$S" get pins.live >/dev/null 2>&1'
rm -f "$F.lock/pid"; rmdir "$F.lock"

echo "--- a failed rename is an error, init goes through a rename under the lock"
mkdir "$ROOT/fakebin"; REALMV="$(command -v mv)"; export REALMV
printf '#!/bin/sh\nfor a; do d="$a"; done\ncase "$d" in */state.json) exit 1 ;; esac\nexec "$REALMV" "$@"\n' > "$ROOT/fakebin/mv"; chmod +x "$ROOT/fakebin/mv"
BEFORE="$(cat "$F")"
OUT="$(PATH="$ROOT/fakebin:$PATH" "$S" set pins.lost 1 2>&1)"; RC=$?
check "set: a failed rename exits non-zero, does not say 'set', keeps the file and leaves no temp file or lock" '[ "$RC" != 0 ] && ! printf "%s" "$OUT" | grep -q "^state: set" && [ "$(cat "$F")" = "$BEFORE" ] && [ ! -e "$F.lock" ] && [ -z "$(ls "$CM_HOME" | grep "^state.json\." )" ]'
FI="$ROOT/fresh/state.json"
OUT="$(PATH="$ROOT/fakebin:$PATH" CM_STATE_FILE="$FI" "$S" init 2>&1)"; RC=$?
check "init: a failed write exits non-zero and leaves no empty or partial state file, temp file or lock" '[ "$RC" != 0 ] && ! printf "%s" "$OUT" | grep -q "created" && [ ! -e "$FI" ] && [ -z "$(ls "$ROOT/fresh" | grep "^state.json\.")" ]'
CM_STATE_FILE="$FI" "$S" init >/dev/null; check "init without the failure still creates a valid state" 'CM_STATE_FILE="$FI" "$S" check >/dev/null'
FJ="$ROOT/race/state.json"; G="$ROOT/g-init"
CM_TEST=1 CM_STATE_GATE_PRELOCK="$G" CM_STATE_FILE="$FJ" "$S" init >/dev/null 2>&1 & PA=$!
waitfor "$G.ready"; R1=$?
CM_STATE_FILE="$FJ" "$S" init >/dev/null 2>&1; CM_STATE_FILE="$FJ" "$S" set pins.x 1 >/dev/null 2>&1
: > "$G.go"; wait "$PA"; RA=$?
check "an init that checked before another init and a set does not overwrite the update (fails without the re-check under the lock)" '[ "$R1" = 0 ] && [ "$RA" = 0 ] && [ "$(CM_STATE_FILE="$FJ" "$S" get pins.x)" = 1 ]'

echo "--- the log and its rotation"
CM_WHO=lane-a "$S" log "pinned the release"; sleep 1
check "a log line: time, who, text" '[ "$(wc -l < "$L" | tr -d " ")" = 1 ] && grep -Eq "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z lane-a pinned the release$" "$L"'
NL=$'\n'
check "the default writer is concertmaster; control characters become spaces" '"$S" log "line${NL}two" && tail -n 1 "$L" | grep -q " concertmaster line two$"'
check "a credential-shaped log text is refused and not written" 'N="$(wc -l < "$L" | tr -d " ")"; "$S" log "token $TOK" >/dev/null 2>&1; [ "$?" = 1 ] && [ "$(wc -l < "$L" | tr -d " ")" = "$N" ]'
for i in 1 2 3 4 5 6; do CM_WHO=lane-a "$S" log "filler entry number $i to grow the log past the limit of 200 bytes"; done
check "past log_max_bytes the log rotated: an archive exists and the live log is smaller than the limit plus one line" '[ "$(ls "$A" | wc -l | tr -d " ")" -ge 1 ] && [ "$(wc -c < "$L" | tr -d " ")" -lt 400 ]'
check "no line was lost across the rotation" '[ "$(cat "$A"/*.log "$L" | wc -l | tr -d " ")" = 8 ]'
check "the archive holds the oldest line" 'head -qn 1 "$A"/*.log | sort | head -n 1 | grep -q "lane-a pinned the release"'
"$S" log "" >/dev/null 2>&1; A1=$?; "$S" log "$(printf 'x%.0s' $(seq 1 501))" >/dev/null 2>&1; A2=$?
check "an empty and an over-long log text are refused" '[ "$A1" = 2 ] && [ "$A2" = 1 ]'
"$S" frobnicate >/dev/null 2>&1; check "an unknown subcommand exits 2" '[ "$?" = 2 ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
