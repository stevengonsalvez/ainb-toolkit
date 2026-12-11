#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# lane-wake-check.sh (test, #247 P-T2): a standing lane with work queued for it and no output past 2 x its loop is flagged
# on any host and for any agent vendor, read through the fleet CLI only; a quiet lane with nothing queued, a lane inside its
# loop, an asleep lane and a non-standing worker are never flagged; a lane with work and no agent terminal is NO-AGENT; a
# host whose terminal list fails is UNREAD (exit 3), never fine. Stub Plugly, synthetic ledger, a mktemp dir.
#
#   scripts/test/lane-wake-check.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/.."
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-lane-wake-t.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then echo "temp dir missing" >&2; exit 1; fi
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

BIN="$ROOT/bin"; FX="$ROOT/fx"; mkdir -p "$BIN" "$FX"
cat > "$BIN/plugly" <<STUB
#!/usr/bin/env bash
env=""
for ((i = 1; i <= \$#; i++)); do [ "\${!i}" = "--environment" ] && { j=\$((i + 1)); env="\${!j}"; }; done
case "\$1 \$2" in
  "terminal list") f="$FX/term-\${env:-local}.json"; [ -r "\$f" ] || { echo "host unreachable" >&2; exit 1; }; cat "\$f" ;;
esac
STUB
chmod +x "$BIN/plugly"
cat > "$ROOT/config.yaml" <<'CFG'
schema: concertmaster.config/v1
github: { org: Acme, main_repo: app }
worktrees: { path_match: "/acme/", plugly_repo: app }
schedule: { lane_loop_minutes: 30 }
lanes:
  - { name: dev-sweeper, loop_minutes: 10 }
CFG
export CM_CONFIG="$ROOT/config.yaml" CM_HOME="$ROOT/home" PLUGLY_CLI_COMMAND="$BIN/plugly"
mkdir -p "$CM_HOME"
NOW=1800000000000; export CM_NOW_MS=$NOW
min() { echo $(( NOW - $1 * 60000 )); }
# ledger: five standing lanes and one single-task worker
cat > "$CM_HOME/ledger.json" <<JSON
{ "workers": {
    "w-pr":   {"standing": true, "state": "running", "lane": "pr-sweeper", "host": "local", "path": "/w/acme/pr-sweeper"},
    "w-dev":  {"standing": true, "state": "running", "lane": "dev-sweeper", "host": "host-a", "path": "/w/acme/dev-sweeper"},
    "w-ops":  {"standing": true, "state": "running", "lane": "ops-sweeper", "host": "local", "path": "/w/acme/ops-sweeper"},
    "w-res":  {"standing": true, "state": "running", "lane": "research-sweeper", "host": "local", "path": "/w/acme/research"},
    "w-epic": {"standing": true, "state": "asleep", "lane": "epic:x", "host": "local", "path": "/w/acme/epic-x"},
    "w-one":  {"standing": false, "state": "running", "lane": "pr-sweeper", "host": "local", "path": "/w/acme/one"} },
  "queue": { "items": [ {"lane": "pr-sweeper", "state": "queued"}, {"lane": "epic:x", "state": "queued"},
                        {"lane": "ops-sweeper", "state": "done"} ] },
  "lanes": { "dev-sweeper": {"queue": [ {"ref": "issue#1"} ]}, "research-sweeper": {"queue": [ {"ref": "q1"} ]} } }
JSON
term() { # term <host> <path=agent=minutes-ago|null>...
  local h="$1"; shift
  printf '%s\n' "$@" | jq -R --argjson now "$NOW" 'split("=") | {worktreePath: .[0], agentIdentity: .[1],
      lastOutputAt: (if .[2] == "null" then null else ($now - ((.[2] | tonumber) * 60000)) end), handle: ("term_" + .[0])}' \
    | jq -sc '{ok: true, result: {terminals: .}}' > "$FX/term-$h.json"
}
W="$S/lane-wake-check.sh"

# pr-sweeper (claude, local, loop 30) quiet 90m with one queued item; ops quiet 90m with nothing queued (done item only);
# research has queued work and no agent; dev (codex, host-a, loop 10) quiet 25m with a lane queue item; epic asleep
term local "/w/acme/pr-sweeper=claude=90" "/w/acme/ops-sweeper=claude=90" "/w/acme/epic-x=claude=500" "/w/acme/one=claude=500"
term host-a "/w/acme/dev-sweeper=codex=25"
OUT="$("$W" 2>&1)"; RC=$?
[ "$RC" = 1 ] && pass "a flagged lane exits 1" || fail "rc" "rc=$RC $OUT"
grep -qx 'IDLE-WITH-WORK w-pr local agent=claude quiet=90m limit=60m queued=1' <<<"$OUT" && pass "claude lane quiet past 2 x its loop with queued work is IDLE-WITH-WORK" || fail "pr" "$OUT"
grep -qx 'IDLE-WITH-WORK w-dev host-a agent=codex quiet=25m limit=20m queued=1' <<<"$OUT" && pass "a codex lane on another host, judged by its own loop (10m) and a lane queue item" || fail "dev" "$OUT"
grep -qx 'NO-AGENT w-res local queued=1' <<<"$OUT" && pass "queued work and no agent terminal is NO-AGENT" || fail "res" "$OUT"
! grep -q 'w-ops' <<<"$OUT" && pass "a quiet lane with nothing queued (a done item only) is not flagged" || fail "ops" "$OUT"
! grep -q 'w-epic' <<<"$OUT" && pass "an asleep lane is not flagged, even with queued work" || fail "epic" "$OUT"
! grep -q 'w-one' <<<"$OUT" && pass "a single-task worker is not judged" || fail "one" "$OUT"

term local "/w/acme/pr-sweeper=claude=50" "/w/acme/research=agy=5"
term host-a "/w/acme/dev-sweeper=codex=15"
OUT="$("$W" 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && pass "lanes inside 2 x their loop are fine: no output, exit 0" || fail "fine" "rc=$RC $OUT"

term local "/w/acme/pr-sweeper=claude=null" "/w/acme/research=agy=5"
mv "$FX/term-host-a.json" "$FX/term-host-a.off"
OUT="$("$W" 2>&1)"; RC=$?
grep -qx 'QUIET-UNKNOWN w-pr local queued=1' <<<"$OUT" && pass "no lastOutputAt with queued work is QUIET-UNKNOWN, never fine" || fail "unknown" "$OUT"
grep -q '^UNREAD host-a: host unreachable' <<<"$OUT" && pass "a host whose terminal list fails is UNREAD" || fail "unread" "$OUT"
term local "/w/acme/pr-sweeper=claude=5" "/w/acme/research=agy=5"
OUT="$("$W" 2>&1)"; RC=$?
[ "$RC" = 3 ] && pass "nothing flagged but a host unread: exit 3, never 0" || fail "unread rc" "rc=$RC $OUT"
OUT="$("$W" --ledger "$ROOT/nope.json" 2>&1)"; RC=$?
[ "$RC" = 2 ] && pass "an unreadable ledger is exit 2" || fail "ledger" "rc=$RC $OUT"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
