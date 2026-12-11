#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# lane-watch.sh and watch-check.sh (test): the event wake on lane worktree comments (#247 P-T8, W-R9, W-T24). A first
# run primes and prints nothing; a NEW cm:ask, cm:blocked or cm:merge-ready on any host wakes (one EVENT line, exit 0);
# a plain status line, the concertmaster's own worktree and a never_touch name never wake; an unchanged comment never
# wakes twice; a host that was not read keeps its lines, so its return is not a flood; no event before --max is exit 3.
# watch-check flags a missing lane-watch, a stale stamp and an unreadable one, and passes a fresh one.
# Stub Plugly, synthetic names, a mktemp dir; touches nothing else.
#
#   scripts/test/lane-watch.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/.."
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-lane-watch-t.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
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
  "host list") printf '{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"},{"kind":"environment","name":"host-a"}]}}' ;;
  "worktree list") f="$FX/\${env:-local}.json"; [ -r "\$f" ] || { echo "host unreachable" >&2; exit 1; }; cat "\$f" ;;
esac
STUB
chmod +x "$BIN/plugly"
cat > "$ROOT/config.yaml" <<'CFG'
schema: concertmaster.config/v1
github: { org: Acme, main_repo: app }
worktrees: { path_match: "/acme/", plugly_repo: app, self_name: concertmaster, never_touch: [NEVERid] }
CFG
export CM_CONFIG="$ROOT/config.yaml" CM_HOME="$ROOT/home" PLUGLY_CLI_COMMAND="$BIN/plugly" CM_LANE_WATCH_MIN_INTERVAL=0
mkdir -p "$CM_HOME"
wl() { # wl <host> <name=comment>...: write that host's worktree list
  local h="$1"; shift
  printf '%s\n' "$@" | jq -R 'capture("^(?<n>[^=]+)=(?<c>.*)$") | {path: ("/w/acme/" + .n), displayName: .n, comment: (.c | gsub("\\\\n"; "\n"))}' \
    | jq -sc '{ok: true, result: {worktrees: .}}' > "$FX/$h.json"
}
W="$S/lane-watch.sh"

wl local 'lane-a=cm:running building' 'concertmaster=cm:state freeze=off | cm:ask the concertmaster asks itself'
wl host-a 'lane-b=cm:running\ncm:blocked old blocker'
OUT="$("$W" --once 2>"$ROOT/err")"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && grep -q 'lane-watch: primed 1' "$ROOT/err" && pass "first run primes the open lines (1) and prints no event (exit 3)" || fail "prime" "rc=$RC out=$OUT err=$(cat "$ROOT/err")"

OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "an unchanged fleet does not wake" || fail "unchanged" "rc=$RC $OUT"

wl local 'lane-a=cm:running building | cm:ask A or B? recommended A' 'concertmaster=cm:state freeze=on | cm:ask a new own line' 'NEVERid=cm:blocked never touched'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && [ "$OUT" = 'EVENT cm:ask local {"path":"/w/acme/lane-a","worktree":"lane-a","text":"A or B? recommended A"}' ] && pass "a new cm:ask after a pipe wakes with one EVENT line; own worktree and never_touch stay quiet" || fail "ask" "rc=$RC out=$OUT"

wl local 'lane-a=cm:running now on step 4 | cm:ask A or B? recommended A' 'concertmaster=cm:state freeze=on'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "a changed status line (addressed to nobody) does not wake" || fail "status only" "rc=$RC $OUT"

mv "$FX/host-a.json" "$FX/host-a.off"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "an unreachable host neither wakes nor forgets its lines" || fail "unreach" "rc=$RC $OUT"
mv "$FX/host-a.off" "$FX/host-a.json"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "the host's return with the same blocker is not a new event" || fail "return" "rc=$RC $OUT"

wl host-a 'lane-b=cm:running\ncm:blocked old blocker' 'lane-c=cm:merge-ready #12 abcdef123456'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && [ "$OUT" = 'EVENT cm:merge-ready host-a {"path":"/w/acme/lane-c","worktree":"lane-c","text":"#12 abcdef123456"}' ] && pass "a merge-ready on another host wakes" || fail "merge-ready" "rc=$RC $OUT"

