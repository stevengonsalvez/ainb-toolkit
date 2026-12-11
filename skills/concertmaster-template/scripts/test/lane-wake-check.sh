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

# round 1 of the review (#255): each case below failed before its fix
L2="$ROOT/l2.json"
led() { printf '{"workers": %s, "queue": {"items": [{"lane": "pr-sweeper", "state": "queued"}]}}' "$1" > "$L2"; }
has() { grep -qx -- "$1" <<<"$OUT"; }
# Major 1: the path under the key "worktree", a trailing slash, and a fresh agent terminal with no worktreePath elsewhere
led '{"w-pr": {"standing": true, "state": "running", "lane": "pr-sweeper", "host": "local", "worktree": "/w/acme/pr-sweeper/"}}'
term local "/w/acme/pr-sweeper=claude=99" "=claude=1"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'IDLE-WITH-WORK w-pr local agent=claude quiet=99m limit=60m queued=1' && [ "$RC" = 1 ] && pass "a path under worktree, with a trailing slash, is matched; a terminal with no path never stands in" || fail "M1 worktree key" "rc=$RC $OUT"
led '{"w-pr": {"standing": true, "state": "running", "lane": "pr-sweeper", "host": "local"}}'
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'UNREAD w-pr: no path' && [ "$RC" = 3 ] && pass "a standing lane with no path is UNREAD (exit 3), never fine" || fail "M1 no path" "rc=$RC $OUT"
term local "/w/acme/pr-sweeper/=claude=99"
led '{"w-pr": {"standing": true, "state": "running", "lane": "pr-sweeper", "host": "local", "path": "/w/acme/pr-sweeper"}}'
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'IDLE-WITH-WORK w-pr local agent=claude quiet=99m limit=60m queued=1' && pass "a trailing slash on the terminal's path is no false NO-AGENT" || fail "M1 terminal slash" "rc=$RC $OUT"
# Major 2: an answer that is not ok, or cut short, is never read as complete
printf '{"ok": false, "result": {"terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "lastOutputAt": %s}]}}' "$(min 1)" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
grep -q '^UNREAD local:.*ok is not true' <<<"$OUT" && [ "$RC" = 3 ] && pass "ok false is UNREAD, never fine" || fail "M2 ok" "rc=$RC $OUT"
printf '{"ok": true, "result": {"truncated": true, "terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "lastOutputAt": %s}]}}' "$(min 1)" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
grep -q '^UNREAD local:.*list truncated' <<<"$OUT" && [ "$RC" = 3 ] && pass "a truncated list is UNREAD, never fine" || fail "M2 truncated" "rc=$RC $OUT"
# Major 3: a lastOutputAt in the future, and one second past the limit
term local "/w/acme/pr-sweeper=claude=-5"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'QUIET-UNKNOWN w-pr local queued=1 lastOutputAt-in-the-future' && pass "a lastOutputAt in the future is QUIET-UNKNOWN" || fail "M3 future" "rc=$RC $OUT"
printf '{"ok": true, "result": {"terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "lastOutputAt": %s}]}}' "$((NOW - 3600000 - 1000))" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'IDLE-WITH-WORK w-pr local agent=claude quiet=60m limit=60m queued=1' && pass "quiet one second past 2 x the loop is flagged (compared in ms)" || fail "M3 ms" "rc=$RC $OUT"
# Major 4: on a cli_only host, every live worker with no agent terminal is NO-AGENT, queued work or not
led '{"w-c1": {"standing": true, "state": "running", "lane": "ops-sweeper", "host": "host-c", "path": "/w/acme/ops"},
      "w-c2": {"standing": false, "state": "running", "lane": "x", "host": "host-c", "path": "/w/acme/task"},
      "w-c3": {"standing": true, "state": "running", "lane": "dev-sweeper", "host": "host-c", "path": "/w/acme/dev"},
      "w-c4": {"standing": false, "state": "asleep", "lane": "y", "host": "host-c", "path": "/w/acme/zz"}}'
