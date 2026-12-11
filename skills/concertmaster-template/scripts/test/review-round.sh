#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# review-round.sh (test): rounds are counted per org/repo#number, one per FULL 40 character head. Round 3 passes and round 4 is
# refused with "cap reached: rule the residual risk or stop"; a short head is refused and the same head twice is one round;
# another PR, repo or org has its own count; a cap above 3 is refused; two parallel starts are serialised by a lock (the same
# head records one round, two new heads under the cap record one); --round N refuses a state that does not hold N-1 rounds
# (a missing state file included) unless --reset. Touches nothing outside a mktemp dir.
#
#   scripts/test/review-round.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER CM_REVIEW_MAX_ROUNDS
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-review-round.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME"
export CM_CONFIG="$HERE/fixtures/config.test.yaml"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
R="$SCRIPTS/review-round.sh"
F="$CM_HOME/review-rounds.jsonl"
h() { printf '%040d' "$1"; }   # a full 40 character hex head: h 1, h 2, ...
lines() { if [ -f "$F" ]; then wc -l < "$F" | tr -d ' '; else echo 0; fi; }

echo "--- three rounds pass, the fourth is refused (default cap 3)"
OUT1="$("$R" acme-app 7 "$(h 1)" --round 1)"; RC1=$?
OUT2="$("$R" acme-app 7 "$(h 2)" --round 2)"; RC2=$?
OUT3="$("$R" acme-app 7 "$(h 3)" --round 3)"; RC3=$?
OUT4="$("$R" acme-app 7 "$(h 4)" --round 4)"; RC4=$?
check "round 1 passes and says threat model and full acceptance list" '[ "$RC1" = 0 ] && printf "%s" "$OUT1" | grep -q "round 1 of 3 for acmeorg/acme-app#7" && printf "%s" "$OUT1" | grep -q "threat model and the full acceptance list"'
check "round 2 passes and says delta only" '[ "$RC2" = 0 ] && printf "%s" "$OUT2" | grep -q "round 2 of 3" && printf "%s" "$OUT2" | grep -q "delta"'
check "round 3 passes and says it is the last round" '[ "$RC3" = 0 ] && printf "%s" "$OUT3" | grep -q "round 3 of 3" && printf "%s" "$OUT3" | grep -q "last round"'
check "round 4 is refused with the cap line, exit 1" '[ "$RC4" = 1 ] && printf "%s" "$OUT4" | grep -q "cap reached: rule the residual risk or stop"'
check "the refused round is not recorded; the state is keyed on org/repo#number" '[ "$(lines)" = 3 ] && [ "$(jq -r .key "$F" | sort -u)" = "acmeorg/acme-app#7" ]'

echo "--- the head is the full 40 characters, and one head is one round"
H1="$(h 1)"
"$R" acme-app 7 "${H1:0:7}" --round 1 >/dev/null 2>&1; A=$?; "$R" acme-app 7 "${H1:0:12}" --round 1 >/dev/null 2>&1; B=$?; "$R" acme-app 7 "$(printf 'A%.0s' $(seq 1 40))" --round 1 >/dev/null 2>&1; C=$?
check "a 7 or 12 character head and an upper case head are refused (exit 2), recording nothing" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$C" = 2 ] && [ "$(lines)" = 3 ]'
check "the full head again is the same round: exit 0 at the cap, no new line" '"$R" acme-app 7 "$H1" --round 1 >/dev/null; [ "$?" = 0 ] && [ "$(lines)" = 3 ]'
check "the bare count says rounds 3 of 3 and cap reached" 'O="$("$R" acme-app 7)"; printf "%s" "$O" | grep -q "rounds 3 of 3" && printf "%s" "$O" | grep -q "cap reached: rule the residual risk or stop"'

