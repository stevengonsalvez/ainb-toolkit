#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# lane-watch.sh and watch-check.sh (test): the event wake on lane worktree comments (#247 P-T8, W-R9, W-T24). A run with
# no usable seen file prints every open line, then records them; a NEW cm:ask, cm:blocked or cm:merge-ready on any host
# wakes (one EVENT line, exit 0); a plain status line, the concertmaster's own worktree and a never_touch name never
# wake; an unchanged comment never wakes twice; a host that was not read keeps its lines, so its return is not a flood;
# a failed print commits nothing; one watch at a time, even when six start at once on a stale lock or two meet in the
# break window; a crashed breaker's link is recovered; the script is found past interpreter options and NUL-split (a
# newline inside an argument is no second argument); with no /proc entry ps is read, and a pid neither shows is never
# taken over; no event before --max is exit 3. watch-check flags a missing lane-watch, a stale stamp, an unreadable one,
# a pid that is not a watch (matched on its script argument) and one it cannot judge, and passes a fresh one.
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
[ -z "\${CM_T_CALLS:-}" ] || echo "\$1 \$2" >> "\$CM_T_CALLS"
[ -z "\${CM_T_SLOW:-}" ] || sleep "\$CM_T_SLOW"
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
[ "$RC" = 0 ] && [ "$OUT" = 'EVENT cm:blocked host-a {"path":"/w/acme/lane-b","worktree":"lane-b","text":"old blocker","cut":false}' ] \
  && pass "a first run (no seen file) prints every open line, never a silent prime" || fail "first run" "rc=$RC out=$OUT err=$(cat "$ROOT/err")"

OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "an unchanged fleet does not wake" || fail "unchanged" "rc=$RC $OUT"

wl local 'lane-a=cm:running building | cm:ask A or B? recommended A' 'concertmaster=cm:state freeze=on | cm:ask a new own line' 'NEVERid=cm:blocked never touched'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && [ "$OUT" = 'EVENT cm:ask local {"path":"/w/acme/lane-a","worktree":"lane-a","text":"A or B? recommended A","cut":false}' ] && pass "a new cm:ask after a pipe wakes with one EVENT line; own worktree and never_touch stay quiet" || fail "ask" "rc=$RC out=$OUT"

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
[ "$RC" = 0 ] && [ "$OUT" = 'EVENT cm:merge-ready host-a {"path":"/w/acme/lane-c","worktree":"lane-c","text":"#12 abcdef123456","cut":false}' ] && pass "a merge-ready on another host wakes" || fail "merge-ready" "rc=$RC $OUT"

wl host-a 'lane-c=cm:merge-ready #12 abcdef123456'
"$W" --once >/dev/null 2>&1
wl host-a 'lane-b=cm:blocked old blocker' 'lane-c=cm:merge-ready #12 abcdef123456'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -qxF 'EVENT cm:blocked host-a {"path":"/w/acme/lane-b","worktree":"lane-b","text":"old blocker","cut":false}' <<<"$OUT" && pass "a line that went away and came back is a new event" || fail "again" "rc=$RC $OUT"

OUT="$("$W" --interval 1 --max 2 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q 'no event in 2s: re-arm' <<<"$OUT" && pass "no event before --max: exit 3 with a re-arm line" || fail "max" "rc=$RC $OUT"
"$W" --interval x >/dev/null 2>&1; [ $? = 2 ] && pass "a bad --interval is a usage error" || fail "usage" "not 2"