term host-c "/w/acme/dev=codex=500"
OUT="$(CM_CLI_ONLY_HOSTS=host-c "$W" --ledger "$L2" 2>&1)"; RC=$?
has 'NO-AGENT w-c1 host-c queued=0' && has 'NO-AGENT w-c2 host-c queued=0' && ! grep -q 'w-c3\|w-c4' <<<"$OUT" && [ "$RC" = 1 ] \
  && pass "cli_only host: a dead standing lane with no queue and a dead worker are NO-AGENT; a live idle lane and an asleep one are not" || fail "M4 cli_only" "rc=$RC $OUT"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
[ -z "$OUT" ] && [ "$RC" = 0 ] && pass "the same host not cli_only: only queued standing lanes are judged (lane-health covers the rest)" || fail "M4 not cli_only" "rc=$RC $OUT"
# Major 5: a lane blocked on the owner is held by stall.sh, never flagged here
led '{"w-pr": {"standing": true, "state": "blocked-on-owner", "lane": "pr-sweeper", "host": "local", "path": "/w/acme/pr-sweeper"}}'
term local "/w/acme/pr-sweeper=claude=500"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
[ -z "$OUT" ] && [ "$RC" = 0 ] && pass "a blocked-on-owner lane with queued work and no output is not flagged" || fail "M5 owner" "rc=$RC $OUT"
# minors: standing not a boolean, no lane name (the id stands in), a ledger lanes array
led '{"w-s": {"standing": "true", "state": "running", "lane": "pr-sweeper", "host": "local", "path": "/w/acme/pr-sweeper"}}'
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'UNREAD w-s: standing not boolean' && [ "$RC" = 3 ] && pass "a standing value that is not a boolean is UNREAD" || fail "standing string" "rc=$RC $OUT"
led '{"pr-sweeper": {"standing": true, "state": "running", "host": "local", "path": "/w/acme/pr-sweeper"}}'
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'IDLE-WITH-WORK pr-sweeper local agent=claude quiet=500m limit=60m queued=1' && pass "a standing row with no lane is judged under its id" || fail "lane fallback" "rc=$RC $OUT"
jq '.lanes = []' "$L2" > "$L2.n" && mv "$L2.n" "$L2"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'IDLE-WITH-WORK pr-sweeper local agent=claude quiet=500m limit=60m queued=1' && pass "a ledger lanes array does not abort the check" || fail "lanes array" "rc=$RC $OUT"