echo "--- scope: pr, repo, org"
check "another PR has its own count" 'O="$("$R" acme-app 8 "$(h 1)" --round 1)"; printf "%s" "$O" | grep -q "round 1 of 3"'
check "another repo has its own count" 'O="$("$R" acme-web 7 "$(h 1)" --round 1)"; printf "%s" "$O" | grep -q "round 1 of 3"'
check "another org has its own count for the same repo and number" 'O="$(CM_ORG=OtherOrg "$R" acme-app 7 "$(h 1)" --round 1)"; printf "%s" "$O" | grep -q "round 1 of 3 for otherorg/acme-app#7"'
check "below the cap the bare count prints no cap line" '! "$R" acme-app 8 | grep -q "cap reached"'
check "no github.org: refused (exit 2), nothing keyed on an empty org" 'N="$(lines)"; CM_ORG= CM_CONFIG=/nonexistent "$R" acme-app 9 "$(h 1)" --round 1 >/dev/null 2>&1; [ "$?" = 2 ] && [ "$(lines)" = "$N" ]'

echo "--- the cap is at most 3"
check "CM_REVIEW_MAX_ROUNDS=4 is refused (exit 2)" 'CM_REVIEW_MAX_ROUNDS=4 "$R" acme-app 20 "$(h 1)" --round 1 >/dev/null 2>&1; [ "$?" = 2 ]'
{ cat "$HERE/fixtures/config.test.yaml"; printf 'review:\n  max_rounds: 5\n'; } > "$ROOT/cap5.yaml"
check "review.max_rounds: 5 in the config is refused (exit 2)" 'CM_CONFIG="$ROOT/cap5.yaml" "$R" acme-app 20 "$(h 1)" --round 1 >/dev/null 2>&1; [ "$?" = 2 ]'
check "CM_REVIEW_MAX_ROUNDS=1 refuses a second round" 'CM_REVIEW_MAX_ROUNDS=1 "$R" acme-app 21 "$(h 1)" --round 1 >/dev/null; CM_REVIEW_MAX_ROUNDS=1 "$R" acme-app 21 "$(h 2)" --round 2 >/dev/null; [ "$?" = 1 ]'
{ cat "$HERE/fixtures/config.test.yaml"; printf 'review:\n  max_rounds: 2\n'; } > "$ROOT/cap2.yaml"
check "review.max_rounds: 2 in the config sets the cap" 'export CM_CONFIG="$ROOT/cap2.yaml"; "$R" acme-app 22 "$(h 1)" --round 1 >/dev/null; "$R" acme-app 22 "$(h 2)" --round 2 >/dev/null; "$R" acme-app 22 "$(h 3)" --round 3 >/dev/null; [ "$?" = 1 ]'

echo "--- two parallel starts"
N0="$(lines)"
( "$R" acme-app 30 "$(h 5)" --round 1 >/dev/null 2>&1 & "$R" acme-app 30 "$(h 5)" --round 1 >/dev/null 2>&1 & wait )
check "the same head started twice at once records ONE round" '[ "$(( $(lines) - N0 ))" = 1 ]'
"$R" acme-app 31 "$(h 1)" --round 1 >/dev/null; "$R" acme-app 31 "$(h 2)" --round 2 >/dev/null; N1="$(lines)"
( "$R" acme-app 31 "$(h 6)" --round 3 >/dev/null 2>&1 & "$R" acme-app 31 "$(h 7)" --round 3 >/dev/null 2>&1 & wait )
check "two NEW heads started at once with one round left record exactly one (the cap holds)" '[ "$(( $(lines) - N1 ))" = 1 ]'
check "the lock directory is gone afterwards" '[ ! -e "$F.lock" ]'

echo "--- --round N: a lost state does not restart the cap"
rm -f "$F"
N2="$(lines)"
"$R" acme-app 40 "$(h 2)" --round 2 >/dev/null 2>&1; A=$?
check "round 2 claimed with no state file is refused (exit 1), nothing recorded" '[ "$A" = 1 ] && [ "$(lines)" = "$N2" ]'
"$R" acme-app 40 "$(h 2)" --round 2 --reset >/dev/null 2>&1; A=$?
check "the same with --reset is accepted and recorded" '[ "$A" = 0 ] && [ "$(lines)" = 1 ]'
"$R" acme-app 41 "$(h 1)" --round 1 >/dev/null 2>&1; A=$?; "$R" acme-app 41 "$(h 2)" --round 2 >/dev/null 2>&1; B=$?; "$R" acme-app 41 "$(h 4)" --round 4 >/dev/null 2>&1; C=$?
check "round 1, then round 2 with one round on record pass; round 4 claimed with two on record is refused" '[ "$A" = 0 ] && [ "$B" = 0 ] && [ "$C" = 1 ]'