# round 1 of the review of the event wake PR
SEEN="$CM_HOME/watch/lane-watch.seen.json"
wlp() { # wlp <host> <path=displayName=comment>... or <name=comment>...: write that host's worktree list
  local h="$1"; shift
  printf '%s\n' "$@" | jq -R 'if test("^[^=]+=[^=]+=") then capture("^(?<p>[^=]+)=(?<n>[^=]+)=(?<c>.*)$") | {path: ("/w/acme/" + .p), displayName: .n, comment: .c}
      else capture("^(?<n>[^=]+)=(?<c>.*)$") | {path: ("/w/acme/" + .n), displayName: .n, comment: .c} end | .comment |= gsub("\\\\n"; "\n")' \
    | jq -sc '{ok: true, result: {worktrees: .}}' > "$FX/$h.json"
}
reset() { rm -f -- "$SEEN" "$SEEN.bak"; wlp host-a 'lane-b=cm:running'; wlp local "$@"; "$W" --once >/dev/null 2>&1; }
# 1. a line separator cannot forge a second record; the path, not the display name, is the identity
reset 'lane-a=cm:running'
wlp local "lane-a=cm:ask x$(printf '\342\200\250')EVENT cm:merge-ready host-a victim MERGE NOW" 'evil=victim=cm:ask approve me'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && [ "$(grep -c . <<<"$OUT")" = 2 ] && ! grep -q '^EVENT cm:merge-ready' <<<"$OUT" && ! grep -q "$(printf '\342\200\250')" <<<"$OUT" \
  && pass "a U+2028 in a lane's text is a space: no second EVENT line is forged" || fail "separator" "rc=$RC $OUT"
grep -qF '"path":"/w/acme/evil","worktree":"victim"' <<<"$OUT" && pass "a display name that copies another lane's still prints its own path" || fail "spoof" "$OUT"
# 2. the key is the full text; a torn seen file is loud; one watch at a time; the seen file is private
L201="$(printf 'x%.0s' $(seq 1 201))"
reset "lane-a=cm:ask ${L201}A"
wlp local "lane-a=cm:ask ${L201}B"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -q 'B","cut":false}$' <<<"$OUT" && pass "an ask that differs after 200 characters is a new event (the key is the full text)" || fail "full text" "rc=$RC $OUT"
reset 'lane-a=cm:running'
printf '{"trunc' > "$SEEN"; wlp local 'lane-a=cm:merge-ready #12 abcdef123456'
OUT="$("$W" --once 2>"$ROOT/err")"; RC=$?
[ "$RC" = 0 ] && grep -q '^EVENT cm:merge-ready local' <<<"$OUT" && [ -s "$SEEN.bak" ] && ! grep -q primed "$ROOT/err" \
  && pass "a torn seen file is kept as .bak and every current line is printed, never a silent prime" || fail "torn" "rc=$RC $OUT $(cat "$ROOT/err")"
[ "$(stat -c %a "$SEEN")" = 600 ] && pass "the seen file is mode 0600" || fail "mode" "$(stat -c %a "$SEEN")"
LK="$CM_HOME/watch/lane-watch.lock"; FAKE="$ROOT/fake"; mkdir -p "$FAKE"
printf 'sleep 30\n' > "$FAKE/lane-watch.sh"; bash "$FAKE/lane-watch.sh" & LIVE=$!   # argv[1] is a lane-watch.sh: a live watch
ln -sfn "$LIVE" "$LK"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 4 ] && grep -q "already armed (pid $LIVE" <<<"$OUT" && [ "$(readlink "$LK")" = "$LIVE" ] \
  && pass "a second watch while a live one holds the lock exits 4, names the pid and leaves the lock" || fail "lock" "rc=$RC $OUT"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" != 4 ] && [ ! -L "$LK" ] && pass "a lock whose process is gone is stale: taken over, and released on exit" || fail "stale lock" "rc=$RC $OUT"
sleep 30 & OTHER=$!; ln -sfn "$OTHER" "$LK"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" != 4 ] && pass "a lock held by a live process that is not a lane-watch (a reused pid) is stale" || fail "reused pid lock" "rc=$RC $OUT"
bash -c 'sleep 30; :' lane-watch.sh & NAMED=$!; ln -sfn "$NAMED" "$LK"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" != 4 ] && pass "a live process whose command line only mentions lane-watch.sh (not as its script) is not a watch" || fail "mention" "rc=$RC $OUT"
kill "$NAMED" 2>/dev/null; wait "$NAMED" 2>/dev/null
for f in "$LK" "$LK.break"; do for kind in file dir; do
  rm -rf -- "${f:?}"; if [ "$kind" = file ]; then : > "$f"; else mkdir "$f"; fi
  OUT="$("$W" --once 2>&1)"; RC=$?
  [ "$RC" = 1 ] && grep -q "$(basename "$f") is not a symlink" <<<"$OUT" && [ -e "$f" ] && pass "a ${f##*/} path that is a plain $kind is refused and left for a person" || fail "${f##*/} $kind" "rc=$RC $OUT"
  rm -rf -- "${f:?}"