# round 2 of the review (#255): each case below failed before its fix
# 1. a busy sibling terminal must not hide a quiet lead (the reviewer's fixture: lead quiet 500 min, child quiet 1 min)
led '{"w-pr": {"standing": true, "state": "running", "lane": "pr-sweeper", "host": "local", "path": "/w/acme/pr-sweeper", "terminal": "term_lead"}}'
printf '{"ok": true, "result": {"terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "handle": "term_lead", "lastOutputAt": %s},
  {"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "handle": "term_child", "lastOutputAt": %s}]}}' "$(min 500)" "$(min 1)" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'IDLE-WITH-WORK w-pr local agent=claude quiet=500m limit=60m queued=1' && [ "$RC" = 1 ] && pass "a quiet lead is flagged though a sibling in its worktree is busy (the ledger handle names the lead)" || fail "sibling" "rc=$RC $OUT"
led '{"w-pr": {"standing": true, "state": "running", "lane": "pr-sweeper", "host": "local", "path": "/w/acme/pr-sweeper", "terminal": "term_gone"}}'
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'NO-AGENT w-pr local queued=1 ledger-terminal-term_gone-not-found' && [ "$RC" = 1 ] && pass "a ledger handle not on the host is NO-AGENT with the reason, never a sibling standing in" || fail "handle gone" "rc=$RC $OUT"
# 2. an empty host or an empty lane is UNREAD, never skipped
led '{"w-pr": {"standing": true, "state": "running", "lane": "pr-sweeper", "host": "", "path": "/w/acme/pr-sweeper"}}'
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'UNREAD w-pr: empty host' && [ "$RC" = 3 ] && pass "an empty host is UNREAD (exit 3)" || fail "empty host" "rc=$RC $OUT"
led '{"w-pr": {"standing": true, "state": "running", "lane": "", "host": "local", "path": "/w/acme/pr-sweeper"}}'
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'UNREAD w-pr: empty lane' && [ "$RC" = 3 ] && pass "an empty lane is UNREAD (exit 3)" || fail "empty lane" "rc=$RC $OUT"
# 3. any truncated other than null or false is truncated; one envelope, the one classified
led '{"w-pr": {"standing": true, "state": "running", "lane": "pr-sweeper", "host": "local", "path": "/w/acme/pr-sweeper"}}'
printf '{"ok": true, "result": {"truncated": "true", "terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "lastOutputAt": %s}]}}' "$(min 1)" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
grep -q '^UNREAD local:.*list truncated' <<<"$OUT" && [ "$RC" = 3 ] && pass "truncated as the string \"true\" is truncated" || fail "truncated string" "rc=$RC $OUT"
printf '{"ok": true, "result": {"terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "lastOutputAt": %s}]}}\n{"ok": true, "result": {"terminals": []}}\n' "$(min 1)" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
grep -q '^UNREAD local:.*2 JSON documents, not one' <<<"$OUT" && [ "$RC" = 3 ] && pass "two envelopes are UNREAD: the one validated is the one classified" || fail "two envelopes" "rc=$RC $OUT"
# 4. lastOutputAt 30 s in the future is inside the one-minute grace (fresh output); 90 s is QUIET-UNKNOWN
printf '{"ok": true, "result": {"terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "lastOutputAt": %s}]}}' "$((NOW + 30000))" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
[ -z "$OUT" ] && [ "$RC" = 0 ] && pass "lastOutputAt 30 s ahead is inside the grace: read as fresh output, not flagged" || fail "future 30s" "rc=$RC $OUT"
printf '{"ok": true, "result": {"terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "lastOutputAt": %s}]}}' "$((NOW + 90000))" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'QUIET-UNKNOWN w-pr local queued=1 lastOutputAt-in-the-future' && pass "lastOutputAt 90 s ahead is past the grace: QUIET-UNKNOWN" || fail "future 90s" "rc=$RC $OUT"

# round 3 of the review (#255), carried here: a garbled field is UNREAD, a handle two rows claim is UNREAD, the known limit
row() { printf '{"standing": true, "state": "running", "lane": "pr-sweeper", "host": "local", "path": "/w/acme/pr-sweeper"%s}' "$1"; }
term local "/w/acme/pr-sweeper=claude=1"
for c in 'lane:false|"lane": false|lane not a string' 'lane:blank|"lane": "  "|empty lane' \
         'terminal:array|"terminal": ["term_a"]|terminal not a string' 'terminal:number|"terminal": 5|terminal not a string' \
         'terminal:blank|"terminal": " "|empty terminal' 'host:false|"host": false|host not a string' 'host:blank|"host": " "|empty host'; do
  IFS='|' read -r name field why <<<"$c"
  led "{\"w-pr\": $(row ", $field")}"   # a repeated key: jq reads the last one, so the field overrides the row's default
  OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
  has "UNREAD w-pr: $why" && [ "$RC" = 3 ] && pass "$name is UNREAD ($why), never skipped or widened" || fail "$name" "rc=$RC $OUT"
done
led "{\"w-a\": $(row ', "terminal": "term_x"'), \"w-b\": $(row ', "terminal": "term_x"' | sed 's#/w/acme/pr-sweeper#/w/acme/other#')}"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'UNREAD w-a: terminal term_x claimed by two rows' && has 'UNREAD w-b: terminal term_x claimed by two rows' && [ "$RC" = 3 ] && pass "a handle two live rows claim is UNREAD for both" || fail "dup handle" "rc=$RC $OUT"
led '{"w-one": {"standing": false, "state": "running", "lane": "", "host": "local", "path": "/w/acme/one"}}'
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
[ -z "$OUT" ] && [ "$RC" = 0 ] && pass "a garbled field on a row this check never judges (non-standing, not cli_only) is not reported" || fail "below filter" "rc=$RC $OUT"
# the not-found suffix only when the handle is absent from the host's list
led "{\"w-pr\": $(row ', "terminal": "term_lead"')}"
printf '{"ok": true, "result": {"terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": null, "handle": "term_lead", "lastOutputAt": %s}]}}' "$(min 1)" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'NO-AGENT w-pr local queued=1' && [ "$RC" = 1 ] && pass "a ledger handle listed without an agent is a plain NO-AGENT, not not-found" || fail "listed no agent" "rc=$RC $OUT"
# known limit (documented in the script header): the ledger handle names a busy sibling, so a quiet lead reads as fine
led "{\"w-pr\": $(row ', "terminal": "term_child"')}"
printf '{"ok": true, "result": {"terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "handle": "term_lead", "lastOutputAt": %s},
  {"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "handle": "term_child", "lastOutputAt": %s}]}}' "$(min 500)" "$(min 1)" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
[ -z "$OUT" ] && [ "$RC" = 0 ] && pass "known limit pinned: a ledger handle that names a busy sibling hides the quiet lead (header says so)" || fail "known limit" "rc=$RC $OUT"

# round 1 of the review of the event wake PR
led "{\"w-pr\": $(row ', "host": "local\n"')}"
term local "/w/acme/pr-sweeper=claude=500"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'UNREAD w-pr: host not a plain name' && [ "$RC" = 3 ] && pass "a host with a newline is UNREAD, never unjudged" || fail "host newline" "rc=$RC $OUT"
led "{\"w-a\": $(row ', "terminal": "term_x"'), \"w-b\": $(row ', "terminal": "term_x", "host": "host-a"' | sed 's#/w/acme/pr-sweeper#/w/acme/other#')}"
term local "/w/acme/pr-sweeper=claude=1"; term host-a "/w/acme/other=claude=1"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
! grep -q 'claimed by two rows' <<<"$OUT" && pass "the same handle on two hosts is two terminals, not a duplicate" || fail "dup hosts" "rc=$RC $OUT"
led "{\"w-a\": $(row ', "terminal": "term_x"'), \"w-b\": $(row ', "terminal": "term_x", "state": "asleep"' | sed 's#/w/acme/pr-sweeper#/w/acme/other#')}"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
! grep -q 'claimed by two rows' <<<"$OUT" && pass "an asleep row does not make a live row's handle a duplicate" || fail "dup live" "rc=$RC $OUT"
led "{\"w-pr\": $(row ', "terminal": "term_lead"')}"
printf '{"ok": true, "result": {"terminals": [{"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": null, "handle": "term_lead", "lastOutputAt": %s},
  {"worktreePath": "/w/acme/pr-sweeper", "agentIdentity": "claude", "handle": "term_child", "lastOutputAt": %s}]}}' "$(min 1)" "$(min 1)" > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'NO-AGENT w-pr local queued=1' && [ "$RC" = 1 ] && pass "a listed ledger handle with no agent, beside a live sibling, is a plain NO-AGENT" || fail "listed beside sibling" "rc=$RC $OUT"
printf '{"ok": true, "result": {"terminals": []}}' > "$FX/term-local.json"
OUT="$("$W" --ledger "$L2" 2>&1)"; RC=$?
has 'NO-AGENT w-pr local queued=1 ledger-terminal-term_lead-not-found' && pass "a missing handle on a host with no agent terminals says not-found" || fail "missing no agents" "rc=$RC $OUT"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