echo "--- round 2 fix 4: --round is mandatory, the key is lower case, the lock carries a pid"
N4="$(lines)"
"$R" acme-app 60 "$(h 1)" >/dev/null 2>&1; A=$?
check "a start with no --round is refused (exit 2) and records nothing: the safeguard cannot be skipped by leaving it out" '[ "$A" = 2 ] && [ "$(lines)" = "$N4" ]'
"$R" acme-app 61 "$(h 1)" --round 1 >/dev/null; N5="$(lines)"
CM_ORG=ACMEORG "$R" Acme-App 61 "$(h 1)" --round 1 | grep -q "already recorded"; A=$?
check "AcmeOrg/acme-app and ACMEORG/Acme-App are one thread: the same head is already recorded, no new line" '[ "$A" = 0 ] && [ "$(lines)" = "$N5" ] && [ "$(jq -r .key "$F" | grep -c "#61")" = 1 ] && jq -r .key "$F" | grep "#61" | grep -qx "acmeorg/acme-app#61"'
check "the count under another spelling of the name is the same count" 'CM_ORG=ACMEORG "$R" ACME-APP 61 | grep -q "rounds 1 of 3 for acmeorg/acme-app#61"'
rm -rf "${F:?}.lock"; mkdir "$F.lock"; sh -c 'echo $$' > "$F.lock/pid"
N6="$(lines)"
"$R" acme-app 62 "$(h 1)" --round 1 >/dev/null 2>&1; A=$?
check "a lock whose pid is no longer running is broken and the start goes through at once" '[ "$A" = 0 ] && [ "$(lines)" = $((N6 + 1)) ] && [ ! -e "$F.lock" ]'
sleep 60 & LIVE=$!
mkdir "$F.lock"; printf '%s\n' "$LIVE" > "$F.lock/pid"
N7="$(lines)"
OUT="$(CM_REVIEW_LOCK_TRIES=3 "$R" acme-app 63 "$(h 1)" --round 1 2>&1)"; A=$?
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
check "a lock held by a running pid is waited for, then refused (exit 1) with the lock path and the pid named, nothing recorded" '[ "$A" = 1 ] && [ "$(lines)" = "$N7" ] && printf "%s" "$OUT" | grep -q "$F.lock" && printf "%s" "$OUT" | grep -q "pid $LIVE" && [ -e "$F.lock" ]'
rm -f "$F.lock/pid"; rmdir "$F.lock"
check "a normal start writes its pid while it runs and leaves no lock behind" '"$R" acme-app 64 "$(h 1)" --round 1 >/dev/null && [ ! -e "$F.lock" ]'

echo "--- round 3: the lock holds the pid while a start runs; two starts that both find a dead lock cannot both pass the cap"
export CM_TEST=1
# the script under test, or a mutant of it: its copy keeps the test hooks (CM_REVIEW_HOLD_S, CM_REVIEW_STALE_PAUSE_S)
mutant() { # $1 = name, $2 = sed expression: a copy of review-round.sh with one fix reverted, next to lib.sh
  mkdir -p "$ROOT/mut-$1/scripts"; cp "$SCRIPTS/lib.sh" "$ROOT/mut-$1/scripts/"
  sed -e "$2" "$SCRIPTS/review-round.sh" > "$ROOT/mut-$1/scripts/review-round.sh"; chmod +x "$ROOT/mut-$1/scripts/review-round.sh"
  cmp -s "$SCRIPTS/review-round.sh" "$ROOT/mut-$1/scripts/review-round.sh" && echo "mutant $1 changed nothing" >&2
  printf '%s' "$ROOT/mut-$1/scripts/review-round.sh"
}
# pid_read <script> <pr>: start a round that HOLDS the lock for 3 s; read the pid out of the lock directory meanwhile.
# Prints "<pid in the lock> <pid of the start>"
pid_read() {
  local bg seen="" i
  rm -rf "${F:?}.lock"
  CM_REVIEW_HOLD_S=3 "$1" acme-app "$2" "$(h 1)" --round 1 >/dev/null 2>&1 &
  bg=$!
  for i in $(seq 1 40); do seen="$(head -n 1 "$F.lock/pid" 2>/dev/null)"; [ -n "$seen" ] && break; sleep 0.1; done
  wait "$bg" 2>/dev/null
  printf '%s %s' "${seen:-none}" "$bg"
}
OUT="$(pid_read "$R" 80)"
check "while a start runs, the lock's pid file holds that start's own pid" '[ "${OUT% *}" = "${OUT#* }" ] && [ "${OUT% *}" != none ]'
check "...and the lock is gone once the start has finished" '[ ! -e "$F.lock" ]'
MUT_NOPID="$(mutant nopid 's|^  printf .%s\\n. "\$\$" > "\$LOCKDIR/pid\.\$\$" 2>/dev/null && mv -f -- .*&& return 0$|  return 0|')"
OUT="$(pid_read "$MUT_NOPID" 81)"
check "that test FAILS on a copy where the pid is never written (so it guards the pid write)" '[ "${OUT% *}" != "${OUT#* }" ]'
rm -rf "${F:?}.lock"