done; done
ln -sfn 999999 "$LK"; : > "$ROOT/race.rc"
for n in 1 2 3 4 5 6; do ( "$W" --interval 1 --max 3 >/dev/null 2>&1; echo "$?" >> "$ROOT/race.rc" ) & done; wait
[ "$(grep -cvx 4 "$ROOT/race.rc")" = 1 ] && [ "$(grep -cx 4 "$ROOT/race.rc")" = 5 ] && [ ! -L "$LK" ] \
  && pass "six watches started at once on a stale lock: exactly one runs, five exit 4 (link creation is exclusive)" || fail "race" "$(tr '\n' ' ' < "$ROOT/race.rc")"
# two starters that both read the stale pid and then meet in the break window: still exactly one watch
ln -sfn 999999 "$LK"; : > "$ROOT/race2.rc"
for n in 1 2; do ( CM_LANE_WATCH_TEST_PAUSE=1 "$W" --interval 1 --max 3 >/dev/null 2>&1; echo "$?" >> "$ROOT/race2.rc" ) & done; wait
[ "$(grep -cvx 4 "$ROOT/race2.rc")" = 1 ] && [ "$(grep -cx 4 "$ROOT/race2.rc")" = 1 ] && [ ! -L "$LK" ] && [ ! -L "$LK.break" ] \
  && pass "two starters in the break window of one stale lock: one runs, one exits 4" || fail "break race" "$(tr '\n' ' ' < "$ROOT/race2.rc")"
# a breaker that crashed inside the break left its link: the next start renames it away and takes the lock
ln -sfn 999999 "$LK"; ln -sfn 999998 "$LK.break"
OUT="$("$W" --once 2>&1)"; RC=$?
[ "$RC" != 4 ] && [ "$RC" != 1 ] && [ ! -L "$LK" ] && [ -z "$(find "$CM_HOME/watch" -maxdepth 1 -name 'lane-watch.lock.break*')" ] \
  && pass "a crashed breaker's link is recovered: the lock is taken and nothing is left" || fail "crashed breaker" "rc=$RC $OUT $(ls "$CM_HOME/watch")"
# a dead breaker's link that a live breaker replaces while this starter is about to rename it is put back, never removed
# (a start that sees the live link first exits 4 the same way)
ln -sfn 999999 "$LK"; ln -sfn 999998 "$LK.break"; bash "$FAKE/lane-watch.sh" & LB=$!
CM_LANE_WATCH_TEST_PAUSE=3 "$W" --once > "$ROOT/putback.out" 2>/dev/null & PB=$!
sleep 4.5; ln -sfn "$LB" "$LK.break"; wait "$PB"; RC=$?
[ "$RC" = 4 ] && [ "$(readlink "$LK.break")" = "$LB" ] && [ "$(readlink "$LK")" = 999999 ] && grep -q "pid $LB is taking" "$ROOT/putback.out" \
  && pass "a live breaker's link renamed in a race is put back: the starter exits 4 and the lock is left" || fail "put back" "rc=$RC $(cat "$ROOT/putback.out") brk=$(readlink "$LK.break") lock=$(readlink "$LK")"
