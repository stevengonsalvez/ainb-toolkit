#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# pr-watch.sh (test): a PR watch exits only on a terminal state (#247 W-T24): merged, closed, a moved head, or every
# check finished AND the review of record's machine line at the head. A QUEUED run is waived only by a never-start id for
# every queued run, each read from a details url of this repo; the watch dir and its stamp are never followed through a
# symlink. A running check, a finished check with only the
# findings comment, and a failed gh read keep it waiting; --max ends it with exit 3 and what is still pending. An
# interval under 60 s is refused (hard rule 19). Stub gh, synthetic repo, a mktemp dir; touches nothing else.
#
#   scripts/test/pr-watch.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/.."
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-pr-watch-t.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then echo "temp dir missing" >&2; exit 1; fi
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

BIN="$ROOT/bin"; mkdir -p "$BIN"
# the stub answers every `gh pr view` with $ROOT/pr.json (state, head, checks and comments in one document)
cat > "$BIN/gh" <<STUB
#!/usr/bin/env bash
[ "\$1 \$2" = "pr view" ] || exit 1
[ -r "$ROOT/pr.json" ] || { echo "gh: network" >&2; exit 1; }
cat "$ROOT/pr.json"
STUB
chmod +x "$BIN/gh"
cat > "$ROOT/config.yaml" <<'CFG'
schema: concertmaster.config/v1
github: { org: Acme, main_repo: app, only_repos: [app] }
worktrees: { path_match: "/acme/", plugly_repo: app }
merge: { in_session_review_authors: [acme-fleet-bot] }
CFG
export CM_CONFIG="$ROOT/config.yaml" CM_HOME="$ROOT/home" PATH="$BIN:$PATH" CM_PR_WATCH_MIN_INTERVAL=0
mkdir -p "$CM_HOME"
H=1111111111111111111111111111111111111111; H2=2222222222222222222222222222222222222222
pr() { # pr <state> <head> <checks json array> [comment bodies...]
  local st="$1" hd="$2" ck="$3"; shift 3
  printf '%s\n' "$@" | jq -R '{author: {login: "acme-fleet-bot"}, body: (. | gsub("\\\\n"; "\n"))}' | jq -s . > "$ROOT/c.json"
  jq -n --arg s "$st" --arg h "$hd" --argjson ck "$ck" --slurpfile c "$ROOT/c.json" \
    '{state: $s, headRefOid: $h, statusCheckRollup: $ck, comments: ($c[0] | map(select(.body != "")))}' > "$ROOT/pr.json"
}
RUN='[{"__typename":"CheckRun","status":"IN_PROGRESS","conclusion":null}]'
DONE='[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"StatusContext","state":"FAILURE"}]'
W="$S/pr-watch.sh"
run() { "$W" 7 "$H" --interval 0 --max "${1:-0}" 2>/dev/null; }

