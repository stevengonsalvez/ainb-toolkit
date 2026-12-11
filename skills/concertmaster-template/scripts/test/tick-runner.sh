#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# tick-runner.sh (test): the scheduled tick exits non-zero when the newest sync-log row is not good, and
# zero when it is good. Runs the real tick-runner.sh, sync-status.sh, comment-fold.sh and tick-install.sh
# against a test config; gh and crontab are PATH shims, the sync log is a file. Covers: good newest row ->
# exit 0; failed newest row after an older good one -> exit 1 naming sync-status and the later steps still
# ran; an unreadable or torn log -> exit 1; a failing step without on_fail does not fail the tick; on_fail
# stop ends the tick; a held lock -> exit 4 with nothing run; malformed steps -> exit 2; comment-fold writes
# lastComment and counts the tick; tick-install --dry-run prints the marked line, writes nothing, and says
# unchanged once the line is in the crontab. Round 2 adds: stale step output cleared, a background child does not
# keep the lock, bad timeouts exit 2 before the lock, needs skips, output mode 600, "good pending" is not good, the
# installer matches only its own marker, quotes values and refuses a %, a real crontab write, comment-fold with a
# 200 KB map and no spawning-to-running promotion on a bare row. CM_HOME, HOME and TMPDIR live in a mktemp dir. No network.
#
#   scripts/test/tick-runner.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-tick-runner.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
for t in jq yq flock; do command -v "$t" >/dev/null 2>&1 || { echo "missing dependency: $t" >&2; exit 1; }; done
unset PLUGLY_CLI_COMMAND CM_CLI_KIND CM_SELF_PATH CM_SELF_HOST CM_STATE_WORKTREE CM_ORG CM_REPO CM_PROJECT CM_PROJECT_ID CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER CM_TICK_PATH PLUGLY_USER_DATA_PATH
export HOME="$ROOT/home" TMPDIR="$ROOT/tmp" CM_HOME="$ROOT/cm" STUB="$ROOT/stub" CM_TEST=1
export CM_CONFIG="$ROOT/config.yaml" PATH="$ROOT/bin:$PATH"
SHIM="$ROOT/shim"; mkdir -p "$ROOT/ctp"; ln -sf "$(command -v yq)" "$ROOT/ctp/yq"; CTP="$ROOT/ctp:/usr/bin:/bin"   # a cron PATH the runner can run on
mkdir -p "$SHIM" "$ROOT/bin" "$HOME" "$TMPDIR" "$CM_HOME" "$STUB"

cat > "$ROOT/bin/gh" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB/gh.calls"
case "$1 $2" in
  "api -H") [ ! -f "$STUB/gh-hang" ] || exec sleep 30; [ ! -f "$STUB/gh-fail" ] || exit 1; cat "$STUB/sync-log.jsonl" ;;
  "pr list") [ ! -f "$STUB/gh-hang-pr" ] || exec sleep 30; echo "#12" ;;
  "api rate_limit") e=""; prev=""; for a in "$@"; do [ "$prev" = --jq ] && e="$a"; prev="$a"; done; jq -r "$e" "$STUB/rate.json" ;;
  *) exit 1 ;;
esac
S
cat > "$ROOT/bin/crontab" <<'S'
#!/usr/bin/env bash
if [ "${1:-}" = "-l" ]; then
  [ -f "$STUB/crontab" ] || { echo "no crontab for test" >&2; exit 1; }
  [ ! -f "$STUB/crontab-warn" ] || echo "crontab: warning: stderr noise on a good read" >&2
  cat "$STUB/crontab"
else cat > "$STUB/crontab.written"; fi
S
chmod +x "$ROOT/bin/gh" "$ROOT/bin/crontab"

# mkcfg <steps yaml, indented 4>: the test config, project plugly-test.
mkcfg() {
  printf 'schema: concertmaster.config/v1\nproject: { name: T, id: plugly-test }\ntick:\n  every_min: 20\n  sync_status: { repo: o/acme-sync, log: sync/sync-log.jsonl, ref: main, fix_pr_search: "x in:title" }\n  steps:\n%s\n' "$1" > "$CM_CONFIG"
}
STEPS_SYNC='    - { name: first, cmd: "echo first" }
    - { name: soft, cmd: "echo soft-out; exit 5" }
    - { name: sync-status, cmd: "scripts/sync-status.sh", on_fail: fail }
    - { name: after, cmd: "echo after > \"$CM_TICK_OUT/after.marker\"" }'