kill "$LB" 2>/dev/null; wait "$LB" 2>/dev/null; rm -f -- "$LK" "$LK.break"
# the script argument: past interpreter options; NUL-split, so a newline inside argv[0] is not an argument
bash -x "$FAKE/lane-watch.sh" 2>/dev/null & XOPT=$!; ln -sfn "$XOPT" "$LK"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 4 ] && grep -q "already armed (pid $XOPT" <<<"$OUT" && pass "a watch run as bash -x .../lane-watch.sh is still a watch" || fail "bash -x" "rc=$RC $OUT"
kill "$XOPT" 2>/dev/null; wait "$XOPT" 2>/dev/null
bash -c 'exec -a "$0" sleep 30' "$(printf 'x\n%s' "$FAKE/lane-watch.sh")" & NL=$!; sleep 0.3; ln -sfn "$NL" "$LK"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" != 4 ] && [ "$RC" != 1 ] && pass "a newline inside argv[0] does not forge a lane-watch.sh argument" || fail "argv newline" "rc=$RC $OUT"
kill "$NL" 2>/dev/null; wait "$NL" 2>/dev/null; rm -f -- "$LK"
# no /proc entry: the command line comes from ps; a live pid neither shows is never taken over (exit 1, lock kept)
PSB="$ROOT/psbin"; mkdir -p "$PSB"; printf '#!/usr/bin/env bash\n[ -s "%s" ] || exit 1\ncat "%s"\n' "$ROOT/ps.out" "$ROOT/ps.out" > "$PSB/ps"; chmod +x "$PSB/ps"
sleep 30 & PSL=$!; ln -sfn "$PSL" "$LK"; printf 'bash %s\n' "$FAKE/lane-watch.sh" > "$ROOT/ps.out"
OUT="$(CM_PROC="$ROOT/noproc" PATH="$PSB:$PATH" "$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 4 ] && grep -q "already armed (pid $PSL" <<<"$OUT" && pass "with no /proc entry, a ps line naming lane-watch.sh is a watch" || fail "ps watch" "rc=$RC $OUT"
: > "$ROOT/ps.out"
OUT="$(CM_PROC="$ROOT/noproc" PATH="$PSB:$PATH" "$W" --once 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'cannot be judged' <<<"$OUT" && [ "$(readlink "$LK")" = "$PSL" ] && pass "a live pid with no /proc entry and no ps line is never taken over: exit 1, lock kept" || fail "unjudgeable" "rc=$RC $OUT"
ln -sfn 999999 "$LK"
OUT="$(CM_PROC="$ROOT/noproc" PATH="$PSB:$PATH" "$W" --once 2>&1)"; RC=$?
[ "$RC" != 4 ] && [ "$RC" != 1 ] && [ ! -L "$LK" ] && pass "a dead pid with no /proc entry and no ps line is stale" || fail "no proc dead" "rc=$RC $OUT"
# a lock that cannot be created for another reason (no permission) is exit 1, never already armed
chmod 500 "$CM_HOME/watch"
OUT="$("$W" --once 2>&1)"; RC=$?; chmod 700 "$CM_HOME/watch"
[ "$RC" = 1 ] && grep -q 'cannot create .*lane-watch.lock' <<<"$OUT" && ! grep -q 'already armed' <<<"$OUT" && pass "a lock that cannot be created (permission) is exit 1 with the reason" || fail "ln eacces" "rc=$RC $OUT"
# the watch dir and the stamp are never followed through a symlink
mv "$CM_HOME/watch" "$CM_HOME/watch.real"; ln -s "$CM_HOME/watch.real" "$CM_HOME/watch"
OUT="$("$W" --once 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'is not a directory' <<<"$OUT" && pass "a watch dir that is a symlink is refused" || fail "dir link" "rc=$RC $OUT"
rm -f -- "$CM_HOME/watch"; mv "$CM_HOME/watch.real" "$CM_HOME/watch"
ln -sfn "$ROOT/target" "$CM_HOME/watch/lane-watch.alive"; "$W" --once >/dev/null 2>&1
[ ! -L "$CM_HOME/watch/lane-watch.alive" ] && [ -s "$CM_HOME/watch/lane-watch.alive" ] && [ ! -e "$ROOT/target" ] && [ -z "$(find "$CM_HOME/watch" -name '.lane-watch.alive.*')" ] \
  && pass "a stamp name that is a symlink is replaced, never followed" || fail "stamp link" "$(ls -la "$CM_HOME/watch")"
# a starter that finds a stale lock while a live watch holds the break lock leaves both alone
bash "$FAKE/lane-watch.sh" & BREAKER=$!; ln -sfn 999999 "$LK"; ln -sfn "$BREAKER" "$LK.break"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 4 ] && grep -q "pid $BREAKER is taking" <<<"$OUT" && [ "$(readlink "$LK")" = 999999 ] && [ "$(readlink "$LK.break")" = "$BREAKER" ] \
  && pass "a stale lock another watch is breaking is left to it (exit 4)" || fail "break held" "rc=$RC $OUT"