pr MERGED "$H" "$RUN" ""
OUT="$(run 0)"; RC=$?; [ "$RC/$OUT" = "0/merged" ] && pass "merged ends the watch" || fail "merged" "$RC/$OUT"
pr CLOSED "$H" "$RUN" ""
OUT="$(run 0)"; RC=$?; [ "$RC/$OUT" = "0/closed" ] && pass "closed ends the watch" || fail "closed" "$RC/$OUT"
pr OPEN "$H2" "$DONE" ""
OUT="$(run 0)"; RC=$?; [ "$RC/$OUT" = "0/head-moved $H2" ] && pass "a moved head ends the watch and names the new head" || fail "moved" "$RC/$OUT"
pr OPEN "$H" "$RUN" "in-session review: /codex:review APPROVED at $H"
OUT="$(run 0)"; RC=$?; [ "$RC" = 3 ] && grep -q '^timeout checks 0/1 finished' <<<"$OUT" && pass "a running check keeps it waiting, even with a verdict posted" || fail "running" "$RC/$OUT"
pr OPEN "$H" "$DONE" "Review verdict @${H:0:12}: MAJOR\\nfinding 1"
OUT="$(run 0)"; RC=$?; [ "$RC" = 3 ] && grep -q "^timeout review of record at $H" <<<"$OUT" && pass "checks done, findings comment but no machine line yet: still waiting" || fail "no machine line" "$RC/$OUT"
pr OPEN "$H" "$DONE" "Review verdict @${H:0:12}: MAJOR\\nfinding 1" "in-session review: /codex:review CHANGES_REQUESTED at ${H:0:12}"
# the real gate counts only comments the merging lane journaled; none are journaled here, so it reads NONE (not passing)
OUT="$(run 0)"; RC=$?; [ "$RC/$OUT" = "0/review-posted checks=1/2 review=NONE codex=NONE head=$H" ] && pass "checks done and the review of record at the head, the gate not passing: review-posted, never ready" || fail "review-posted" "$RC/$OUT"
[ ! -e "$CM_HOME/watch/pr-7.alive" ] && pass "a terminal state removes the watch's own stamp" || fail "stamp kept" "still there"
OUT="$(CM_REPO=other "$W" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 1 ] && grep -q '^error NONE codex=NONE repo-out-of-scope=other' <<<"$OUT" && pass "a repo out of scope can never turn ready: error, exit 1, never a wait" || fail "scope" "$RC/$OUT"
# readiness reads the machine line itself: an author lane's host has no merging-lane journal, so the gate reads NONE there
FAKE="$ROOT/fake"; mkdir -p "$FAKE"; cp "$S/pr-watch.sh" "$S/lib.sh" "$FAKE/"
printf '#!/usr/bin/env bash\necho "NONE codex=NONE head=%s"\nexit 1\n' "$H" > "$FAKE/review-verdict.sh"; chmod +x "$FAKE/review-verdict.sh"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC/$OUT" = "0/review-posted checks=1/2 review=NONE codex=NONE head=$H" ] && pass "the machine line at the head wakes the watch even where the gate reads NONE (no journal on this host), as review-posted" || fail "unjournaled host" "$RC/$OUT"
jq '.comments |= map(.author.login = "outsider")' "$ROOT/pr.json" > "$ROOT/pr.n" && mv "$ROOT/pr.n" "$ROOT/pr.json"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q "^timeout review of record at $H" <<<"$OUT" && pass "a machine line from a login outside in_session_review_authors does not end the wait" || fail "outsider line" "$RC/$OUT"
pr OPEN "$H" "$DONE" "in-session review: /codex:review APPROVED at ${H:0:12}"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && pass "an APPROVED line with a short sha is not the machine line (full head required)" || fail "short approved" "$RC/$OUT"
mv "$ROOT/pr.json" "$ROOT/pr.off"
OUT="$(run 0)"; RC=$?; [ "$RC" = 3 ] && grep -q 'gh pr view failed' <<<"$OUT" && pass "a failed gh read is not a state: it waits, and a timeout says why" || fail "gh fail" "$RC/$OUT"
[ -s "$CM_HOME/watch/pr-7.alive" ] && pass "every pass writes the liveness stamp watch-check reads (a timeout leaves it)" || fail "alive" "no stamp"
OUT="$(CM_PR_WATCH_MIN_INTERVAL=60 "$W" 7 "$H" --interval 10 2>&1)"; RC=$?
[ "$RC" = 2 ] && grep -q 'hard rule 19' <<<"$OUT" && pass "an interval under 60 s is refused" || fail "interval" "$RC/$OUT"
"$W" 7 abc >/dev/null 2>&1; [ $? = 2 ] && pass "a short head is a usage error" || fail "usage" "not 2"