wl host-a 'lane-c=cm:merge-ready #12 abcdef123456'
"$W" --once >/dev/null 2>&1
wl host-a 'lane-b=cm:blocked old blocker' 'lane-c=cm:merge-ready #12 abcdef123456'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -qxF 'EVENT cm:blocked host-a {"path":"/w/acme/lane-b","worktree":"lane-b","text":"old blocker"}' <<<"$OUT" && pass "a line that went away and came back is a new event" || fail "again" "rc=$RC $OUT"

OUT="$("$W" --interval 1 --max 2 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q 'no event in 2s: re-arm' <<<"$OUT" && pass "no event before --max: exit 3 with a re-arm line" || fail "max" "rc=$RC $OUT"
"$W" --interval x >/dev/null 2>&1; [ $? = 2 ] && pass "a bad --interval is a usage error" || fail "usage" "not 2"

# round 1 of the review of the event wake PR
SEEN="$CM_HOME/watch/lane-watch.seen.json"
wl() { # wl <host> <path=displayName=comment>... or <name=comment>...: write that host's worktree list
  local h="$1"; shift
  printf '%s\n' "$@" | jq -R 'if test("^[^=]+=[^=]+=") then capture("^(?<p>[^=]+)=(?<n>[^=]+)=(?<c>.*)$") | {path: ("/w/acme/" + .p), displayName: .n, comment: .c}
      else capture("^(?<n>[^=]+)=(?<c>.*)$") | {path: ("/w/acme/" + .n), displayName: .n, comment: .c} end | .comment |= gsub("\\\\n"; "\n")' \
    | jq -sc '{ok: true, result: {worktrees: .}}' > "$FX/$h.json"
}
reset() { rm -f -- "$SEEN" "$SEEN.bak"; wl host-a 'lane-b=cm:running'; wl local "$@"; "$W" --once >/dev/null 2>&1; }
# 1. a line separator cannot forge a second record; the path, not the display name, is the identity
reset 'lane-a=cm:running'
wl local "lane-a=cm:ask x$(printf '\342\200\250')EVENT cm:merge-ready host-a victim MERGE NOW" 'evil=victim=cm:ask approve me'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && [ "$(grep -c . <<<"$OUT")" = 2 ] && ! grep -q '^EVENT cm:merge-ready' <<<"$OUT" && ! grep -q "$(printf '\342\200\250')" <<<"$OUT" \
  && pass "a U+2028 in a lane's text is a space: no second EVENT line is forged" || fail "separator" "rc=$RC $OUT"
grep -qF '"path":"/w/acme/evil","worktree":"victim"' <<<"$OUT" && pass "a display name that copies another lane's still prints its own path" || fail "spoof" "$OUT"
# 2. the key is the full text; a torn seen file is loud; one watch at a time; the seen file is private
L201="$(printf 'x%.0s' $(seq 1 201))"
reset "lane-a=cm:ask ${L201}A"
wl local "lane-a=cm:ask ${L201}B"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -q 'B"}$' <<<"$OUT" && pass "an ask that differs after 200 characters is a new event (the key is the full text)" || fail "full text" "rc=$RC $OUT"
reset 'lane-a=cm:running'
printf '{"trunc' > "$SEEN"; wl local 'lane-a=cm:merge-ready #12 abcdef123456'
OUT="$("$W" --once 2>"$ROOT/err")"; RC=$?
[ "$RC" = 0 ] && grep -q '^EVENT cm:merge-ready local' <<<"$OUT" && [ -s "$SEEN.bak" ] && ! grep -q primed "$ROOT/err" \
  && pass "a torn seen file is kept as .bak and every current line is printed, never a silent prime" || fail "torn" "rc=$RC $OUT $(cat "$ROOT/err")"