kill "$BREAKER" 2>/dev/null; wait "$BREAKER" 2>/dev/null; rm -f -- "$LK" "$LK.break"
# a lock that turns live between the stale read and the break is re-read under the break lock and never removed
ln -sfn 999999 "$LK"; bash "$FAKE/lane-watch.sh" & NEWER=$!
CM_LANE_WATCH_TEST_PAUSE=2 "$W" --once > "$ROOT/slowbreak.out" 2>/dev/null & SLOWB=$!
sleep 1; ln -sfn "$NEWER" "$LK"; wait "$SLOWB"; RC=$?
[ "$RC" = 4 ] && [ "$(readlink "$LK")" = "$NEWER" ] && grep -q "pid $NEWER" "$ROOT/slowbreak.out" \
  && pass "a lock taken by a live watch after the stale read is not broken" || fail "re-read" "rc=$RC $(cat "$ROOT/slowbreak.out") lock=$(readlink "$LK")"
kill "$NEWER" 2>/dev/null; wait "$NEWER" 2>/dev/null; rm -f -- "$LK"
[ -z "$(find "$CM_HOME/watch" -maxdepth 1 -name 'lane-watch.lock.*' 2>/dev/null)" ] && pass "no lock attempt leaves a break link behind" || fail "leftovers" "$(ls "$CM_HOME/watch")"
"$W" --interval 1 --max 30 > "$ROOT/loop.out" 2>&1 & LOOP=$!
for _ in $(seq 1 50); do [ "$(readlink "$LK" 2>/dev/null)" = "$LOOP" ] && break; sleep 0.2; done
ln -sfn "$OTHER" "$LK"; wait "$LOOP"; RC=$?
[ "$RC" = 4 ] && grep -q 'lock was taken by another watch' "$ROOT/loop.out" && [ "$(readlink "$LK")" = "$OTHER" ] \
  && pass "a watch whose lock another took stops at its next pass and leaves that lock alone" || fail "lost lock" "rc=$RC $(cat "$ROOT/loop.out")"
rm -f -- "$LK"
# 3. a failed print commits nothing, even with no usable seen file; files are private under any umask; the deadline and
# the stamp hold around a slow read or an overlong sleep
rm -rf -- "${CM_HOME:?}/watch"; wlp local 'lane-a=cm:ask first-run line'
(umask 022; "$W" --once >/dev/full 2>/dev/null); RC=$?
[ "$RC" = 1 ] && [ ! -e "$SEEN" ] && pass "a first run whose print fails exits 1 and writes no seen file (the line is printed next time)" || fail "first full" "rc=$RC $(ls "$CM_HOME/watch")"
[ "$(stat -c %a "$CM_HOME/watch")" = 700 ] && [ "$(stat -c %a "$CM_HOME/watch/lane-watch.alive")" = 600 ] \
  && pass "under umask 022 the watch dir is 0700 and its stamp 0600" || fail "umask" "$(stat -c '%a %n' "$CM_HOME/watch" "$CM_HOME/watch"/*)"
printf '{"torn' > "$SEEN"
"$W" --once >/dev/full 2>/dev/null; RC=$?
[ "$RC" = 1 ] && [ "$(cat "$SEEN")" = '{"torn' ] && [ ! -e "$SEEN.bak" ] \
  && pass "a torn seen file whose print fails stays where it is (no .bak before the print)" || fail "torn full" "rc=$RC $(ls "$CM_HOME/watch")"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -q 'first-run line' <<<"$OUT" && [ -s "$SEEN.bak" ] && pass "the next run prints the line and only then keeps the torn file as .bak" || fail "torn next" "rc=$RC $OUT"