# round 1 of the review of the event wake PR: ready only on a passing reading; garbled reads are pending
printf '#!/usr/bin/env bash\necho "CLEAN codex=APPROVED head=%s"\nexit 0\n' "$H" > "$FAKE/review-verdict.sh"
ALLOK='[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"}]'
pr OPEN "$H" "$ALLOK" "in-session review: /codex:review APPROVED at $H"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC/$OUT" = "0/ready checks=1/1 review=CLEAN codex=APPROVED head=$H" ] && pass "every check passed and a passing reading at the head is ready" || fail "ready" "$RC/$OUT"
"$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 >/dev/full 2>/dev/null; RC=$?
[ "$RC" = 1 ] && [ -s "$CM_HOME/watch/pr-7.alive" ] && pass "a terminal line that cannot be printed exits 1 and keeps the stamp (watch-check still sees the watch)" || fail "full stdout" "rc=$RC"
rm -f -- "$CM_HOME/watch/pr-7.alive"
pr OPEN "$H" "$DONE" "in-session review: /codex:review APPROVED at $H"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC/$OUT" = "0/checks-red checks=1/2 review=CLEAN codex=APPROVED head=$H" ] && pass "a failed check with a passing review is checks-red, never ready" || fail "checks-red" "$RC/$OUT"
jq '.statusCheckRollup = "garbage"' "$ROOT/pr.json" > "$ROOT/pr.n" && mv "$ROOT/pr.n" "$ROOT/pr.json"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q 'rollup is unreadable' <<<"$OUT" && pass "a rollup that is not a list is pending, never ready" || fail "rollup garbage" "$RC/$OUT"
pr OPEN "$H" '[]' "in-session review: /codex:review APPROVED at $H"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q 'no check has started' <<<"$OUT" && pass "no check at all right after a push is pending" || fail "no checks" "$RC/$OUT"
sed 's/^merge: .*$/merge: { in_session_review_authors: [acme-fleet-bot], per_repo: { app: { wait_for_checks: false } } }/' "$ROOT/config.yaml" > "$ROOT/config-noci.yaml"
OUT="$(CM_CONFIG="$ROOT/config-noci.yaml" "$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC/$OUT" = "0/ready checks=0/0 review=CLEAN codex=APPROVED head=$H" ] && pass "a repo with wait_for_checks false is ready with no check" || fail "no CI repo" "$RC/$OUT"
pr OPEN "" "$DONE" "in-session review: /codex:review APPROVED at $H"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q 'head is unreadable' <<<"$OUT" && pass "an OPEN PR with no head is pending, never head-moved" || fail "null head" "$RC/$OUT"
JOB=https://github.com/acme/app/actions/runs/77/job
QUEUED='[{"__typename":"CheckRun","status":"QUEUED","conclusion":null,"detailsUrl":"'"$JOB"'/5001"}]'
pr OPEN "$H" "$QUEUED" "in-session review: /codex:review APPROVED at $H"
evidence() { printf '#!/usr/bin/env bash\ncat <<'"'"'J'"'"'\n%s\nJ\n' "$1" > "$FAKE/pr-evidence.sh"; chmod +x "$FAKE/pr-evidence.sh"; }
evidence "{\"result\":\"NOT_READY\",\"mode\":\"billing\",\"head\":\"$H\",\"neverstart\":[5001],\"reasons\":[\"review=x\"]}"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC/$OUT" = "0/ready checks=0/1 review=CLEAN codex=APPROVED head=$H" ] && pass "a QUEUED run the evidence command waives (never starts) does not hold the watch" || fail "queued waived" "$RC/$OUT"
evidence "{\"result\":\"NOT_READY\",\"mode\":\"billing\",\"head\":\"$H\",\"neverstart\":[5001],\"reasons\":[\"checks-not-finished=tests\"]}"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q 'the rest queued' <<<"$OUT" && pass "a QUEUED run the evidence command still waits on keeps the watch waiting" || fail "queued kept" "$RC/$OUT"
# the waiver is bound to the queued run's id, at this head, in billing mode, and never covers a red run beside it
waive() { evidence "{\"result\":\"NOT_READY\",\"mode\":\"$1\",\"head\":\"$2\",\"neverstart\":$3,\"reasons\":[\"review=x\"]}"; }
while IFS='|' read -r mode hd ns ck why; do
  waive "$mode" "$hd" "$ns"; pr OPEN "$H" "$ck" "in-session review: /codex:review APPROVED at $H"
  OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
  [ "$RC" = 3 ] && grep -q 'the rest queued' <<<"$OUT" && pass "no waiver: $why" || fail "waiver: $why" "$RC/$OUT"
done <<ROWS
billing|$H|[5001]|[{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"$JOB/8888"}]|a queued run whose id is not a never-start run
billing|$H|["x",null]|$QUEUED|never-start ids that are not numbers
billing|$H|[5001]|[{"__typename":"CheckRun","status":"QUEUED"}]|a queued run with no details url
billing|$H|["none"]|[{"__typename":"CheckRun","status":"QUEUED"}]|a queued run with no id, even against a never-start list naming "none"
billing|$H|[5001]|[{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"$JOB/5001/x"}]|a details url that does not end in the job id
normal|$H|[5001]|$QUEUED|evidence in normal mode
billing|$H2|[5001]|$QUEUED|evidence read at another head
billing|$H|[5001]|[{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"$JOB/5001"},{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"$JOB/7777"}]|two queued runs and only one of them a never-start run
billing|$H|[5001]|[{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"$JOB/5001"},{"status":"QUEUED"}]|a second queued run with no type name (counted as queued, so it needs an id too)
billing|$H|[5001]|[{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"https://github.com/other/app/actions/runs/77/job/5001"}]|a never-start id read from another repo's run
billing|$H|[5001]|[{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"https://evil.example/acme/app/actions/runs/77/job/5001"}]|a details url on another host
ROWS
waive billing "$H" '[5001,7777]'
pr OPEN "$H" '[{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"'"$JOB"'/5001"},{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"https://github.com/ACME/App/actions/runs/77/job/7777"}]' "in-session review: /codex:review APPROVED at $H"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC/$OUT" = "0/ready checks=0/2 review=CLEAN codex=APPROVED head=$H" ] && pass "two queued runs, both never-start runs of this repo (any case), are waived" || fail "two waived" "$RC/$OUT"
waive billing "$H" '[5001]'
pr OPEN "$H" '[{"__typename":"CheckRun","status":"QUEUED","detailsUrl":"'"$JOB"'/5001"},{"__typename":"CheckRun","status":"COMPLETED","conclusion":"FAILURE"}]' "in-session review: /codex:review APPROVED at $H"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -q '^checks-red checks=0/2' <<<"$OUT" && pass "a waived never-start run beside a failed one is checks-red, never ready" || fail "waiver and red" "$RC/$OUT"
"$W" 7 "$H" --max 7200 >/dev/null 2>&1; [ $? = 2 ] && pass "--max over 3600 is refused" || fail "max cap" "not 2"
# round 2 of the review: only a positive waiver; garbled rollups and gate readings stay pending
for ev in "{\"result\":\"NOT_READY\",\"reasons\":[\"evaluation-failed\"]}" \
          "{\"result\":\"NOT_READY\",\"mode\":\"billing\",\"head\":\"$H\",\"neverstart\":[5001],\"reasons\":[\"api-error=pr-view\"]}" \
          "{\"result\":\"NOT_READY\",\"mode\":\"normal\",\"head\":\"$H\",\"neverstart\":[],\"reasons\":[]}"; do
  evidence "$ev"
  OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
  [ "$RC" = 3 ] && grep -q 'the rest queued' <<<"$OUT" && pass "a QUEUED run is not waived without a positive signal: ${ev:0:60}" || fail "queued no signal" "$RC/$OUT"