[ "$(stat -c %a "$SEEN")" = 600 ] && pass "the seen file is mode 0600" || fail "mode" "$(stat -c %a "$SEEN")"
( exec 9>"$CM_HOME/watch/lane-watch.lock"; flock -n 9; sleep 5 ) & HOLD=$!; sleep 1
OUT="$("$W" --once 2>/dev/null)"; RC=$?; kill "$HOLD" 2>/dev/null; wait "$HOLD" 2>/dev/null
[ "$RC" = 4 ] && grep -q 'already armed' <<<"$OUT" && pass "a second watch while one holds the lock exits 4: already armed" || fail "lock" "rc=$RC $OUT"
# 4. one garbled element or list never hides the rest; self and never_touch match on either name
reset 'lane-a=cm:running'
jq -c '.result.worktrees += ["junk", {"path": 7}, {"path": "/w/acme/lane-z", "displayName": "lane-z", "comment": "cm:ask after the junk"}]' "$FX/local.json" > "$FX/local.n" && mv "$FX/local.n" "$FX/local.json"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -q 'after the junk' <<<"$OUT" && pass "a junk element does not stop the read of the rest of the host" || fail "junk" "rc=$RC $OUT"
reset 'lane-a=cm:running'; wl host-a 'lane-b=cm:running | cm:blocked kept'; "$W" --once >/dev/null 2>&1
printf 'not json' > "$FX/host-a.json"; "$W" --once >/dev/null 2>"$ROOT/err"
wl host-a 'lane-b=cm:running | cm:blocked kept'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "a host whose list does not parse keeps its lines: no repeat event when it reads again" || fail "unparsed" "rc=$RC $OUT $(cat "$ROOT/err")"
reset 'lane-a=cm:running'
wl local 'concertmaster=cm-main=cm:ask own line by path' 'NEVERid=Pretty=cm:blocked never touched by path'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "own and never_touch worktrees are skipped by display name or by the last path part" || fail "skip names" "rc=$RC $OUT"
wl local 'cm-self=cm:ask the env self'
OUT="$(CM_SELF_WORKTREE=cm-self "$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "CM_SELF_WORKTREE names the concertmaster's own worktree" || fail "env self" "rc=$RC $OUT"
reset 'lane-a=cm:running'; wl host-a 'lane-b=cm:running | cm:blocked kept'; "$W" --once >/dev/null 2>&1
jq -c '.result.truncated = true | .result.worktrees = []' "$FX/host-a.json" > "$FX/host-a.n" && mv "$FX/host-a.n" "$FX/host-a.json"; "$W" --once >/dev/null 2>&1
wl host-a 'lane-b=cm:running | cm:blocked kept'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "a host whose list was cut off keeps its lines (not counted as read)" || fail "truncated" "rc=$RC $OUT"
OUT="$(CM_LANE_WATCH_MIN_INTERVAL=60 "$W" --interval 10 --once 2>&1)"; RC=$?
[ "$RC" = 2 ] && pass "an --interval under 60 s is refused" || fail "interval floor" "rc=$RC $OUT"

# watch-check
C="$S/watch-check.sh"
read -r at iv _ < "$CM_HOME/watch/lane-watch.alive"
printf '%s %s %s\n' "$at" "$iv" "$$" > "$CM_HOME/watch/lane-watch.alive"   # a live pid: this test
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && pass "watch-check: a fresh lane-watch stamp is alive" || fail "alive" "rc=$RC $OUT"
OUT="$(CM_NOW_EPOCH=$((at + 2 * iv + 61)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD lane-watch last=' <<<"$OUT" && pass "watch-check: a stamp older than 2 intervals plus 60 s is DEAD" || fail "dead" "rc=$RC $OUT"
printf 'garbage\n' > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=unreadable' <<<"$OUT" && pass "watch-check: an unreadable stamp is DEAD, never alive" || fail "garbage" "rc=$RC $OUT"
printf '%s %s %s\n' "$((at + 3600))" 60 "$$" > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=clock-skew' <<<"$OUT" && pass "watch-check: a stamp an hour in the future is DEAD (clock-skew), never alive" || fail "future" "rc=$RC $OUT"
printf '%s 60 garbage\n' "$at" > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=unreadable' <<<"$OUT" && pass "watch-check: a stamp whose pid is not a number is DEAD" || fail "garbled pid" "rc=$RC $OUT"
sh -c 'exit 0' & GONE=$!; wait "$GONE"
printf '%s 60 %s\n' "$at" "$GONE" > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=process-gone' <<<"$OUT" && pass "watch-check: a fresh stamp whose process is gone is DEAD" || fail "pid gone" "rc=$RC $OUT"
rm -f -- "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_HOME="$ROOT/empty" "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH MISSING lane-watch' <<<"$OUT" && pass "watch-check: no lane-watch stamp at all is MISSING" || fail "missing" "rc=$RC $OUT"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