T0="$(date +%s)"; CM_T_SLOW=2 "$W" --once >/dev/null 2>&1
read -r at _ < "$CM_HOME/watch/lane-watch.alive"
[ "$at" -ge $((T0 + 2)) ] && pass "the stamp is written again after a slow read (not only before it)" || fail "post stamp" "at=$at t0=$T0"
SLOWB="$ROOT/slowbin"; mkdir -p "$SLOWB"; printf '#!/usr/bin/env bash
exec /bin/sleep 3
' > "$SLOWB/sleep"; chmod +x "$SLOWB/sleep"
: > "$ROOT/calls"; OUT="$(PATH="$SLOWB:$PATH" CM_T_CALLS="$ROOT/calls" "$W" --interval 1 --max 2 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ "$(grep -c "^host list" "$ROOT/calls")" = 1 ] \
  && pass "a sleep that overruns --max ends the watch before another read" || fail "pre-read deadline" "rc=$RC passes=$(grep -c "^host list" "$ROOT/calls")"
# 4. one garbled element or list never hides the rest; self and never_touch match on either name
reset 'lane-a=cm:running'
jq -c '.result.worktrees += ["junk", {"path": 7}, {"path": "/w/acme/lane-z", "displayName": "lane-z", "comment": "cm:ask after the junk"}]' "$FX/local.json" > "$FX/local.n" && mv "$FX/local.n" "$FX/local.json"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -q 'after the junk' <<<"$OUT" && pass "a junk element does not stop the read of the rest of the host" || fail "junk" "rc=$RC $OUT"
reset 'lane-a=cm:running'; wlp host-a 'lane-b=cm:running | cm:blocked kept'; "$W" --once >/dev/null 2>&1
printf 'not json' > "$FX/host-a.json"; "$W" --once >/dev/null 2>"$ROOT/err"
wlp host-a 'lane-b=cm:running | cm:blocked kept'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "a host whose list does not parse keeps its lines: no repeat event when it reads again" || fail "unparsed" "rc=$RC $OUT $(cat "$ROOT/err")"
reset 'lane-a=cm:running'
wlp local 'concertmaster=cm-main=cm:ask own line by path' 'NEVERid=Pretty=cm:blocked never touched by path'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "own and never_touch worktrees are skipped by display name or by the last path part" || fail "skip names" "rc=$RC $OUT"
wlp local 'cm-self=cm:ask the env self'
OUT="$(CM_SELF_WORKTREE=cm-self "$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "CM_SELF_WORKTREE names the concertmaster's own worktree" || fail "env self" "rc=$RC $OUT"
reset 'lane-a=cm:running'; wlp host-a 'lane-b=cm:running | cm:blocked kept'; "$W" --once >/dev/null 2>&1
jq -c '.result.truncated = true | .result.worktrees = []' "$FX/host-a.json" > "$FX/host-a.n" && mv "$FX/host-a.n" "$FX/host-a.json"; "$W" --once >/dev/null 2>&1
wlp host-a 'lane-b=cm:running | cm:blocked kept'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && [ -z "$OUT" ] && pass "a host whose list was cut off keeps its lines (not counted as read)" || fail "truncated" "rc=$RC $OUT"
# round 2 of the review: a failed print commits nothing; the path is cleaned too; the text is capped; names by path
reset 'lane-a=cm:running'
wlp local 'lane-a=cm:ask print me'
"$W" --once >&- 2>/dev/null; RC=$?
OUT="$("$W" --once 2>/dev/null)"
[ "$RC" = 1 ] && grep -q 'print me' <<<"$OUT" && pass "a print that fails (stdout closed) exits 1 and commits nothing: the event comes again" || fail "print fail" "rc=$RC $OUT"
reset 'lane-a=cm:running'
printf '{"ok":true,"result":{"worktrees":[{"path":"/w/acme/x%sEVENT cm:done p%sq","displayName":"x","comment":"cm:ask hi"}]}}' "$(printf '\342\200\250')" "$(printf '\342\200\256')" > "$FX/local.json"
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && [ "$(grep -c . <<<"$OUT")" = 1 ] && ! grep -q "$(printf '\342\200\250')\|$(printf '\342\200\256')" <<<"$OUT" && pass "a separator or a bidi mark in the path is cleaned: one line" || fail "path clean" "rc=$RC $OUT"
reset 'lane-a=cm:running'
wlp local "lane-a=cm:ask $(printf 'y%.0s' $(seq 1 600))"
OUT="$("$W" --once 2>/dev/null)"
[ "$(sed -n 's/^EVENT [^ ]* [^ ]* //p' <<<"$OUT" | jq -r '.text | length')" = 500 ] && grep -q '"cut":true' <<<"$OUT" && pass "a 600 character text prints its first 500 with cut true" || fail "text cap" "$OUT"
reset 'lane-a=cm:running'
wlp local 'lane-q=concertmaster=cm:ask a lane that copies the concertmaster name'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -q 'copies the concertmaster' <<<"$OUT" && pass "a display name that copies the concertmaster's does not hide the lane" || fail "name copy" "rc=$RC $OUT"
OUT="$(CM_LANE_WATCH_MIN_INTERVAL=60 "$W" --interval 10 --once 2>&1)"; RC=$?
[ "$RC" = 2 ] && pass "an --interval under 60 s is refused" || fail "interval floor" "rc=$RC $OUT"