GOOD='{"status":"good","at":"2026-11-20T10:00:00Z"}'
BAD='{"status":"failed","at":"2026-11-24T10:00:00Z"}'
runner() { rm -f "$CM_HOME/tick/after.marker"; "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1; echo "rc=$?"; }
log() { printf '%s\n' "$@" > "$STUB/sync-log.jsonl"; rm -f "$STUB/gh-fail"; }

PASS=0; FAIL=0
check() { # check <label> <got> <want>
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"
  else FAIL=$((FAIL + 1)); printf 'FAIL %s: got "%s" want "%s"\n' "$1" "$2" "$3"; fi
}
has() { if grep -qF -- "$2" "$1" 2>/dev/null; then echo yes; else echo no; fi; }   # has <file> <text>

# ---- sync-log newest row good: the tick exits 0 ------------------------------------------------------------
mkcfg "$STEPS_SYNC"
log "$BAD" "$GOOD"
check "newest row good: tick exits 0" "$(runner)" "rc=0"
check "newest row good: sync-status step says good" "$(has "$CM_HOME/tick/sync-status.out" 'SYNC good newest=good')" yes
check "newest row good: rc file lists the step with rc=0" "$(has "$CM_HOME/tick/rc" 'sync-status rc=0')" yes
check "newest row good: a failing step without on_fail does not fail the tick" "$(has "$CM_HOME/tick/rc" 'soft rc=5')" yes

# ---- newest row not good (an older good row must not hide it): the tick exits non-zero ---------------------
log "$GOOD" "$BAD"
check "newest row failed: tick exits 1" "$(runner)" "rc=1"
check "newest row failed: tick line names sync-status and its SYNC BLOCKED line" "$(has "$STUB/out" 'TICK FAILED: sync-status(rc=3: SYNC BLOCKED newest=failed')" yes
check "newest row failed: the soft failing step is not named" "$(has "$STUB/out" 'soft(')" no
check "newest row failed: later steps still ran" "$(cat "$CM_HOME/tick/after.marker" 2>/dev/null)" "after"
check "newest row failed: step output is one line" "$(grep -c . "$CM_HOME/tick/sync-status.out")" "1"

# ---- log unreadable or torn: never read as good -----------------------------------------------------------
log "$GOOD"; : > "$STUB/gh-fail"
check "log unreadable: tick exits 1" "$(runner)" "rc=1"
check "log unreadable: says unreadable" "$(has "$CM_HOME/tick/sync-status.out" 'SYNC BLOCKED unreadable')" yes
log "$GOOD" '{"status":"good","at":'
check "torn newest row: tick exits 1" "$(runner)" "rc=1"
log
check "empty log: tick exits 1" "$(runner)" "rc=1"

# ---- on_fail stop ends the tick; a tick of ok steps is ok ------------------------------------------------
mkcfg '    - { name: first, cmd: "exit 9", on_fail: stop }
    - { name: after, cmd: "echo after > \"$CM_TICK_OUT/after.marker\"" }'
check "stop step failed: tick exits 1" "$(runner)" "rc=1"
check "stop step failed: no later step ran" "$(ls "$CM_HOME/tick/after.marker" 2>/dev/null | wc -l | tr -d ' ')" "0"
mkcfg '    - { name: slow, cmd: "sleep 5", timeout_s: 1, on_fail: fail }'
check "a timed-out fail step fails the tick" "$(runner)" "rc=1"

# ---- lock held: nothing runs, exit 4 -----------------------------------------------------------------------
mkcfg "$STEPS_SYNC"; log "$GOOD"
rm -f "$CM_HOME/tick/rc"
exec 8>"$CM_HOME/tick.lock"; flock -n 8
check "lock held: tick exits 4" "$(runner)" "rc=4"
check "lock held: no step ran" "$(ls "$CM_HOME/tick/rc" 2>/dev/null | wc -l | tr -d ' ')" "0"
exec 8>&-
check "lock released: tick runs again" "$(runner)" "rc=0"

# ---- bad config: exit 2 ------------------------------------------------------------------------------------
mkcfg '    - { name: Bad Name, cmd: "true" }'
check "malformed steps: tick exits 2" "$(runner)" "rc=2"
printf 'schema: concertmaster.config/v1\n' > "$CM_CONFIG"
check "no steps: tick exits 2" "$(runner)" "rc=2"

# ---- comment-fold ------------------------------------------------------------------------------------------
mkcfg "$STEPS_SYNC"
cat > "$CM_HOME/ledger.json" <<'J'
{"project":"plugly-test","workers":{"w1":{"host":"local","path":"/x/a","state":"spawning"},"w2":{"host":"local","path":"/x/b","state":"running","lastComment":"old"}},"tick":{"count":3}}
J
printf '{"worktrees":[{"host":"local","path":"/x/a","comment":"cm:running one\\nsecond\\ncm:blocked needs the owner"}]}\n' > "$CM_HOME/last-discover.json"
"$SCRIPTS/comment-fold.sh" > "$STUB/out" 2>&1; check "comment-fold: exits 0" "rc=$?" "rc=0"
check "comment-fold: the whole multiline comment is kept, spawning becomes running on line one" "$(jq -c '.workers.w1 | [.lastComment, .state]' "$CM_HOME/ledger.json")" '["cm:running one\nsecond\ncm:blocked needs the owner","running"]'
check "comment-fold: a worker not in discover is untouched" "$(jq -c '.workers.w2 | [.lastComment, .state]' "$CM_HOME/ledger.json")" '["old","running"]'
check "comment-fold: tick counted" "$(jq -r '.tick.count' "$CM_HOME/ledger.json")" "4"
# long old comments replaced by short ones must not trip the ledger's under-half-size guard
jq --arg big "$(head -c 6000 /dev/zero | tr '\0' x)" '.workers.w1.lastComment = $big' "$CM_HOME/ledger.json" > "$CM_HOME/ledger.big" && mv "$CM_HOME/ledger.big" "$CM_HOME/ledger.json"
printf '{"worktrees":[{"host":"local","path":"/x/a","comment":"cm:running short"}]}\n' > "$CM_HOME/last-discover.json"
"$SCRIPTS/comment-fold.sh" > "$STUB/out" 2>&1; check "comment-fold: a long comment replaced by a short one is not refused as a shrink" "rc=$?/$(jq -r '.workers.w1.lastComment' "$CM_HOME/ledger.json")/$(jq -r '.tick.count' "$CM_HOME/ledger.json")" "rc=0/cm:running short/5"
"$SCRIPTS/comment-fold.sh" "$ROOT/nope.json" > "$STUB/out" 2>&1; check "comment-fold: missing discover exits 1" "rc=$?" "rc=1"
check "comment-fold: missing discover leaves the ledger" "$(jq -r '.tick.count' "$CM_HOME/ledger.json")" "5"

# ---- tick-install --dry-run: prints the marked line, writes nothing, idempotent ----------------------------
M='# concertmaster-plugly-test-tick'
inst() { CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; echo "rc=$?"; }
instw() { rm -f "$STUB/crontab.written"; CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1; echo "rc=$?"; }   # a real write: the crontab it sends is $STUB/crontab.written
rm -f "$STUB/crontab" "$STUB/crontab.written"
check "install dry-run, no crontab: exits 0" "$(inst)" "rc=0"
check "install dry-run: prints the line with marker, schedule and runner" \
  "$(grep -cF -- "*/20 * * * * umask 077; PATH=$CTP CM_HOME=$CM_HOME CM_CONFIG=$CM_CONFIG $SCRIPTS/tick-runner.sh >> $CM_HOME/tick-cron.log 2>&1 $M" "$STUB/out")" "1"
check "install dry-run: says it would write" "$(has "$STUB/out" 'dry run, would write')" yes
check "install dry-run: writes nothing" "$(ls "$STUB/crontab.written" 2>/dev/null | wc -l | tr -d ' ')" "0"
printf '0 1 * * * /bin/other # keep-me\n*/5 * * * * /old/tick.sh # concertmaster-plugly-test-tick\n' > "$STUB/crontab"
check "install, older marked line: exits 0" "$(instw)" "rc=0"
check "install: the older marked line is replaced" "$(grep -cF '/old/tick.sh' "$STUB/crontab.written")" "0"
check "install: other lines kept" "$(grep -cF 'keep-me' "$STUB/crontab.written")" "1"
printf '0 1 * * * /bin/other # keep-me\n' > "$STUB/crontab"; rm -f "$STUB/crontab.written"
inst > /dev/null; grep -F -- "$M" "$STUB/out" | head -n 1 >> "$STUB/crontab"
check "install dry-run, line already in the crontab: exits 0" "$(inst)" "rc=0"
check "install dry-run, line already in the crontab: unchanged" "$(has "$STUB/out" 'tick-install: unchanged')" yes
check "install dry-run: never writes" "$(ls "$STUB/crontab.written" 2>/dev/null | wc -l | tr -d ' ')" "0"


# ======================= round 2 =======================================================================
# ---- sync-status: the decision is the exact status "good", never word splitting --------------------------
mkcfg "$STEPS_SYNC"
for bad in 'good pending' 'good but partial' 'Good' ''; do
  log "$GOOD" "{\"status\":\"$bad\",\"at\":\"2026-11-25T10:00:00Z\"}"
  "$SCRIPTS/sync-status.sh" > "$STUB/out" 2>&1; check "status '$bad': sync-status exits 3" "rc=$?" "rc=3"
  check "status '$bad': the line says BLOCKED" "$(has "$STUB/out" 'SYNC BLOCKED newest=')" yes
done
log "$GOOD"; "$SCRIPTS/sync-status.sh" > "$STUB/out" 2>&1; check "status good: sync-status exits 0" "rc=$?" "rc=0"
log '{"status":"good","ts":"2026-11-20T10:00:00Z"}'; "$SCRIPTS/sync-status.sh" > "$STUB/out" 2>&1
check "a ts-only good row: exits 0 and shows its time" "rc=$? $(has "$STUB/out" 'at=2026-11-20T10:00:00Z')" "rc=0 yes"
for s in tick-runner tick-install sync-status comment-fold; do
  check "$s --help does not print code" "$("$SCRIPTS/$s.sh" --help | grep -c '^set -\|^HERE=')" "0"
done

# ---- stale output is cleared; output is mode 600 ----------------------------------------------------------
mkcfg '    - { name: first, cmd: "exit 9", on_fail: stop }
    - { name: sync-status, cmd: "echo never-runs" }'
mkdir -p "$CM_HOME/tick"; echo "SYNC good" > "$CM_HOME/tick/sync-status.out"
check "stop step failed after an earlier tick: tick exits 1" "$(runner)" "rc=1"
check "a step that did not run has no output file" "$(ls "$CM_HOME/tick/sync-status.out" 2>/dev/null | wc -l | tr -d ' ')" "0"
check "step output is mode 600" "$(ls -l "$CM_HOME/tick/first.out" | cut -c1-10)" "-rw-------"
check "rc file is mode 600" "$(ls -l "$CM_HOME/tick/rc" | cut -c1-10)" "-rw-------"

# ---- timeouts: validated before the lock -------------------------------------------------------------------
for bad in 0 0.5 -3 '"abc"'; do
  mkcfg "    - { name: slow, cmd: \"true\", timeout_s: $bad }"; rm -rf -- "${CM_HOME:?}/tick"
  check "timeout_s $bad: tick exits 2" "$(runner)" "rc=2"
  check "timeout_s $bad: nothing ran, no lock taken" "$(ls "$CM_HOME/tick" 2>/dev/null | wc -l | tr -d ' ')" "0"
done
for bad in 0 0.5 -1 '"x"'; do
  printf 'schema: concertmaster.config/v1\nproject: { name: T, id: plugly-test }\ntick:\n  step_timeout_s: %s\n  steps:\n    - { name: a, cmd: "true" }\n' "$bad" > "$CM_CONFIG"
  check "step_timeout_s $bad: tick exits 2" "$(runner)" "rc=2"
  check "step_timeout_s $bad: the line says so" "$(has "$STUB/out" 'step_timeout_s must be a whole number of seconds')" yes
done

# ---- legacy flat tick/: readable during the run, migrated after publication, restored when publication fails ----
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"
mkdir -p "$CM_HOME/tick"; printf 'legacy a rc=0 1s\n' > "$CM_HOME/tick/rc"
mkcfg '    - { name: a, cmd: "cp \"$CM_HOME/tick/rc\" \"$CM_TICK_OUT/seen\"" }'
check "legacy upgrade: first tick exits 0" "$(runner)" "rc=0"
check "legacy upgrade: the old flat tick/ was still readable while the run ran" "$(cat "$CM_HOME/tick/seen" 2>/dev/null)" "legacy a rc=0 1s"
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"
mkdir -p "$CM_HOME/tick"; printf 'legacy a rc=0 1s\n' > "$CM_HOME/tick/rc"
printf '#!/bin/sh\ncase " $* " in *" -fT "*) exit 1 ;; esac\nexec /bin/mv "$@"\n' > "$SHIM/mv"; printf '#!/bin/sh\nexit 1\n' > "$SHIM/perl"; chmod +x "$SHIM/mv" "$SHIM/perl"
mkcfg '    - { name: a, cmd: "echo one" }'
PATH="$SHIM:$PATH" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1; r=$?
check "legacy upgrade, publication fails: exit 2 and the old flat tick/ is back, readable" "rc=$r/$([ -d "$CM_HOME/tick" ] && [ ! -L "$CM_HOME/tick" ] && echo dir)/$(cat "$CM_HOME/tick/rc" 2>/dev/null)/$(has "$STUB/out" 'cannot publish')" "rc=2/dir/legacy a rc=0 1s/yes"
rm -f "$SHIM/mv" "$SHIM/perl"
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"
# the old flat tick/ is cleared of a stale legacy copy with &&: when that fails nothing is moved or published
mkdir -p "$CM_HOME/tick" "$CM_HOME/tick.d/legacy"; printf 'legacy a rc=0 1s\n' > "$CM_HOME/tick/rc"
printf '#!/bin/sh\nfor a in "$@"; do case "$a" in */legacy) exit 1 ;; esac; done\nexec /bin/rm "$@"\n' > "$SHIM/rm"; chmod +x "$SHIM/rm"
PATH="$SHIM:$PATH" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1; r=$?
check "legacy upgrade, a stale tick.d/legacy that cannot be removed: exit 2, the flat tick/ stays, nothing published" "rc=$r/$([ -d "$CM_HOME/tick" ] && [ ! -L "$CM_HOME/tick" ] && echo dir)/$(cat "$CM_HOME/tick/rc" 2>/dev/null)" "rc=2/dir/legacy a rc=0 1s"
rm -f "$SHIM/rm"; rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"
# a restore that fails is said, not hidden
mkdir -p "$CM_HOME/tick"; printf 'legacy a rc=0 1s\n' > "$CM_HOME/tick/rc"
printf '#!/bin/sh\ncase " $* " in *" -fT "*) exit 1 ;; esac\ncase "$2" in */legacy) exit 1 ;; esac\nexec /bin/mv "$@"\n' > "$SHIM/mv"; printf '#!/bin/sh\nexit 1\n' > "$SHIM/perl"; chmod +x "$SHIM/mv" "$SHIM/perl"
PATH="$SHIM:$PATH" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1; r=$?
check "legacy upgrade, publication and restore both fail: exit 2 and the line says where the old run is" "rc=$r/$(has "$STUB/out" 'cannot restore')/$(cat "$CM_HOME/tick.d/legacy/rc" 2>/dev/null)" "rc=2/yes/legacy a rc=0 1s"
rm -f "$SHIM/mv" "$SHIM/perl"; rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"
# a TERM that lands while the old tick/ is moved aside puts it back
mkdir -p "$CM_HOME/tick"; printf 'legacy a rc=0 1s\n' > "$CM_HOME/tick/rc"
printf '#!/bin/sh\ncase " $* " in *" -fT "*) sleep 3; exit 1 ;; esac\nexec /bin/mv "$@"\n' > "$SHIM/mv"; printf '#!/bin/sh\nexit 1\n' > "$SHIM/perl"; chmod +x "$SHIM/mv" "$SHIM/perl"
PATH="$SHIM:$PATH" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1 & tp=$!
n=0; until [ -d "$CM_HOME/tick.d/legacy" ] || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
kill -TERM "$tp"; wait "$tp"; r=$?
check "legacy upgrade, TERM while the old tick/ is aside: exit 143 and the flat tick/ is back" "rc=$r/$([ -d "$CM_HOME/tick" ] && [ ! -L "$CM_HOME/tick" ] && echo dir)/$(cat "$CM_HOME/tick/rc" 2>/dev/null)" "rc=143/dir/legacy a rc=0 1s"
rm -f "$SHIM/mv" "$SHIM/perl"; rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"

# ---- an unknown argument is refused: it runs no step and takes no lock ---------------------------------------
rm -rf -- "${ROOT:?}/fresh6"
mkcfg '    - { name: a, cmd: "echo ran > \"$CM_HOME/ran.marker\"" }'
CM_HOME="$ROOT/fresh6" "$SCRIPTS/tick-runner.sh" --pre-flight > "$STUB/out" 2>&1; r=$?
check "runner --pre-flight (a typo): exit 2, names the argument, nothing run, no lock, no CM_HOME" "rc=$r/$(has "$STUB/out" 'unknown argument: --pre-flight')/$([ -e "$ROOT/fresh6" ] && echo made || echo none)" "rc=2/yes/none"

# ---- extra arguments are refused too ---------------------------------------------------------------------------
rm -rf -- "${ROOT:?}/fresh8"
CM_HOME="$ROOT/fresh8" "$SCRIPTS/tick-runner.sh" --preflight junk > "$STUB/out" 2>&1; r=$?
check "runner --preflight junk: exit 2, names the argument, nothing created" "rc=$r/$(has "$STUB/out" 'unknown argument: junk')/$([ -e "$ROOT/fresh8" ] && echo made || echo none)" "rc=2/yes/none"
CM_HOME="$ROOT/fresh8" "$SCRIPTS/tick-runner.sh" -h junk > "$STUB/out" 2>&1; check "runner -h junk: exit 2 as well" "rc=$?" "rc=2"

# ---- HUP ends the tick like TERM: the step is swept before the lock is released ---------------------------------
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d" "$CM_HOME/step.pid"
mkcfg '    - { name: a, cmd: "echo $$ > \"$CM_HOME/step.pid\"; exec sleep 30" }'
"$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1 & hp=$!
n=0; until [ -s "$CM_HOME/step.pid" ] || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
sp="$(cat "$CM_HOME/step.pid")"
kill -HUP "$hp"; wait "$hp"; r=$?
alive=no; kill -0 "$sp" 2>/dev/null && alive=yes
lockfree=no; ( flock -n 9 && echo free ) 9>"$CM_HOME/tick.lock" | grep -q free && lockfree=yes
check "HUP while a step sleeps: exit 143, the step is gone, the lock is free after" "rc=$r/$alive/$lockfree" "rc=143/no/yes"
[ "$alive" = no ] || kill "$sp" 2>/dev/null

# ---- the signal trap sweeps the running step by its saved pid and asks about $! only before that pid is saved ----
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d" "$CM_HOME/step.pid" "$STUB/ps.calls"
printf '#!/bin/sh\necho "$*" >> "%s"\nexec "%s" "$@"\n' "$STUB/ps.calls" "$(command -v ps)" > "$SHIM/ps"; chmod +x "$SHIM/ps"
mkcfg '    - { name: a, cmd: "echo $$ > \"$CM_HOME/step.pid\"; exec sleep 30" }'
PATH="$SHIM:$PATH" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1 & hp=$!
n=0; until [ -s "$CM_HOME/step.pid" ] || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
sp="$(cat "$CM_HOME/step.pid")"; : > "$STUB/ps.calls"
kill -TERM "$hp"; wait "$hp"; r=$?
alive=no; kill -0 "$sp" 2>/dev/null && alive=yes
check "TERM while a step runs: the step is swept by its saved pid, \$! is not asked about" "rc=$r/$(grep -c -- '-o sid= -p' "$STUB/ps.calls")/$alive" "rc=143/0/no"
[ "$alive" = no ] || kill "$sp" 2>/dev/null
rm -f "$SHIM/ps"

# ---- TERM between the fork and the step's setsid: the forked child is in no session of its own yet, so it is TERMed by pid --------
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d" "$CM_HOME/step.pid" "$CM_HOME/ran.marker" "$STUB/setsid.pid"
printf '#!/bin/sh\necho $$ > "%s"\nsleep 2\nexec "%s" "$@"\n' "$STUB/setsid.pid" "$(command -v setsid)" > "$SHIM/setsid"; chmod +x "$SHIM/setsid"
mkcfg '    - { name: a, cmd: "echo ran > \"$CM_HOME/ran.marker\"" }'
PATH="$SHIM:$PATH" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1 & hp=$!
n=0; until [ -s "$STUB/setsid.pid" ] || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
kill -TERM "$hp"; wait "$hp"; r=$?
sleep 3
check "TERM before the step's setsid: exit 143, the step never runs after the tick ended" "rc=$r/$([ -e "$CM_HOME/ran.marker" ] && echo ran || echo clean)" "rc=143/clean"
rm -f "$SHIM/setsid"; rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d" "$CM_HOME/ran.marker"

# ---- a step that ended leaving a TERM-ignoring process: a TERM to the runner during the sweep must not let it live on ----------
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d" "$CM_HOME/step.pid"
mkcfg '    - { name: a, cmd: "trap \"\" TERM; sleep 60 & echo $! > \"$CM_HOME/step.pid\"" }'
"$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1 & hp=$!
# the runner has collected the step and is inside its sweep when it has a sleep child of its own
n=0; until [ -n "$(ps --ppid "$hp" -o comm= 2>/dev/null | grep -x sleep)" ] || [ "$n" -ge 500 ]; do sleep 0.01; n=$((n + 1)); done
sp="$(cat "$CM_HOME/step.pid" 2>/dev/null)"
kill -TERM "$hp"; wait "$hp"; r=$?
n=0; until ! kill -0 "$sp" 2>/dev/null || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
alive=no; kill -0 "$sp" 2>/dev/null && alive=yes
check "TERM during the sweep of an ended step: exit 143, the TERM-ignoring leftover is killed" "rc=$r/$alive" "rc=143/no"
[ "$alive" = no ] || kill -KILL "$sp" 2>/dev/null
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d" "$CM_HOME/step.pid"

# ---- a signal after the last step ended: the trap must not reap a stale step pid or a stale $! (pids get reused) ----
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d" "$STUB/ps.calls" "$STUB/mv.in"
printf '#!/bin/sh\necho "$*" >> "%s"\nexec "%s" "$@"\n' "$STUB/ps.calls" "$(command -v ps)" > "$SHIM/ps"
printf '#!/bin/sh\ncase " $* " in *" -fT "*) : > "%s"; sleep 2 ;; esac\nexec /bin/mv "$@"\n' "$STUB/mv.in" > "$SHIM/mv"; chmod +x "$SHIM/ps" "$SHIM/mv"
mkcfg '    - { name: a, cmd: "echo one" }'
PATH="$SHIM:$PATH" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1 & hp=$!
n=0; until [ -e "$STUB/mv.in" ] || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done   # the run is built, the publish is in flight
: > "$STUB/ps.calls"
kill -TERM "$hp"; wait "$hp"; r=$?
check "TERM after the last step ended: exit 143 and the trap asks ps about nothing (no stale pid reaped)" "rc=$r/$(grep -c . "$STUB/ps.calls")" "rc=143/0"
rm -f "$SHIM/ps" "$SHIM/mv"; rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"

# ---- step_timeout_s: default only when omitted or null, a boolean is refused (runner, --preflight and config-check agree) --
for v in false true; do
  rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"; mkcfg '    - { name: a, cmd: "echo one" }'; sed -i "s/^  every_min: 20\$/  every_min: 20\n  step_timeout_s: $v/" "$CM_CONFIG"
  check "step_timeout_s: $v: the tick exits 2, nothing run" "$(runner)/$([ -e "$CM_HOME/tick/a.out" ] && echo ran || echo clean)" "rc=2/clean"
  "$SCRIPTS/tick-runner.sh" --preflight > "$STUB/out" 2>&1; check "step_timeout_s: $v: --preflight exits 2 naming it" "rc=$?/$(has "$STUB/out" 'step_timeout_s must be')" "rc=2/yes"
  check "step_timeout_s: $v: config-check names tick.step_timeout_s" "$("$SCRIPTS/config-check.sh" --config "$CM_CONFIG" 2>&1 | grep -c '^FAIL tick.step_timeout_s')" "1"
done
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"; mkcfg '    - { name: a, cmd: "echo one" }'; sed -i "s/^  every_min: 20\$/  every_min: 20\n  step_timeout_s: null/" "$CM_CONFIG"
check "step_timeout_s: null takes the default, tick exits 0" "$(runner)" "rc=0"

# tick.every_min: false is refused, not read as the default
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"; mkcfg '    - { name: a, cmd: "echo one" }'; sed -i "s/^  every_min: 20\$/  every_min: false/" "$CM_CONFIG"
check "install: tick.every_min false is refused (exit 2)" "$(inst)/$(has "$STUB/out" 'tick.every_min must be')" "rc=2/yes"

# ---- requires: tools a step needs on the runner's PATH, checked before the lock (preflight and the real run) ------
for kv in 'requires: false' 'requires: true' 'requires: "gh"' 'requires: [true]' 'requires: ["Gh"]' 'requires: ["a b"]' 'requires: [""]'; do
  rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"; mkcfg "    - { name: a, cmd: \"echo one\", $kv }"
  check "a step with $kv: tick exits 2, nothing run" "$(runner)/$([ -e "$CM_HOME/tick/a.out" ] && echo ran || echo clean)" "rc=2/clean"
done
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"; mkcfg '    - { name: a, cmd: "echo one", requires: null }'
check "a step with requires: null: the default applies, tick exits 0" "$(runner)" "rc=0"
mkcfg '    - { name: a, cmd: "echo one", requires: [sh] }'
check "a step whose required tool exists: tick exits 0" "$(runner)" "rc=0"
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d" "${ROOT:?}/fresh7"
mkcfg '    - { name: first, cmd: "echo first" }
    - { name: b, cmd: "echo b > \"$CM_HOME/ran.marker\"", requires: [sh, no-such-tool-xyz] }'
CM_HOME="$ROOT/fresh7" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1; r=$?
check "a step requiring a missing tool: exit 2 naming the step and the tool, nothing run, nothing created" "rc=$r/$(has "$STUB/out" 'step b requires no-such-tool-xyz')/$([ -e "$ROOT/fresh7" ] && echo made || echo none)" "rc=2/yes/none"
CM_HOME="$ROOT/fresh7" "$SCRIPTS/tick-runner.sh" --preflight > "$STUB/out" 2>&1; r=$?
check "--preflight with a missing required tool: exit 2 naming it" "rc=$r/$(has "$STUB/out" 'no-such-tool-xyz')" "rc=2/yes"
# the fleet CLI the config resolves: `cli`
printf 'schema: concertmaster.config/v1\nproject: { name: T, id: plugly-test }\ncli: plugly\ntick:\n  steps:\n    - { name: a, cmd: "echo one", requires: [cli] }\n' > "$CM_CONFIG"
PLUGLY_CLI_COMMAND="$ROOT/no-such-plugly" "$SCRIPTS/tick-runner.sh" --preflight > "$STUB/out" 2>&1; r=$?
check "requires cli: a missing configured fleet CLI is refused, named" "rc=$r/$(has "$STUB/out" "$ROOT/no-such-plugly")" "rc=2/yes"
PLUGLY_CLI_COMMAND="sh" "$SCRIPTS/tick-runner.sh" --preflight > "$STUB/out" 2>&1; check "requires cli: a present fleet CLI passes" "rc=$?" "rc=0"
# the shipped steps carry their dependencies
# the shipped example with its opt-in sync-status step switched on (the rate-gate cases below need it)
PROD="$ROOT/prod-from-example.yaml"
sed 's/^    # - { name: sync-status,/    - { name: sync-status,/' "$(cd "$SCRIPTS/.." && pwd)/config.example.yaml" > "$PROD"
check "example config: the rate step requires gh" "$(yq -o=json -I=0 '.tick.steps[] | select(.name == "rate") | .requires' "$PROD")" '["gh"]'
check "example config: discover requires gh, git, python3 and cli" "$(yq -o=json -I=0 '.tick.steps[] | select(.name == "discover") | .requires' "$PROD")" '["gh","git","python3","cli"]'
EXA="$(cd "$SCRIPTS/.." && pwd)/config.example.yaml"
check "example config: no fleet-state step (cron never writes cm:state)" "$(yq '[.tick.steps[] | select(.name == "fleet-state")] | length' "$PROD")" "0"
check "example config: no fleet-state step (cron never writes cm:state)" "$(yq '[.tick.steps[] | select(.name == "fleet-state")] | length' "$EXA")" "0"
check "example config: lessons-due has no requires (a due-check needs no CLI)" "$(yq '.tick.steps[] | select(.name == "lessons-due") | has("requires")' "$PROD")" "false"
check "example config: lessons-due has no requires (a due-check needs no CLI)" "$(yq '.tick.steps[] | select(.name == "lessons-due") | has("requires")' "$EXA")" "false"
check "example config: the rate step requires gh" "$(yq -o=json -I=0 '.tick.steps[] | select(.name == "rate") | .requires' "$EXA")" '["gh"]'
check "example config: discover requires gh, git, python3 and cli" "$(yq -o=json -I=0 '.tick.steps[] | select(.name == "discover") | .requires' "$EXA")" '["gh","git","python3","cli"]'
for f in "$PROD" "$EXA"; do check "$(basename "$f"): the steps that run jsanitize or jstrings (python3) require python3" "$(yq -o=json -I=0 '[.tick.steps[] | select(.name | test("^(discover|abrupt|waiting|asks|pane-stalls|session-tree)$")) | select((.requires // []) | contains(["python3"]) | not) | .name]' "$f")" "[]"; done

# the drive ladder runs from the runner: the tick-start stamp first, the asks json after asks, stall.sh after both
for f in "$PROD" "$EXA"; do
  b="$(basename "$f")"
  check "$b: the first step is tick-start" "$(yq '.tick.steps[0].name' "$f")" "tick-start"
  check "$b: tick-start writes the stamp the drive ladder reads" "$(yq '.tick.steps[0].cmd' "$f" | grep -cF 'date -u +%FT%TZ > "$CM_HOME/tick-start"')" "1"
  check "$b: asks-json comes right after asks, and needs python3 and cli" "$(yq -o=json -I=0 '.tick.steps' "$f" | jq '[.[].name] | index("asks-json") - index("asks")')/$(yq -o=json -I=0 '.tick.steps[] | select(.name == "asks-json") | .requires' "$f")" '1/["python3","cli"]'
  check "$b: asks-json saves the peek to last-asks.json" "$(yq '.tick.steps[] | select(.name == "asks-json") | .cmd' "$f" | grep -cF 'scripts/asks.sh --json --peek > "$CM_HOME/last-asks.json"')" "1"
  check "$b: stall comes right after asks-json" "$(yq -o=json -I=0 '.tick.steps' "$f" | jq '[.[].name] | index("stall") - index("asks-json")')" "1"
  check "$b: stall needs discover and classify" "$(yq -o=json -I=0 '.tick.steps[] | select(.name == "stall") | .needs' "$f")" '["discover","classify"]'
  sc="$(yq '.tick.steps[] | select(.name == "stall") | .cmd' "$f")"
  check "$b: stall runs stall.sh on the saved classify, discover, asks, the ledger and the tick start" "$(for w in 'scripts/stall.sh' '--classify "$CM_HOME/last-classify.json"' '--discover "$CM_HOME/last-discover.json"' '--asks "$CM_HOME/last-asks.json"' '--ledger "$CM_HOME/ledger.json"' '--since "$(cat "$CM_HOME/tick-start")"'; do grep -qF -- "$w" <<<"$sc" && printf y || printf n; done)" "yyyyyy"
done
# the shipped tick-start step really writes an ISO stamp when the runner runs it
ts="$(yq -o=json -I=0 '.tick.steps[0].cmd' "$EXA" | jq -r .)"
mkcfg "    - { name: tick-start, cmd: $(jq -nr --arg c "$ts" '$c | @json') }"
runner >/dev/null
check "example tick-start step: the runner writes an ISO UTC stamp to \$CM_HOME/tick-start" "$(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$CM_HOME/tick-start")" "1"

# ---- a boolean is not a default: on_fail, timeout_s and needs reject false and true, null means omitted ----------
for kv in 'on_fail: false' 'on_fail: true' 'timeout_s: false' 'timeout_s: true' 'needs: false' 'needs: true'; do
  rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"; mkcfg "    - { name: a, cmd: \"echo one\", $kv }"
  check "a step with $kv: tick exits 2, nothing run" "$(runner)/$([ -e "$CM_HOME/tick/a.out" ] && echo ran || echo clean)" "rc=2/clean"
check "a step with $kv: config-check names tick.steps" "$("$SCRIPTS/config-check.sh" --config "$CM_CONFIG" 2>&1 | grep -c '^FAIL tick.steps')" "1"
done
mkcfg '    - { name: a, cmd: "echo one", on_fail: null, timeout_s: null, needs: null }'
check "config-check: the tick.steps label names requires" "$("$SCRIPTS/config-check.sh" --config "$CM_CONFIG" 2>&1 | grep -c '^ok  *tick.steps:.*requires')" "1"
check "a step with null on_fail, timeout_s and needs: the defaults apply, tick exits 0" "$(runner)" "rc=0"

# ---- publish: a reader pins one complete run; a running tick is invisible until it ends ------------------------
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"
mkdir -p "$CM_HOME/tick"; printf 'legacy a rc=0 1s\n' > "$CM_HOME/tick/rc"; echo old > "$CM_HOME/tick/legacy.out"
mkcfg '    - { name: a, cmd: "echo one" }'
check "publish: first tick exits 0" "$(runner)" "rc=0"
check "publish: tick is a pointer to one run, legacy flat files are gone" "$([ -L "$CM_HOME/tick" ] && echo link)/$(ls "$CM_HOME/tick/legacy.out" 2>/dev/null | wc -l | tr -d ' ')/$(cat "$CM_HOME/tick/a.out")" "link/0/one"
T1="$(readlink -f "$CM_HOME/tick")"
mkcfg '    - { name: a, cmd: "sleep 3; echo two" }'
"$SCRIPTS/tick-runner.sh" > "$STUB/out2" 2>&1 & rp=$!
sleep 1
check "publish: while a tick runs, tick still points at the last complete run" "$(readlink -f "$CM_HOME/tick" | cmp -s - <(echo "$T1") && echo same)/$(cat "$CM_HOME/tick/a.out")/$(tail -n 1 "$CM_HOME/tick/rc")" "same/one/DONE"
wait "$rp"
check "publish: after it ends tick points at the new run, whole" "$([ "$(readlink -f "$CM_HOME/tick")" != "$T1" ] && echo moved)/$(cat "$CM_HOME/tick/a.out")/$(tail -n 1 "$CM_HOME/tick/rc")" "moved/two/DONE"
for i in 1 2 3 4; do mkcfg '    - { name: a, cmd: "true" }'; runner >/dev/null; sleep 1; done
check "publish: only the newest 3 runs are kept" "$(ls -d "$CM_HOME"/tick.d/r-* | wc -l | tr -d ' ')" "3"

# ---- a step's leftovers die with the step: nothing writes after the run is published ----------------------------
# an inner timeout(1) puts its command in a process group of its own, out of the outer timeout's reach
mkcfg '    - { name: leave, cmd: "timeout 60 bash -c \"sleep 2; echo late > \\\"$CM_TICK_OUT/late\\\"\" &" }
    - { name: hung, cmd: "timeout 60 bash -c \"sleep 3; echo late2 > \\\"$CM_TICK_OUT/late2\\\"\" & sleep 30", timeout_s: 1, on_fail: fail }'
rm -f "$STUB/late.dir"
check "reap: tick exits 1 on the timed-out step" "$(runner)" "rc=1"
RD="$(readlink -f "$CM_HOME/tick")"
sleep 4
check "reap: a detached inner command left by a finished step does not write later" "$(ls "$RD/late" 2>/dev/null | wc -l | tr -d ' ')" "0"
check "reap: the inner command of a timed-out step does not write later" "$(ls "$RD/late2" 2>/dev/null | wc -l | tr -d ' ')" "0"

# pruning: never the run `tick` links to, and unfinished leftovers (newer by name) do not push finished runs out
for i in 1 2; do mkcfg '    - { name: a, cmd: "true" }'; runner >/dev/null; sleep 1; done
for i in 1 2 3; do mkdir -p "$CM_HOME/tick.d/r-2999010${i}T000000Z-1"; echo "a rc=0 1s" > "$CM_HOME/tick.d/r-2999010${i}T000000Z-1/rc"; done
check "prune: a tick with newer unfinished leftovers about exits 0" "$(runner)" "rc=0"
check "prune: tick still links to a whole run" "$(tail -n 1 "$CM_HOME/tick/rc")" "DONE"
check "prune: the unfinished leftovers are gone, the new run and 2 finished ones stay" "$(ls -d "$CM_HOME"/tick.d/r-* | wc -l | tr -d ' ')/$(ls -d "$CM_HOME"/tick.d/r-2999* 2>/dev/null | wc -l | tr -d ' ')" "3/0"

# ---- ps without a usable session id (macOS): fail closed before the lock, nothing run ------------------------------
FPS="$ROOT/fakeps"; mkdir -p "$FPS"; printf '#!/usr/bin/env bash\necho "-"\n' > "$FPS/ps"; chmod +x "$FPS/ps"
mkcfg '    - { name: a, cmd: "echo ran > \"$CM_TICK_OUT/a.marker\"" }'
rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d"
PATH="$FPS:$PATH" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1; check "ps prints no session id: tick exits 2" "rc=$?" "rc=2"
check "ps prints no session id: the line says so, nothing ran, no run directory" "$(has "$STUB/out" 'TICK FAILED: ps cannot print a session id')/$(ls "$CM_HOME/tick.d" 2>/dev/null | wc -l | tr -d ' ')" "yes/0"

# ---- a run record that cannot be written is never published; the previous run stays ---------------------------------
mkcfg '    - { name: a, cmd: "echo good-run" }'; runner > /dev/null
GOODRUN="$(readlink -f "$CM_HOME/tick")"
mkcfg '    - { name: a, cmd: "rm \"$CM_TICK_OUT/rc\"; mkdir \"$CM_TICK_OUT/rc\"" }
    - { name: b, cmd: "echo b" }'
check "unwritable rc: tick exits 3" "$(runner)" "rc=3"
check "unwritable rc: the line says the record could not be written" "$(has "$STUB/out" 'TICK FAILED: cannot write the run record')" yes
check "unwritable rc: tick still links to the previous whole run" "$([ "$(readlink -f "$CM_HOME/tick")" = "$GOODRUN" ] && echo same)/$(cat "$CM_HOME/tick/a.out")/$(tail -n 1 "$CM_HOME/tick/rc")" "same/good-run/DONE"

# run directory names sort as time then a zero-padded pid
mkcfg '    - { name: a, cmd: "true" }'; runner > /dev/null
check "run directory name is r-<UTC time>-<pid padded to 7>" "$(basename "$(readlink -f "$CM_HOME/tick")" | grep -cE '^r-[0-9]{8}T[0-9]{6}Z-[0-9]{7}$')" "1"

# ---- timeout binary: gtimeout gets the same forced-kill deadline, none at all is refused before the lock -----
NT="$ROOT/nt"; mkdir -p "$NT"
for t in bash jq yq flock cat date mkdir rm grep sed tail cut dirname basename ls mv ln tr awk head sort wc uname readlink id mktemp env true sleep printf perl ps cp; do
  p="$(command -v "$t" 2>/dev/null)"; case "$p" in /*) ln -sf "$p" "$NT/$t" ;; esac
done
mkcfg '    - { name: a, cmd: "echo hi", timeout_s: 7 }'
rm -rf -- "${CM_HOME:?}/tick"
PATH="$NT" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1; check "no timeout binary: tick exits 2" "rc=$?" "rc=2"
check "no timeout binary: the line says so, nothing ran, no lock" "$(has "$STUB/out" 'TICK FAILED: no timeout(1) or gtimeout')/$(ls "$CM_HOME/tick" 2>/dev/null | wc -l | tr -d ' ')" "yes/0"
REALTO="$(command -v timeout)"
printf '#!/usr/bin/env bash\necho "$*" >> "$STUB/gtimeout.calls"\nexec %s "$@"\n' "$REALTO" > "$NT/gtimeout"; chmod +x "$NT/gtimeout"
rm -f "$STUB/gtimeout.calls"
PATH="$NT" "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1; check "gtimeout only: tick exits 0" "rc=$?" "rc=0"
check "gtimeout only: the step ran under -k 30 and its own timeout" "$(cut -d' ' -f1-3 "$STUB/gtimeout.calls")" "-k 30 7"
rm -f "$NT/gtimeout"

# a line holding two JSON objects is not one row: never read as good (a slurp would take the second as the newest)
mkcfg "$STEPS_SYNC"
log '{"status":"failed","at":"2026-11-24T10:00:00Z"}{"status":"good","at":"2026-11-25T10:00:00Z"}'
check "two objects on the newest line: tick exits 1" "$(runner)" "rc=1"
check "two objects on the newest line: SYNC BLOCKED unparseable" "$(has "$CM_HOME/tick/sync-status.out" 'SYNC BLOCKED unparseable')" yes
log "$BAD" '[{"status":"good"}]'
check "a row that is not an object: tick exits 1" "$(runner)" "rc=1"
log '' "$GOOD" ''
check "blank lines between rows are ignored" "$(runner)" "rc=0"
# a name with a trailing newline passes an unanchored ^..$ test: it must be refused
mkcfg '    - { name: "a\n", cmd: "true" }'
check "step name with a trailing newline: tick exits 2" "$(runner)" "rc=2"

# ---- needs: a step runs only when what it needs ended rc=0 --------------------------------------------------
mkcfg '    - { name: disc, cmd: "exit 4", on_fail: fail }
    - { name: dep, needs: [disc], cmd: "echo ran > \"$CM_TICK_OUT/dep.marker\"" }
    - { name: free, cmd: "echo ran > \"$CM_TICK_OUT/free.marker\"" }'
rm -f "$CM_HOME/tick/"*.marker
check "needs: discover failed, tick exits 1" "$(runner)" "rc=1"
check "needs: the dependent step did not run" "$(ls "$CM_HOME/tick/dep.marker" 2>/dev/null | wc -l | tr -d ' ')" "0"
check "needs: the rc file says skipped" "$(has "$CM_HOME/tick/rc" 'dep skipped (needs: disc)')" yes
check "needs: an independent step still ran" "$(cat "$CM_HOME/tick/free.marker" 2>/dev/null)" "ran"
# a step name that merely ends in the needed name (pre-disc) must not satisfy it
mkcfg '    - { name: pre-disc, cmd: "true" }
    - { name: disc, cmd: "exit 4", on_fail: fail }
    - { name: dep, needs: [disc], cmd: "echo ran > \"$CM_TICK_OUT/dep.marker\"" }'
rm -f "$CM_HOME/tick/"*.marker
check "needs: pre-disc ok and disc failed, tick exits 1" "$(runner)" "rc=1"
check "needs: pre-disc rc=0 does not satisfy needs disc" "$(ls "$CM_HOME/tick/dep.marker" 2>/dev/null | wc -l | tr -d ' ')/$(has "$CM_HOME/tick/rc" 'dep skipped (needs: disc)')" "0/yes"
mkcfg '    - { name: dep, needs: [later], cmd: "true" }
    - { name: later, cmd: "true" }'
check "needs: a step named later is malformed, exit 2" "$(runner)" "rc=2"

# ---- the lock is not inherited by a step's background child -------------------------------------------------
mkcfg '    - { name: bg, cmd: "perl -MPOSIX -e \"POSIX::setsid(); exec q(sleep), q(25)\" & echo $! > \"$CM_TICK_OUT/bg.pid\"" }'
check "background child: first tick exits 0" "$(runner)" "rc=0"
check "background child: a second tick is not locked out" "$(runner)" "rc=0"
bgpid="$(cat "$CM_HOME/tick/bg.pid" 2>/dev/null)"; case "$bgpid" in ''|*[!0-9]*) ;; *) kill "$bgpid" 2>/dev/null ;; esac

# ---- stub plugly CLI for the fleet-state.sh write tests below ----------------------------------------------
cat > "$ROOT/bin/plugly" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB/plugly.calls"
echo "$1 $2 fd8=$([ -e "/proc/$$/fd/8" ] && echo open || echo closed)" >> "$STUB/plugly.fd"
sel=""; prev=""; cmt=""
for a in "$@"; do [ "$prev" = --worktree ] && sel="$a"; [ "$prev" = --comment ] && cmt="$a"; prev="$a"; done
case "$sel" in "path:$FS_PATH"|"name:concertmaster") name=concertmaster ;; *) name=some-worker ;; esac
if [ "$2" = set ]; then sleep "${FS_SET_SLEEP:-0}"; [ "$name" = concertmaster ] && printf '%s' "$cmt" > "$STUB/comment"; echo '{"ok":true}'
else jq -n --arg n "$name" --arg c "$(cat "$STUB/comment" 2>/dev/null)" '{ok:true,result:{worktree:{displayName:$n,comment:$c}}}'; fi
S
chmod +x "$ROOT/bin/plugly"
# ---- fleet-state write: the tick and the agent's turn are serialised, no lost freeze=on ----------------------
# the agent flips freeze on while another bare write is in flight; the slow set widens the window
printf 'schema: concertmaster.config/v1\ncli: plugly\nproject: { name: T, id: plugly-test }\nworktrees: { self_name: concertmaster, self_path: /x/cm }\n' > "$CM_CONFIG"
printf '{"project":"plugly-test","workers":{}}\n' > "$CM_HOME/ledger.json"
printf 'cm:state freeze=off window=unknown prod=unknown at=2026-11-01T00:00:00Z' > "$STUB/comment"
( export FS_PATH=/x/cm CM_STATE_WORKTREE=path:/x/cm
  FS_SET_SLEEP=1 CM_NOW=2026-11-26T10:00:00Z "$SCRIPTS/fleet-state.sh" write --freeze on > "$STUB/fs-a.out" 2>&1 &
  fsa=$!; sleep 0.4
  FS_SET_SLEEP=1 CM_NOW=2026-11-26T10:00:05Z "$SCRIPTS/fleet-state.sh" write > "$STUB/fs-b.out" 2>&1; echo "b=$?" > "$STUB/fs-b.rc"
  wait "$fsa"; echo "a=$?" > "$STUB/fs-a.rc" )
check "fleet-state race: both writers exit 0" "$(cat "$STUB/fs-a.rc" "$STUB/fs-b.rc" | tr '\n' ' ')" "a=0 b=0 "
check "fleet-state race: the agent's freeze=on survives the bare write" "$(grep -c 'freeze=on' "$STUB/comment")/$(grep -c 'freeze=off' "$STUB/comment")" "1/0"
check "fleet-state race: the lock file is under CM_HOME" "$(ls "$CM_HOME/fleet-state.lock" 2>/dev/null | wc -l | tr -d ' ')" "1"

# ---- example config: GitHub-calling steps honour the rate gate, programme re-classifies after the fold -------
rategate() { # rategate <core> <graphql>: the example rate step, discover, unlinked-prs, sync-status, df; commands replaced by a marker
  printf '{"resources":{"core":{"remaining":%s},"graphql":{"remaining":%s}}}\n' "$1" "$2" > "$STUB/rate.json"
  printf 'schema: concertmaster.config/v1\ncli: plugly\nproject: { name: T, id: plugly-test }\ntick: { steps: [] }\n' > "$CM_CONFIG"
  yq -i ".tick.steps = [load(\"$PROD\").tick.steps[] | select(.name | test(\"^(rate|df|discover|unlinked-prs|sync-status)$\"))]
         | (.tick.steps[] | select(.name != \"rate\" and .name != \"sync-status\")).cmd = \"true\"
         | .tick.sync_status = {\"repo\": \"o/acme-sync\", \"log\": \"sync/sync-log.jsonl\", \"ref\": \"main\"}" "$CM_CONFIG"
  runner
}
check "rate gate, plenty left: tick exits 0" "$(rategate 5000 5000)" "rc=0"
check "rate gate, plenty left: the PR-calling steps ran" "$(grep -cE '^(discover|unlinked-prs|sync-status) rc=0 ' "$CM_HOME/tick/rc")" "3"
check "rate gate, core under 800: tick exits 0 (backoff is not a failure)" "$(rategate 799 5000)" "rc=0"
check "rate gate, core under 800: rate says BACKOFF and is non-zero" "$(has "$CM_HOME/tick/rate.out" 'BACKOFF')/$(grep -c '^rate rc=3 ' "$CM_HOME/tick/rc")" "yes/1"
check "rate gate, core under 800: discover and unlinked-prs are skipped with the reason" "$(grep -c '^\(discover\|unlinked-prs\) skipped (needs: rate' "$CM_HOME/tick/rc")" "2"
check "rate gate, core under 800: a local step (df) still ran" "$(grep -c '^df rc=0 ' "$CM_HOME/tick/rc")" "1"
check "rate gate, graphql under 800: backoff too" "$(rategate 5000 100 >/dev/null; grep -c '^discover skipped' "$CM_HOME/tick/rc")" "1"
check "rate gate, gh cannot answer: rate fails and the PR steps are skipped" "$(rm -f "$STUB/rate.json"; rategate 1 1 >/dev/null; rm -f "$STUB/rate.json"; runner >/dev/null; grep -c '^discover skipped' "$CM_HOME/tick/rc")" "1"
check "example config: programme re-runs classify then rolls up" "$(yq '.tick.steps[] | select(.name == "programme") | .cmd' "$PROD" | grep -c '^scripts/classify.sh < .*last-classify.json" && scripts/programme-rollup.sh')" "1"
check "example config: programme comes after comment-fold" "$(yq '.tick.steps | to_entries | .[] | select(.value.name == "comment-fold" or .value.name == "programme") | .value.name' "$PROD" | tr '\n' ' ')" "comment-fold programme "

# classify and programme never write a shared file in place: .new then mv, and the table goes in this run's directory
FK="$ROOT/fk"; mkdir -p "$FK/scripts" "$FK/out"
printf '#!/usr/bin/env bash\ncat > /dev/null\n[ -z "${FK_FAIL:-}" ] || { echo partial; exit 1; }\necho "{\\"rows\\":[]}"\n' > "$FK/scripts/classify.sh"
printf '#!/usr/bin/env bash\necho "| programme table |"\n' > "$FK/scripts/programme-rollup.sh"; chmod +x "$FK/scripts/classify.sh" "$FK/scripts/programme-rollup.sh"
echo '{}' > "$CM_HOME/last-discover.json"; echo '{"rows":["old"]}' > "$CM_HOME/last-classify.json"; rm -f "$CM_HOME/programmes.md"
pcmd() { yq ".tick.steps[] | select(.name == \"$1\") | .cmd" "$PROD"; }
( cd "$FK" && CM_TICK_OUT="$FK/out" bash -c "$(pcmd programme)" ) > /dev/null 2>&1
check "programme: the table is written to the run directory, not to a shared file" "$(cat "$FK/out/programmes.md" 2>/dev/null)/$(ls "$CM_HOME/programmes.md" 2>/dev/null | wc -l | tr -d ' ')" "| programme table |/0"
check "programme: last-classify.json is the new classification, no .new left" "$(cat "$CM_HOME/last-classify.json")/$(ls "$CM_HOME"/last-classify.json.new 2>/dev/null | wc -l | tr -d ' ')" '{"rows":[]}/0'
echo '{"rows":["old"]}' > "$CM_HOME/last-classify.json"
( cd "$FK" && FK_FAIL=1 CM_TICK_OUT="$FK/out" bash -c "$(pcmd classify)" ) > /dev/null 2>&1
check "classify failing: the old last-classify.json is left whole" "$(cat "$CM_HOME/last-classify.json")" '{"rows":["old"]}'
( cd "$FK" && FK_FAIL=1 CM_TICK_OUT="$FK/out" bash -c "$(pcmd programme)" ) > /dev/null 2>&1
check "programme with classify failing: the old last-classify.json is left whole" "$(cat "$CM_HOME/last-classify.json")" '{"rows":["old"]}'

# sync-status under a backoff: no GitHub call, the last verdict stays visible; a blocker stays until a good row is seen
log "$GOOD"; rm -f "$CM_HOME/sync-status.last"
check "rate gate, sync-status live with plenty left: good, tick exits 0" "$(rategate 5000 5000)" "rc=0"
check "rate gate, sync-status live: says good, not unverified" "$(has "$CM_HOME/tick/sync-status.out" 'SYNC good newest=good')" yes
rm -f "$STUB/gh.calls"
check "rate gate, backoff after a good verdict: tick exits 0" "$(rategate 100 5000)" "rc=0"
check "rate gate, backoff after good: sync-status ran, unverified, and made no GitHub call" "$(has "$CM_HOME/tick/sync-status.out" 'SYNC good (unverified, rate backoff)')/$(grep -c '^api -H\|^pr list' "$STUB/gh.calls" 2>/dev/null)" "yes/0"
log "$BAD"
check "rate gate, sync-status live with a bad row: the tick fails" "$(rategate 5000 5000)" "rc=1"
rm -f "$STUB/gh.calls"
check "rate gate, backoff after a bad verdict: the tick still fails" "$(rategate 100 5000)" "rc=1"
check "rate gate, backoff after bad: SYNC BLOCKED (unverified, rate backoff), no GitHub call" "$(has "$CM_HOME/tick/sync-status.out" 'SYNC BLOCKED (unverified, rate backoff)')/$(grep -c '^api -H\|^pr list' "$STUB/gh.calls" 2>/dev/null)" "yes/0"
log "$GOOD"; rm -f "$STUB/gh.calls"
check "rate gate, backoff keeps the blocker until a good row is seen live" "$(rategate 100 5000)" "rc=1"
check "rate gate, a live good row clears it" "$(rategate 5000 5000)/$(rategate 100 5000)" "rc=0/rc=0"
rm -f "$CM_HOME/sync-status.last"
check "rate gate, backoff with no earlier verdict: blocked (fails closed)" "$(rategate 100 5000)/$(has "$CM_HOME/tick/sync-status.out" 'no earlier verdict')" "rc=1/yes"
# a newer verdict that cannot be saved must not leave the older good readable
log "$GOOD"; rm -f "$CM_HOME/sync-status.last"; rategate 5000 5000 > /dev/null
printf '#!/bin/sh\ncase "$*" in *sync-status.last*) exit 1 ;; esac\nexec /bin/mv "$@"\n' > "$SHIM/mv"; chmod +x "$SHIM/mv"
log "$BAD"; PATH="$SHIM:$PATH" rategate 5000 5000 > /dev/null; rm -f "$SHIM/mv"
check "rate gate, a newer verdict that could not be saved: the old good is gone, backoff is blocked" "$(rategate 100 5000)/$(has "$CM_HOME/tick/sync-status.out" 'no earlier verdict')" "rc=1/yes"
check "example config: sync-status is not skipped by the rate gate" "$(yq -o=json -I=0 '.tick.steps[] | select(.name == "sync-status") | .needs' "$PROD")" "null"

# the lock is not handed to the CLI it calls; without flock(1) the write is refused, nothing set; a dry run still works
printf 'schema: concertmaster.config/v1\ncli: plugly\nproject: { name: T, id: plugly-test }\nworktrees: { self_name: concertmaster, self_path: /x/cm }\n' > "$CM_CONFIG"
printf '{"project":"plugly-test","workers":{}}\n' > "$CM_HOME/ledger.json"
rm -f "$STUB/plugly.fd"; printf 'cm:state freeze=off window=unknown prod=unknown at=2026-11-01T00:00:00Z' > "$STUB/comment"
FS_PATH=/x/cm CM_STATE_WORKTREE=path:/x/cm CM_NOW=2026-11-26T11:00:00Z "$SCRIPTS/fleet-state.sh" write --freeze on > "$STUB/out" 2>&1
check "fleet-state: write succeeded and called the CLI" "$(has "$STUB/out" 'fleet-state: wrote freeze=on')/$(grep -c . "$STUB/plugly.fd")" "yes/4"
check "fleet-state: no CLI call inherited the write lock (fd 8)" "$(grep -c 'fd8=open' "$STUB/plugly.fd")" "0"
NF="$ROOT/nf"; mkdir -p "$NF"
for t in bash jq yq awk sed grep cat date tr mktemp mkdir rm rmdir mv sort head tail cut wc ls find dirname basename env sleep paste printf uname id ln readlink timeout cp tee xargs sh; do
  p="$(command -v "$t" 2>/dev/null)"; case "$p" in /*) ln -sf "$p" "$NF/$t" ;; esac
done
ln -sf "$ROOT/bin/plugly" "$NF/plugly"
printf 'cm:state freeze=off window=unknown prod=unknown at=2026-11-01T00:00:00Z' > "$STUB/comment"; rm -f "$STUB/plugly.calls"
check "fleet-state without flock: no flock on this PATH" "$(PATH="$NF" command -v flock | wc -l | tr -d ' ')" "0"
( export FS_PATH=/x/cm CM_STATE_WORKTREE=path:/x/cm PATH="$NF"; CM_NOW=2026-11-26T12:00:00Z "$SCRIPTS/fleet-state.sh" write --freeze on > "$STUB/out" 2>&1; echo "rc=$?" > "$STUB/fs.rc" )
check "fleet-state without flock: the write is refused" "$(cat "$STUB/fs.rc")/$(has "$STUB/out" 'flock(1) is required')" "rc=1/yes"
check "fleet-state without flock: nothing written, the CLI was not asked to set" "$(grep -c 'freeze=on' "$STUB/comment")/$(cat "$STUB/plugly.calls" 2>/dev/null | grep -c 'worktree set')" "0/0"
check "fleet-state without flock: a dry run still works" "$( ( export FS_PATH=/x/cm CM_STATE_WORKTREE=path:/x/cm PATH="$NF"; CM_NOW=2026-11-26T12:00:00Z "$SCRIPTS/fleet-state.sh" write --freeze on --dry-run 2>&1 ) | grep -c 'cm:state freeze=on')" "1"

# a cached good verdict goes stale after 2 h; the verdict is kept before the optional PR lookup; both GitHub calls are bounded
SL="$CM_HOME/sync-status.last"; mkcfg "$STEPS_SYNC"
printf 'GOOD\nSYNC good newest=good at=x age=1h lastgood=x fixPRs=none\n%s\n%s\n' "$(( $(date +%s) - 600 ))" "o/acme-sync sync/sync-log.jsonl main" > "$SL"
"$SCRIPTS/sync-status.sh" --cached > "$STUB/out" 2>&1; check "sync-status cached good, read 10 min ago: good, exit 0" "rc=$?/$(has "$STUB/out" 'SYNC good (unverified, rate backoff)')" "rc=0/yes"
printf 'GOOD\nSYNC good newest=good at=x age=1h lastgood=x fixPRs=none\n%s\n%s\n' "$(( $(date +%s) - 7300 ))" "o/acme-sync sync/sync-log.jsonl main" > "$SL"
"$SCRIPTS/sync-status.sh" --cached > "$STUB/out" 2>&1; check "sync-status cached good, read 2 h ago: SYNC BLOCKED stale, exit 3" "rc=$?/$(has "$STUB/out" 'SYNC BLOCKED stale (cached good older than 2h)')" "rc=3/yes"
printf 'GOOD\nSYNC good newest=good at=x age=1h lastgood=x fixPRs=none\n' > "$SL"
"$SCRIPTS/sync-status.sh" --cached > "$STUB/out" 2>&1; check "sync-status cached good with no read time: stale, exit 3" "rc=$?" "rc=3"
# the cached verdict belongs to one repo, log and ref
for src in "o/other sync/sync-log.jsonl main" "o/acme-sync other/log.jsonl main" "o/acme-sync sync/sync-log.jsonl dev" ""; do
  printf 'GOOD\nSYNC good newest=good at=x age=1h lastgood=x fixPRs=none\n%s\n%s\n' "$(( $(date +%s) - 60 ))" "$src" > "$SL"
  "$SCRIPTS/sync-status.sh" --cached > "$STUB/out" 2>&1; check "sync-status cached good for another source ('$src'): SYNC BLOCKED (source changed), exit 3" "rc=$?/$(has "$STUB/out" 'SYNC BLOCKED (source changed')" "rc=3/yes"
done
log "$GOOD"; "$SCRIPTS/sync-status.sh" > /dev/null 2>&1
mkcfg "$STEPS_SYNC"; sed -i 's|repo: o/acme-sync|repo: o/moved|' "$CM_CONFIG"
"$SCRIPTS/sync-status.sh" --cached > "$STUB/out" 2>&1; check "sync-status: a live good, then the config repo changes: --cached is blocked (source changed)" "rc=$?/$(has "$STUB/out" 'SYNC BLOCKED (source changed')" "rc=3/yes"
mkcfg "$STEPS_SYNC"
"$SCRIPTS/sync-status.sh" --cached > "$STUB/out" 2>&1; check "sync-status: same source again: the cached good is shown" "rc=$?/$(has "$STUB/out" 'SYNC good (unverified, rate backoff)')" "rc=0/yes"
log "$GOOD"; rm -f "$STUB/gh-hang" "$STUB/gh-hang-pr"
"$SCRIPTS/sync-status.sh" > "$STUB/out" 2>&1; check "sync-status live good: the record carries the read time" "$(sed -n 3p "$SL" | grep -cE '^[0-9]{10}$')" "1"
touch "$STUB/gh-hang"
SECONDS=0; CM_SYNC_GH_TIMEOUT=1 "$SCRIPTS/sync-status.sh" > "$STUB/out" 2>&1; rc=$?
check "sync-status, gh api hangs: bounded, exit 3, unreadable" "rc=$rc/$([ "$SECONDS" -lt 10 ] && echo fast)/$(has "$STUB/out" 'SYNC BLOCKED unreadable')" "rc=3/fast/yes"
check "sync-status, gh api hangs: the cache says blocked" "$(sed -n 1p "$SL")" "BLOCKED"
rm -f "$STUB/gh-hang"; "$SCRIPTS/sync-status.sh" > /dev/null 2>&1; touch "$STUB/gh-hang-pr"
SECONDS=0; CM_SYNC_GH_TIMEOUT=1 "$SCRIPTS/sync-status.sh" > "$STUB/out" 2>&1; rc=$?
check "sync-status, PR lookup hangs: bounded, the verdict stands" "rc=$rc/$([ "$SECONDS" -lt 10 ] && echo fast)/$(has "$STUB/out" 'SYNC good')/$(has "$STUB/out" 'fixPRs=unknown')" "rc=0/fast/yes/yes"
check "sync-status, PR lookup hangs: the record is good" "$(sed -n 1p "$SL")" "GOOD"
rm -f "$STUB/gh-hang-pr"

# ---- tick-install: own marker only, quoted values, % refused, a real write ----------------------------------
mkcfg "$STEPS_SYNC"
printf '%s\n' '0 1 * * * /bin/a # concertmaster-plugly-test-tick-tick' '0 2 * * * /bin/b # concertmaster-acme-plugly-test-tick' \
  '0 3 * * * /bin/c # xconcertmaster-plugly-test-tick' > "$STUB/crontab"
check "install, lookalike markers: exits 0" "$(instw)" "rc=0"
check "install: a marker with a longer tail is kept" "$(grep -cF -- '/bin/a # concertmaster-plugly-test-tick-tick' "$STUB/crontab.written")" "1"
check "install: another project's marker that contains ours is kept" "$(grep -cF -- '/bin/b' "$STUB/crontab.written")" "1"
check "install: a marker with a glued prefix is kept" "$(grep -cF -- '/bin/c' "$STUB/crontab.written")" "1"
check "install: our line is added once, and the summary says appended" "$(grep -c -- "tick-runner.sh >> .* $M\$" "$STUB/crontab.written")/$(has "$STUB/out" 'tick-install: appended')" "1/yes"
printf '%s\n' "0 1 * * * /bin/old $M  " > "$STUB/crontab"
check "install: our old line with trailing blanks is replaced" "$(instw; grep -c '/bin/old' "$STUB/crontab.written")" "rc=0
0"
# our line is replaced where it stands (after the env assignments it relies on), duplicates dropped, appended only when absent
printf '%s\n' 'MAILTO=ops@example.test' "0 1 * * * /bin/old $M" 'FOO=bar' '0 5 * * * /bin/a' "0 2 * * * /bin/dup $M" > "$STUB/crontab"
check "install, marked line in the middle: exits 0" "$(instw)" "rc=0"
check "install: the summary names the line and the dropped duplicate" "$(has "$STUB/out" 'tick-install: replaced at line 2, dropped 1 duplicate')" "yes"
check "install: the new line takes the first old line's place, the duplicate is gone" "$(cat "$STUB/crontab.written" | sed -e 's/^\*\/20 .*umask 077.*/OURS/' | tr '\n' ' ')" "MAILTO=ops@example.test OURS FOO=bar 0 5 * * * /bin/a "
# the crontab may hold secrets: only our own line and a summary are ever printed
printf '%s\n' 'GH_TOKEN=ghp_SECRETTOKEN' 'DB=postgres://u:SECRETPW@h/d' "0 1 * * * /bin/old $M" '0 5 * * * /bin/a SECRETARG' > "$STUB/crontab"
check "install dry-run with secrets in the crontab: exits 0" "$(inst)" "rc=0"
check "install dry-run: no other crontab line is printed" "$(grep -c 'SECRET\|/bin/a' "$STUB/out")" "0"
check "install real with secrets in the crontab: exits 0" "$(instw)" "rc=0"
check "install real: no other crontab line is printed, the secrets are kept in the file" "$(grep -c 'SECRET' "$STUB/out")/$(grep -c 'SECRET' "$STUB/crontab.written")" "0/3"
# the identity and CLI overrides in the installing shell go into the cron line too (quoted), and are checked like the rest
rm -f "$STUB/crontab"
PLUGLY_CLI_COMMAND="/opt/p l/plugly" CM_HOME="$ROOT/led ger" CM_LEDGER="$ROOT/led ger/ledger.json" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
check "install dry-run: PLUGLY_CLI_COMMAND and CM_LEDGER are carried, quoted" "$(grep -cF -- 'PLUGLY_CLI_COMMAND=/opt/p\ l/plugly' "$STUB/out")/$(grep -cF -- 'CM_LEDGER=' "$STUB/out")/$(grep -cF -- 'led\ ger/ledger.json' "$STUB/out")" "1/1/1"
PLUGLY_USER_DATA_PATH="$ROOT/profile" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
check "install dry-run: PLUGLY_USER_DATA_PATH is carried into the cron line" "rc=$?/$(grep -cF -- "PLUGLY_USER_DATA_PATH=$ROOT/profile" "$STUB/out")" "rc=0/1"
PLUGLY_USER_DATA_PATH=rel/profile CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a relative PLUGLY_USER_DATA_PATH is refused (exit 2)" "rc=$?/$(has "$STUB/out" 'PLUGLY_USER_DATA_PATH must be an absolute path')" "rc=2/yes"
check "install dry-run: variables that are not set are not in the line" "$(grep -c 'PLUGLY_CLI_COMMAND\|CM_SELF_PATH' "$STUB/out")" "0"
PLUGLY_CLI_COMMAND='/opt/o%/plugly' CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a % in a carried variable is refused (exit 2)" "rc=$?" "rc=2"
# CM_LEDGER and CM_SELF_PATH must be absolute too; a new CM_HOME is private (mode 700)
CM_LEDGER=rel/led.json CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a relative CM_LEDGER is refused (exit 2)" "rc=$?/$(has "$STUB/out" 'CM_LEDGER must be an absolute path')" "rc=2/yes"
CM_SELF_PATH=rel/cm CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a relative CM_SELF_PATH is refused (exit 2)" "rc=$?/$(has "$STUB/out" 'CM_SELF_PATH must be an absolute path')" "rc=2/yes"
CM_LEDGER="$CM_HOME/ledger.json" CM_SELF_PATH=/x/cm CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: absolute CM_LEDGER (CM_HOME's own) and CM_SELF_PATH are accepted" "rc=$?" "rc=0"
CM_LEDGER="$ROOT/led.json" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a CM_LEDGER that is not CM_HOME/ledger.json is refused (exit 2)" "rc=$?/$(has "$STUB/out" 'different file than')" "rc=2/yes"
mkdir -p "$ROOT/symhome"; ln -sf "$ROOT/led.json" "$ROOT/symhome/ledger.json"
CM_HOME="$ROOT/symhome" CM_LEDGER="$ROOT/symhome/ledger.json" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a ledger that is a symlink is refused (exit 2)" "rc=$?/$(has "$STUB/out" 'a symlink')" "rc=2/yes"
CM_HOME="$ROOT/no-home-yet" CM_LEDGER="$ROOT/no-dir-either/ledger.json" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a fresh CM_HOME and a CM_LEDGER elsewhere, both directories missing, is refused (exit 2)" "rc=$?/$(has "$STUB/out" 'different file than')/$([ -e "$ROOT/no-home-yet" ] && echo made || echo none)" "rc=2/yes/none"
PRIV="$ROOT/priv/cmhome"; rm -f "$STUB/crontab"
( umask 022; CM_HOME="$PRIV" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1 )
check "install real: a new CM_HOME is mode 700 whatever the caller's umask" "$(stat -c %a "$PRIV")" "700"
# a path with a space is shell-quoted, and the quoted line runs the way it reads
SPACEHOME="$ROOT/home dir"; mkdir -p "$SPACEHOME"
rm -f "$STUB/crontab"
CM_HOME="$SPACEHOME" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
check "install dry-run, CM_HOME with a space: line quotes it" "$(grep -cF -- 'CM_HOME=' "$STUB/out")/$(grep -cF -- "home\\ dir" "$STUB/out")" "1/1"
words="$(grep -F -- "$M" "$STUB/out" | head -n 1 | sed -e 's/^[^ ]* [^ ]* [^ ]* [^ ]* [^ ]* //' -e 's/ >> .*//')"
words="${words/"$(printf %q "$SCRIPTS/tick-runner.sh")"/printenv CM_HOME}"
check "install: the quoted line hands the runner the exact CM_HOME" "$(sh -c "$words")" "$SPACEHOME"
PCT="$ROOT/pct%dir"; mkdir -p "$PCT"
CM_HOME="$PCT" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a % in CM_HOME is refused (exit 2)" "rc=$?" "rc=2"
check "install: the refusal names the problem" "$(has "$STUB/out" 'a % or control character')" yes
# a real write goes through crontab(1) once, then it is unchanged
printf '0 1 * * * /bin/keep\n' > "$STUB/crontab"; rm -f "$STUB/crontab.written"
CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1; check "install real: exits 0" "rc=$?" "rc=0"
check "install real: says written" "$(has "$STUB/out" 'tick-install: written')" yes
check "install real: the crontab keeps the other line and has ours" "$(grep -c -- '/bin/keep' "$STUB/crontab.written")/$(grep -cF -- "$M" "$STUB/crontab.written")" "1/1"
cp "$STUB/crontab.written" "$STUB/crontab"; rm -f "$STUB/crontab.written"
CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1
check "install real, second run: unchanged and not rewritten" "$(has "$STUB/out" 'tick-install: unchanged')/$(ls "$STUB/crontab.written" 2>/dev/null | wc -l | tr -d ' ')" "yes/0"

# crontab -l noise on stderr (exit 0) is not crontab text; a non-ASCII byte is refused; the line sets umask; a real write makes the log dir
printf '0 1 * * * /bin/keep\n' > "$STUB/crontab"; : > "$STUB/crontab-warn"
check "install: stderr noise from a good crontab -l read, exits 0" "$(inst)" "rc=0"
check "install: the noise is not in the new crontab" "$(instw >/dev/null; grep -c 'stderr noise' "$STUB/crontab.written")/$(grep -c '/bin/keep' "$STUB/crontab.written")" "0/1"
rm -f "$STUB/crontab-warn"
check "install: the cron line starts with umask 077" "$(grep -c -- '^\*/20 \* \* \* \* umask 077; PATH=' "$STUB/out")" "1"
EACC="$ROOT/caf$(printf '\303\251')"; mkdir -p "$EACC"
CM_HOME="$EACC" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a non-ASCII byte in CM_HOME is refused (exit 2)" "rc=$?" "rc=2"
check "install: the refusal names the problem" "$(has "$STUB/out" 'non-ASCII byte')" yes
FRESH="$ROOT/fresh/cmhome"
CM_HOME="$FRESH" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
check "install dry-run: does not create CM_HOME" "$([ -d "$FRESH" ] && echo made || echo none)" "none"
rm -f "$STUB/crontab"
CM_HOME="$FRESH" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1
check "install real: creates the CM_HOME the log goes to" "rc=$?/$([ -d "$FRESH" ] && echo made || echo none)" "rc=0/made"

# ---- relative CM_HOME and CM_CONFIG: the runner resolves them before it changes directory; the installer refuses them ----
mkdir -p "$ROOT/rel"; printf 'schema: concertmaster.config/v1\nproject: { name: T, id: plugly-test }\ntick:\n  steps:\n    - { name: where, cmd: "printenv CM_HOME; printenv CM_CONFIG" }\n' > "$ROOT/rel/c.yaml"
( cd "$ROOT/rel" && CM_HOME=h CM_CONFIG=c.yaml "$SCRIPTS/tick-runner.sh" > "$STUB/out" 2>&1; echo "rc=$?" > "$STUB/rel.rc" )
check "relative CM_HOME and CM_CONFIG: tick exits 0" "$(cat "$STUB/rel.rc")" "rc=0"
check "relative CM_HOME and CM_CONFIG: the step sees absolute paths, the run is under the resolved home" "$(cat "$ROOT/rel/h/tick/where.out" 2>/dev/null | tr '\n' ' ')" "$ROOT/rel/h $ROOT/rel/c.yaml "
( cd "$ROOT/rel" && CM_HOME=h CM_CONFIG="$ROOT/rel/c.yaml" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; echo "rc=$?" > "$STUB/rel.rc" )
check "install: a relative CM_HOME is refused (exit 2)" "$(cat "$STUB/rel.rc")/$(has "$STUB/out" 'must be an absolute path')" "rc=2/yes"
( cd "$ROOT/rel" && CM_HOME="$ROOT/rel/h" CM_CONFIG=c.yaml "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; echo "rc=$?" > "$STUB/rel.rc" )
check "install: a relative CM_CONFIG is refused (exit 2)" "$(cat "$STUB/rel.rc")/$(has "$STUB/out" 'must be an absolute path')" "rc=2/yes"
# a real run that finds the line unchanged still creates the log dir
FRESH2="$ROOT/fresh2/cmhome"; rm -f "$STUB/crontab"
CM_HOME="$FRESH2" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1; cp "$STUB/crontab.written" "$STUB/crontab"
rm -rf -- "${FRESH2:?}"
CM_HOME="$FRESH2" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1
check "install real, line unchanged: says unchanged and still creates CM_HOME" "$(has "$STUB/out" 'tick-install: unchanged')/$([ -d "$FRESH2" ] && echo made || echo none)" "yes/made"

# ---- tick-install: CM_ONLY_REPOS is session-scoped, so it is refused rather than baked into a cron line ---------
mkcfg "$STEPS_SYNC"; rm -f "$STUB/crontab.written"
CM_ONLY_REPOS="acme/one" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
check "install --dry-run with CM_ONLY_REPOS set: refused (exit 2) with the reason" "rc=$?/$(has "$STUB/out" 'CM_ONLY_REPOS')/$(has "$STUB/out" 'session-scoped')" "rc=2/yes/yes"
CM_ONLY_REPOS="acme/one" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1
check "install with CM_ONLY_REPOS set: refused, crontab untouched" "rc=$?/$([ -f "$STUB/crontab.written" ] && echo written || echo untouched)" "rc=2/untouched"
CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
check "install --dry-run without CM_ONLY_REPOS: fine" "rc=$?" "rc=0"

# ---- tick-install: the preflight sees cron's environment, not this shell's --------------------------------------
mkcfg "$STEPS_SYNC"; mkdir -p "$ROOT/probe"; rm -f "$ROOT/probe.marker"
printf '#!/bin/sh\n[ -z "${PROBE_VAR:-}" ] || touch "%s"\nexec "%s" "$@"\n' "$ROOT/probe.marker" "$(command -v yq)" > "$ROOT/probe/yq"; chmod +x "$ROOT/probe/yq"
PROBE_VAR=1 CM_TICK_PATH="$ROOT/probe:$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
check "install preflight runs in a clean environment (the runner's yq does not see this shell's variables)" "rc=$?/$([ -e "$ROOT/probe.marker" ] && echo leaked || echo clean)" "rc=0/clean"

# ---- tick-install: an explicit CM_CONFIG that is missing or unreadable is refused, never replaced by the adjacent one ---
mkcfg "$STEPS_SYNC"; rm -f "$STUB/crontab.written"
for bad in "$ROOT/no-such-dir/c.yaml" "$ROOT/tmp"; do
  CM_CONFIG="$bad" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
  check "install: CM_CONFIG=$bad (missing or not a file): refused (exit 2) naming it, no fallback" "rc=$?/$(has "$STUB/out" "CM_CONFIG")/$(has "$STUB/out" 'concertmaster-plugly-test-tick')" "rc=2/yes/no"
done
printf 'x: 1\n' > "$ROOT/unreadable.yaml"; chmod 000 "$ROOT/unreadable.yaml"
if [ ! -r "$ROOT/unreadable.yaml" ]; then
  CM_CONFIG="$ROOT/unreadable.yaml" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
  check "install: an unreadable CM_CONFIG is refused (exit 2)" "rc=$?" "rc=2"
fi
rm -f "$ROOT/unreadable.yaml"
CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: the real CM_CONFIG is still accepted" "rc=$?" "rc=0"

# ---- runner: a pinned CM_CONFIG that vanished is refused, never replaced by the adjacent config ----------------
# the fleet CLI is a path that does not exist, so a fallback to the shipped config could never run a step here
mkcfg '    - { name: a, cmd: "echo one" }'; rm -rf -- "${CM_HOME:?}/tick" "${CM_HOME:?}/tick.d" "${CM_HOME:?}/tick.lock"
for mode in "" --preflight; do
  PLUGLY_CLI_COMMAND="$ROOT/no-such-plugly" CM_CONFIG="$ROOT/no-such-dir/c.yaml" "$SCRIPTS/tick-runner.sh" $mode > "$STUB/out" 2>&1; r=$?
  check "runner ${mode:-run}: a vanished CM_CONFIG is refused (exit 2), named, no fallback" "rc=$r/$(has "$STUB/out" 'TICK FAILED: CM_CONFIG')/$(has "$STUB/out" "$ROOT/no-such-dir/c.yaml")" "rc=2/yes/yes"
done
check "runner: a vanished CM_CONFIG takes no lock and creates no run" "$(ls "$CM_HOME/tick" "$CM_HOME/tick.d" "$CM_HOME/tick.lock" 2>/dev/null | wc -l | tr -d ' ')" "0"
PLUGLY_CLI_COMMAND="$ROOT/no-such-plugly" CM_CONFIG="$ROOT/tmp" "$SCRIPTS/tick-runner.sh" --preflight > "$STUB/out" 2>&1
check "runner: a CM_CONFIG that is a directory is refused (exit 2)" "rc=$?/$(has "$STUB/out" 'TICK FAILED: CM_CONFIG')" "rc=2/yes"

# ---- tick-install: an empty or relative cron PATH entry and a relative fleet CLI are refused, crontab untouched ----
mkcfg "$STEPS_SYNC"; mkdir -p "$ROOT/relbin"
for bad in "$CTP:" ":$CTP" "$CTP::/bin" "$CTP:." "$CTP:relbin" "relbin"; do
  rm -f "$STUB/crontab.written"
  CM_TICK_PATH="$bad" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1; r=$?
  check "install: cron PATH '$bad' (empty or relative entry) is refused (exit 2), crontab untouched" "rc=$r/$(has "$STUB/out" 'cron PATH')/$(ls "$STUB/crontab.written" 2>/dev/null | wc -l | tr -d ' ')" "rc=2/yes/0"
done
printf 'schema: concertmaster.config/v1\nproject: { name: T, id: plugly-test }\ncli: plugly\ntick:\n  steps:\n    - { name: a, cmd: "echo one", requires: [cli] }\n' > "$CM_CONFIG"
for rel in ./plugly bin/plugly ../plugly; do
  rm -f "$STUB/crontab.written"
  PLUGLY_CLI_COMMAND="$rel" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1; r=$?
  check "install: relative fleet CLI '$rel' is refused (exit 2), crontab untouched" "rc=$r/$(has "$STUB/out" 'relative')/$(ls "$STUB/crontab.written" 2>/dev/null | wc -l | tr -d ' ')" "rc=2/yes/0"
done
PLUGLY_CLI_COMMAND="$rel" "$SCRIPTS/tick-runner.sh" --preflight > "$STUB/out" 2>&1; check "runner --preflight: a relative fleet CLI is refused (exit 2)" "rc=$?/$(has "$STUB/out" 'relative')" "rc=2/yes"
PLUGLY_CLI_COMMAND=sh CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; check "install: a bare command name and an absolute CTP are still accepted" "rc=$?" "rc=0"
mkcfg "$STEPS_SYNC"

# ---- tick-install: extra arguments are refused (usage, exit 2), nothing is written ---------------------------------
for args in "--dry-run junk" "--dry-run --dry-run" "-h junk" "--dry-run --help"; do
  rm -f "$STUB/crontab.written"
  # shellcheck disable=SC2086  # a word list on purpose
  CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" $args > "$STUB/out" 2>&1; r=$?
  check "install '$args': extra argument refused (exit 2) with the usage, crontab untouched" "rc=$r/$(has "$STUB/out" 'tick-install.sh')/$(ls "$STUB/crontab.written" 2>/dev/null | wc -l | tr -d ' ')" "rc=2/yes/0"
done

# ---- tick-install: a failed or lossy rewrite never reaches `crontab -` -------------------------------------
rm -rf "${ROOT:?}/fresh3"
mkcfg "$STEPS_SYNC"
printf '%s\n' 'MAILTO=ops@example.test' '0 4 * * * /bin/keepme' "0 1 * * * /bin/old $M" > "$STUB/crontab"
printf '#!/bin/sh\nexit 1\n' > "$SHIM/awk"; chmod +x "$SHIM/awk"
rm -f "$STUB/crontab.written"
PATH="$SHIM:$PATH" CM_HOME="$ROOT/fresh3" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1; r=$?
check "install, awk fails: exits non-zero, crontab not written, unrelated job still there" "$([ "$r" -ne 0 ] && echo fail)/$([ -f "$STUB/crontab.written" ] && echo written || echo untouched)/$(grep -c keepme "$STUB/crontab")" "fail/untouched/1"
printf '#!/bin/sh\nexit 0\n' > "$SHIM/awk"
rm -f "$STUB/crontab.written"
PATH="$SHIM:$PATH" CM_HOME="$ROOT/fresh3" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1; r=$?
check "install, awk prints nothing and exits 0: refused, no empty crontab written" "$([ "$r" -ne 0 ] && echo fail)/$([ -f "$STUB/crontab.written" ] && echo written || echo untouched)" "fail/untouched"
printf '#!/bin/sh\nprintf "%%s\\n" "$LINE_ENV"\n' > "$SHIM/awk"
rm -f "$STUB/crontab.written"
PATH="$SHIM:$PATH" CM_HOME="$ROOT/fresh3" CM_TICK_PATH="$CTP" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1; r=$?
check "install, rewrite would drop an unrelated line: refused, nothing written" "$([ "$r" -ne 0 ] && echo fail)/$([ -f "$STUB/crontab.written" ] && echo written || echo untouched)" "fail/untouched"
rm -f "$SHIM/awk"

# ---- tick-install: a non-mutating preflight on the cron PATH before the entry is replaced ---------------------
mkcfg "$STEPS_SYNC"
# a cron PATH like a real one: everything in /usr/bin, plus the tools the runner needs wherever they live here
TP="$ROOT/tp"
mktp() { rm -rf -- "${TP:?}"; mkdir -p "$TP"; for f in /usr/bin/*; do ln -sf "$f" "$TP/${f##*/}"; done
  for t in jq yq flock setsid timeout ps bash perl; do ln -sf "$(command -v $t)" "$TP/$t"; done; }
printf '%s\n' '0 4 * * * /bin/keepme' "0 1 * * * /bin/old $M" > "$STUB/crontab"
pre() { rm -f "$STUB/crontab.written"; CM_TICK_PATH="$1" "$SCRIPTS/tick-install.sh" > "$STUB/out" 2>&1; echo "rc=$?/$([ -f "$STUB/crontab.written" ] && echo written || echo untouched)"; }
mktp
check "install preflight, a complete cron PATH: written" "$(pre "$TP")" "rc=0/written"
rm "$TP/yq"
check "install preflight, yq missing on the cron PATH: refused (exit 2), crontab untouched, names yq" "$(pre "$TP")/$(has "$STUB/out" 'yq')" "rc=2/untouched/yes"
ln -sf "$(command -v yq)" "$TP/yq"; rm "$TP/flock"
check "install preflight, flock missing on the cron PATH: refused (exit 2), crontab untouched, names flock" "$(pre "$TP")/$(has "$STUB/out" 'flock')" "rc=2/untouched/yes"
ln -sf "$(command -v flock)" "$TP/flock"; rm "$TP/timeout"
check "install preflight, no timeout or gtimeout on the cron PATH: refused" "$(pre "$TP")" "rc=2/untouched"
ln -sf "$(command -v timeout)" "$TP/timeout"; rm "$TP/setsid" "$TP/perl"
check "install preflight, neither setsid nor perl on the cron PATH: refused" "$(pre "$TP")" "rc=2/untouched"
ln -sf "$(command -v setsid)" "$TP/setsid"; ln -sf "$(command -v perl)" "$TP/perl"; rm "$TP/ps"; printf '#!/bin/sh\necho\n' > "$TP/ps"; chmod +x "$TP/ps"
check "install preflight, a ps without a session id on the cron PATH: refused" "$(pre "$TP")/$(has "$STUB/out" 'session id')" "rc=2/untouched/yes"
ln -sf "$(command -v ps)" "$TP/ps"; rm "$TP/bash"
check "install preflight, no bash on the cron PATH: refused" "$(pre "$TP")" "rc=2/untouched"
ln -sf "$(command -v bash)" "$TP/bash"
printf 'schema: concertmaster.config/v1\nproject: { name: T, id: plugly-test }\ntick:\n  every_min: 20\n' > "$CM_CONFIG"
check "install preflight, no tick.steps in the config: refused" "$(pre "$TP")/$(has "$STUB/out" 'tick.steps')" "rc=2/untouched/yes"
mkcfg "$STEPS_SYNC"
# --dry-run runs the same preflight and changes nothing
rm "$TP/yq"; rm -rf -- "${ROOT:?}/fresh4"
CM_HOME="$ROOT/fresh4" CM_TICK_PATH="$TP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1
check "install --dry-run, yq missing on the cron PATH: refused (exit 2)" "rc=$?" "rc=2"
ln -sf "$(command -v yq)" "$TP/yq"
CM_HOME="$ROOT/fresh4" CM_TICK_PATH="$TP" "$SCRIPTS/tick-install.sh" --dry-run > "$STUB/out" 2>&1; r=$?
check "install --dry-run, complete PATH: exit 0, no crontab written, no CM_HOME made" "rc=$r/$([ -f "$STUB/crontab.written" ] && echo written || echo untouched)/$([ -e "$ROOT/fresh4" ] && echo made || echo none)" "rc=0/untouched/none"
# the runner's own --preflight: every check before the lock, then out; no lock file, no run directory
rm -rf -- "${ROOT:?}/fresh5"
CM_HOME="$ROOT/fresh5" PATH="$TP:$ROOT/bin" "$SCRIPTS/tick-runner.sh" --preflight > "$STUB/out" 2>&1; r=$?
check "runner --preflight, complete PATH: exit 0, creates nothing" "rc=$r/$([ -e "$ROOT/fresh5" ] && echo made || echo none)" "rc=0/none"
rm "$TP/yq"
CM_HOME="$ROOT/fresh5" PATH="$TP:$ROOT/bin" "$SCRIPTS/tick-runner.sh" --preflight > "$STUB/out" 2>&1; r=$?
check "runner --preflight, no yq: exit 2 naming yq" "rc=$r/$(has "$STUB/out" 'yq')" "rc=2/yes"
rm -rf -- "${TP:?}"

# a step's required tool (gh) missing on the cron PATH: the installer refuses, the crontab stays
mkcfg '    - { name: a, cmd: "echo one", requires: [gh] }'; mktp; rm -f "$TP/gh"   # this host has a real gh in /usr/bin
check "install preflight, gh (a step's requires) missing on the cron PATH: refused, crontab untouched, names gh" "$(pre "$TP")/$(has "$STUB/out" 'requires gh')" "rc=2/untouched/yes"
ln -sf "$ROOT/bin/gh" "$TP/gh"
check "install preflight, gh present on the cron PATH: written" "$(pre "$TP")" "rc=0/written"
rm -rf -- "${TP:?}"
mkcfg "$STEPS_SYNC"

# ---- comment-fold: a 200 KB map, and no promotion on a bare row ------------------------------------------------
mkcfg "$STEPS_SYNC"
cat > "$CM_HOME/ledger.json" <<'J'
{"project":"plugly-test","workers":{"bare":{"host":"local","path":"/x/bare","state":"spawning"},"cm":{"host":"local","path":"/x/cm","state":"spawning"},"live":{"host":"local","path":"/x/live","state":"spawning"},"blk":{"host":"local","path":"/x/blk","state":"spawning"},"done":{"host":"local","path":"/x/done","state":"spawning"},"gitonly":{"host":"local","path":"/x/gitonly","state":"running","lastComment":"cm:blocked needs the owner","updatedAt":"T0"}},"tick":{"count":0}}
J
jq -n '{worktrees: ([range(0;1500) | {host: "local", path: "/x/pad\(.)", comment: ([range(150) | "c"] | join(""))}]
  + [{host:"local",path:"/x/bare",comment:"",agents:[]},
     {host:"local",path:"/x/cm",comment:"cm:running one\nx",agents:[]},
     {host:"local",path:"/x/live",comment:"",agents:[{agentType:"claude",state:"working"}]},
     {host:"local",path:"/x/done",comment:"",agents:[{agentType:"claude",state:"done"}]},
     {host:"local",path:"/x/blk",comment:"cm:spawning waiting",agents:[]},
     {host:"local",path:"/x/gitonly",source:"git",comment:"",agents:[]}])}' > "$CM_HOME/last-discover.json"
check "fold input is over the 128 KB argv cap" "$([ "$(wc -c < "$CM_HOME/last-discover.json")" -gt 200000 ] && echo big)" "big"
"$SCRIPTS/comment-fold.sh" > "$STUB/out" 2>&1; check "comment-fold, 200 KB discover: exits 0" "rc=$?" "rc=0"
check "comment-fold: a bare worktree row stays spawning" "$(jq -r '.workers.bare.state' "$CM_HOME/ledger.json")" "spawning"
check "comment-fold: a cm:running comment promotes" "$(jq -r '.workers.cm.state' "$CM_HOME/ledger.json")" "running"
check "comment-fold: a live agent promotes" "$(jq -r '.workers.live.state' "$CM_HOME/ledger.json")" "running"
check "comment-fold: an agent in state done is not live, stays spawning" "$(jq -r '.workers.done.state' "$CM_HOME/ledger.json")" "spawning"
check "comment-fold: a git-only discovery row (synthetic empty comment) leaves the ledger comment and time alone" "$(jq -c '.workers.gitonly | [.lastComment, .updatedAt, .state]' "$CM_HOME/ledger.json")" '["cm:blocked needs the owner","T0","running"]'
check "comment-fold: another comment keeps spawning" "$(jq -r '.workers.blk.state + " " + .workers.blk.lastComment' "$CM_HOME/ledger.json")" "spawning cm:spawning waiting"
check "comment-fold: the tick is counted and no temp file is left" "$(jq -r '.tick.count' "$CM_HOME/ledger.json")/$(find "$CM_HOME" -maxdepth 1 -name 'fold.*' | wc -l | tr -d ' ')" "1/0"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