done
for ck in '[42]' '["x"]' '[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"},42]' '[{"__typename":"StatusContext"}]'; do
  pr OPEN "$H" "$ck" "in-session review: /codex:review APPROVED at $H"
  OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
  [ "$RC" = 3 ] && grep -q 'rollup is unreadable' <<<"$OUT" && pass "a rollup $ck is pending, never ready" || fail "rollup $ck" "$RC/$OUT"
done
pr OPEN "$H" "$ALLOK" "in-session review: /codex:review APPROVED at $H"
printf '#!/usr/bin/env bash\necho "CLEAN codex=APPROVED head=%s"\nexit 1\n' "$H2" > "$FAKE/review-verdict.sh"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q 'nothing usable' <<<"$OUT" && pass "a gate reading for another head (a push between the reads) is pending" || fail "moved gate" "$RC/$OUT"
printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKE/review-verdict.sh"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q 'nothing usable' <<<"$OUT" && pass "an empty gate reading is pending, never review-posted" || fail "empty gate" "$RC/$OUT"
printf '#!/usr/bin/env bash\necho "CLEAN codex=APPROVED head=%s"\nexit 1\n' "$H" > "$FAKE/review-verdict.sh"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC/$OUT" = "0/review-posted checks=1/1 review=CLEAN codex=APPROVED head=$H" ] && pass "a passing-looking line with a failing exit is review-posted, never ready" || fail "gate rc" "$RC/$OUT"
grep -q '^INTERVAL=180; MAX=1800$' "$W" && pass "the default --max is 1800" || fail "default max" "$(grep -n '^INTERVAL=' "$W")"
# round 1 of the review of the watch-lock PR: the watch dir and the stamp are never followed through a symlink; private
pr OPEN "$H" "$RUN" ""
mkdir -p "$ROOT/elsewhere"; rm -rf -- "${CM_HOME:?}/watch"; ln -s "$ROOT/elsewhere" "$CM_HOME/watch"
OUT="$("$W" 7 "$H" --interval 0 --max 0 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'is not a directory' <<<"$OUT" && [ -z "$(ls -A "$ROOT/elsewhere")" ] && pass "a watch dir that is a symlink is refused, nothing written through it" || fail "dir link" "$RC/$OUT"
rm -f -- "$CM_HOME/watch"
(umask 022; "$W" 7 "$H" --interval 0 --max 0 >/dev/null 2>&1)
[ "$(stat -c %a "$CM_HOME/watch")" = 700 ] && [ "$(stat -c %a "$CM_HOME/watch/pr-7.alive")" = 600 ] \
  && pass "under umask 022 the watch dir is 0700 and the stamp 0600 (pr-watch alone)" || fail "umask" "$(stat -c '%a %n' "$CM_HOME/watch" "$CM_HOME/watch"/*)"
ln -sfn "$ROOT/target" "$CM_HOME/watch/pr-7.alive"
"$W" 7 "$H" --interval 0 --max 0 >/dev/null 2>&1
[ ! -L "$CM_HOME/watch/pr-7.alive" ] && [ -s "$CM_HOME/watch/pr-7.alive" ] && [ ! -e "$ROOT/target" ] && [ -z "$(find "$CM_HOME/watch" -name '.pr-7.alive.*')" ] \
  && pass "a stamp name that is a symlink is replaced, never followed, and no temp file is left" || fail "stamp link" "$(ls -la "$CM_HOME/watch")"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