# race <script> <pr>: two rounds already recorded, a lock left by a dead start; P1 sees it dead and pauses 2 s before breaking it,
# P2 breaks it and takes the lock for 3 s. Prints how many rounds were recorded for the two new heads (the cap allows one).
race() {
  local dead before
  rm -rf "${F:?}.lock"
  "$1" acme-app "$2" "$(h 1)" --round 1 >/dev/null 2>&1; "$1" acme-app "$2" "$(h 2)" --round 2 >/dev/null 2>&1
  dead="$(sh -c 'echo $$')"; mkdir "$F.lock"; printf '%s\n' "$dead" > "$F.lock/pid"
  before="$(lines)"
  CM_REVIEW_STALE_PAUSE_S=2 CM_REVIEW_LOCK_TRIES=80 "$1" acme-app "$2" "$(h 3)" --round 3 >/dev/null 2>&1 &
  local p1=$!
  sleep 0.5
  CM_REVIEW_HOLD_S=3 CM_REVIEW_LOCK_TRIES=80 "$1" acme-app "$2" "$(h 4)" --round 3 >/dev/null 2>&1 &
  local p2=$!
  wait "$p1" 2>/dev/null; wait "$p2" 2>/dev/null
  echo $(( $(lines) - before ))
}
check "two starts that both find a dead lock, with ONE round left under the cap: exactly one round is recorded" '[ "$(race "$R" 82)" = 1 ]'
check "...and no lock or renamed-aside lock is left behind" '[ ! -e "$F.lock" ] && [ -z "$(ls -d "$F".lock.* 2>/dev/null)" ]'
MUT_STALE="$(mutant stale 's|^  if \[ "\$now" = "\$seen" \] && stale "\$now"; then|  if true; then|')"
check "that test FAILS on a copy that removes the lock without reading its pid again under the breaker: both starts run and the cap is passed" '[ "$(race "$MUT_STALE" 83)" = 2 ]'
rm -rf "${F:?}.lock"; unset CM_TEST

