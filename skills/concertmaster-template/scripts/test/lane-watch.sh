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
export CM_CONFIG="$ROOT/config.yaml" CM_HOME="$ROOT/home" PLUGLY_CLI_COMMAND="$BIN/plugly"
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
[ "$RC" = 0 ] && [ "$OUT" = "EVENT cm:ask local lane-a A or B? recommended A" ] && pass "a new cm:ask after a pipe wakes with one EVENT line; own worktree and never_touch stay quiet" || fail "ask" "rc=$RC out=$OUT"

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
[ "$RC" = 0 ] && [ "$OUT" = "EVENT cm:merge-ready host-a lane-c #12 abcdef123456" ] && pass "a merge-ready on another host wakes" || fail "merge-ready" "rc=$RC $OUT"

wl host-a 'lane-c=cm:merge-ready #12 abcdef123456'
"$W" --once >/dev/null 2>&1
wl host-a 'lane-b=cm:blocked old blocker' 'lane-c=cm:merge-ready #12 abcdef123456'
OUT="$("$W" --once 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -q '^EVENT cm:blocked host-a lane-b old blocker$' <<<"$OUT" && pass "a line that went away and came back is a new event" || fail "again" "rc=$RC $OUT"

OUT="$("$W" --interval 1 --max 2 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q 'no event in 2s: re-arm' <<<"$OUT" && pass "no event before --max: exit 3 with a re-arm line" || fail "max" "rc=$RC $OUT"
"$W" --interval x >/dev/null 2>&1; [ $? = 2 ] && pass "a bad --interval is a usage error" || fail "usage" "not 2"

# watch-check
C="$S/watch-check.sh"
read -r at iv _ < "$CM_HOME/watch/lane-watch.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && pass "watch-check: a fresh lane-watch stamp is alive" || fail "alive" "rc=$RC $OUT"
OUT="$(CM_NOW_EPOCH=$((at + 2 * iv + 61)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD lane-watch last=' <<<"$OUT" && pass "watch-check: a stamp older than 2 intervals plus 60 s is DEAD" || fail "dead" "rc=$RC $OUT"
printf 'garbage\n' > "$CM_HOME/watch/pr-7.alive"
OUT="$(CM_NOW_EPOCH=$((at + 2)) "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH DEAD pr-7 last=unreadable' <<<"$OUT" && pass "watch-check: an unreadable stamp is DEAD, never alive" || fail "garbage" "rc=$RC $OUT"
OUT="$(CM_HOME="$ROOT/empty" "$C")"; RC=$?
[ "$RC" = 1 ] && grep -q '^WATCH MISSING lane-watch' <<<"$OUT" && pass "watch-check: no lane-watch stamp at all is MISSING" || fail "missing" "rc=$RC $OUT"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