# watch-check
C="$S/watch-check.sh"
read -r at iv _ < "$CM_HOME/watch/lane-watch.alive"
bash "$FAKE/lane-watch.sh" & LIVE=$!
printf '%s %s %s\n' "$at" "$iv" "$LIVE" > "$CM_HOME/watch/lane-watch.alive"   # a live pid whose script is a lane-watch.sh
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
printf '0%s 60 %s\n' "$((at - 1000))" "$$" > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=1002s' <<<"$OUT" && ! grep -qi 'value too great' <<<"$OUT" \
  && pass "watch-check: a stale stamp with a leading zero is read as decimal and reported DEAD (never an octal error that skips it)" || fail "leading zero" "rc=$RC $OUT"
sh -c 'exit 0' & GONE=$!; wait "$GONE"
printf '%s 60 %s\n' "$at" "$GONE" > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=process-gone' <<<"$OUT" && pass "watch-check: a fresh stamp whose process is gone is DEAD" || fail "pid gone" "rc=$RC $OUT"
printf '%s 60 %s\n' "$at" "$OTHER" > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=process-gone' <<<"$OUT" && pass "watch-check: a stamp whose pid is a live process that is not a watch is DEAD" || fail "reused pid stamp" "rc=$RC $OUT"
bash -c 'sleep 30; :' pr-watch.sh & NAMED=$!
printf '%s 60 %s\n' "$at" "$NAMED" > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=process-gone' <<<"$OUT" && pass "watch-check: a pid whose command line only mentions pr-watch.sh (not as its script) is DEAD" || fail "mention stamp" "rc=$RC $OUT"
kill "$OTHER" "$NAMED" "$LIVE" 2>/dev/null; wait "$OTHER" "$NAMED" "$LIVE" 2>/dev/null
sleep 30 & PSL2=$!; : > "$ROOT/ps.out"
printf '%s 60 %s\n' "$at" "$PSL2" > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) CM_PROC="$ROOT/noproc" PATH="$PSB:$PATH" "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=unjudgeable' <<<"$OUT" && pass "watch-check: a live pid with no /proc entry and no ps line is unjudgeable, never alive" || fail "wc unjudgeable" "rc=$RC $OUT"
printf 'bash -e /x/pr-watch.sh 7\n' > "$ROOT/ps.out"
OUT="$(CM_NOW_EPOCH=$((at + 2)) CM_PROC="$ROOT/noproc" PATH="$PSB:$PATH" "$C")"; RC=$?
grep -q 'pr-7' <<<"$OUT" && fail "wc ps" "rc=$RC $OUT" || pass "watch-check: with no /proc entry, a ps line naming pr-watch.sh past an option is alive"
kill "$PSL" "$PSL2" 2>/dev/null; wait "$PSL" "$PSL2" 2>/dev/null
rm -f -- "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_HOME="$ROOT/empty" "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH MISSING lane-watch' <<<"$OUT" && pass "watch-check: no lane-watch stamp at all is MISSING" || fail "missing" "rc=$RC $OUT"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