echo "--- no mv -T: the lock runs the same on Linux and stock macOS (#249)"
check "review-round.sh runs no mv -T (stock macOS mv has none; comments aside)" '! grep -vE "^[[:space:]]*#" "$SCRIPTS/review-round.sh" | grep -qE "mv[[:space:]]+-T"'
BSD="$ROOT/bsdbin"; mkdir -p "$BSD"
printf '#!/usr/bin/env bash\nfor a in "$@"; do [ "$a" = -T ] && { echo "mv: illegal option -- T" >&2; exit 64; }; done\nexec /bin/mv "$@"\n' > "$BSD/mv"; chmod +x "$BSD/mv"
check "with an mv that refuses -T on PATH a start still takes and releases the lock" 'PATH="$BSD:$PATH" "$R" acme-app 90 "$(h 1)" --round 1 >/dev/null 2>&1 && [ ! -e "$F.lock" ]'
echo "--- three or more starts at once against a stale lock: no two ever hold the lock together (#249)"
# The real lock code (LOCKDIR=... up to heads_of) is cut out of review-round.sh and run by four takers at once, so the test tracks
# the script. Each taker takes the lock, writes `start <pid>`, holds it a moment, writes `end <pid>` and releases. The stale-break
# pause (the `pause` hook between seeing a dead owner and renaming its lock) is given a random fraction of a second, which widens
# the window the test looks for. Two `start` lines with no `end` between them mean two takers held the lock together.
sed -n '/^LOCKDIR=/,/^heads_of() {/p' "$SCRIPTS/review-round.sh" | sed '$d' > "$ROOT/lockcode.sh"
cat > "$ROOT/taker.sh" <<'TAKER'
#!/usr/bin/env bash
# taker.sh <state file> <order file>
set -uo pipefail
FILE="$1"; ORDER="$2"; CM_HOME="$(dirname "$FILE")"
die() { echo "taker: $*" >&2; exit 1; }
. "$(dirname "$0")/lockcode.sh"
pause() { sleep "0.0$((RANDOM % 8))"; }
lock
echo "start $$" >> "$ORDER"
sleep 0.02
echo "end $$" >> "$ORDER"
TAKER
STRESS_ROUNDS="${CM_LOCK_STRESS_ROUNDS:-50}"; STRESS_TAKERS=4; OVERLAPS=0; SHORT=0; LEFT=0
for i in $(seq 1 "$STRESS_ROUNDS"); do
  d="$ROOT/stress/$i"; mkdir -p "$d"; : > "$d/order"
  dead="$(sh -c 'echo $$')"; mkdir "$d/state.lock"; printf '%s\n' "$dead" > "$d/state.lock/pid"
  tp=(); for t in $(seq 1 "$STRESS_TAKERS"); do bash "$ROOT/taker.sh" "$d/state" "$d/order" >/dev/null 2>&1 & tp+=($!); done
  wait "${tp[@]}" 2>/dev/null
  read -r bad starts < <(awk '$1=="start"{ if (open > 0) bad++; open++; n++ } $1=="end"{ open-- } END{ print bad + 0, n + 0 }' "$d/order")
  [ "$bad" = 0 ] || OVERLAPS=$((OVERLAPS + 1))
  [ "$starts" = "$STRESS_TAKERS" ] || SHORT=$((SHORT + 1))
  { [ ! -e "$d/state.lock" ] && [ -z "$(ls -d "$d"/state.lock.* 2>/dev/null)" ]; } || LEFT=$((LEFT + 1))
done
echo "three-start stress: rounds=$STRESS_ROUNDS takers=$STRESS_TAKERS rounds-with-overlap=$OVERLAPS rounds-where-a-taker-never-held-it=$SHORT rounds-with-a-lock-left=$LEFT"
check "$STRESS_ROUNDS rounds of $STRESS_TAKERS starts against a stale lock: in no round did two starts hold the lock at once" '[ "$OVERLAPS" = 0 ]'
check "...every start got the lock in the end, and no lock or renamed-aside lock was left behind" '[ "$SHORT" = 0 ] && [ "$LEFT" = 0 ]'

echo "--- bad input"
N3="$(lines)"
"$R" "bad repo" 1 "$(h 1)" --round 1 >/dev/null 2>&1; A=$?
"$R" acme-app x "$(h 1)" --round 1 >/dev/null 2>&1; B=$?
"$R" acme-app 1 NOTHEX --round 1 >/dev/null 2>&1; C=$?
"$R" acme-app >/dev/null 2>&1; D=$?
CM_REVIEW_MAX_ROUNDS=0 "$R" acme-app 1 >/dev/null 2>&1; E=$?
"$R" acme-app 1 --round 2 >/dev/null 2>&1; G=$?
check "a bad repo, pr, head, a missing argument, a zero cap and --round without a head all exit 2" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$C" = 2 ] && [ "$D" = 2 ] && [ "$E" = 2 ] && [ "$G" = 2 ]'
check "none of them wrote a line" '[ "$(lines)" = "$N3" ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
