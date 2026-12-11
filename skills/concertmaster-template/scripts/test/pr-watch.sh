#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# pr-watch.sh (test): a PR watch exits only on a terminal state (#247 W-T24): merged, closed, a moved head, or every
# check finished AND the review of record's machine line at the head. A running check, a finished check with only the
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
OUT="$(run)"; RC=$?; [ "$RC/$OUT" = "0/merged" ] && pass "merged ends the watch" || fail "merged" "$RC/$OUT"
pr CLOSED "$H" "$RUN" ""
OUT="$(run)"; RC=$?; [ "$RC/$OUT" = "0/closed" ] && pass "closed ends the watch" || fail "closed" "$RC/$OUT"
pr OPEN "$H2" "$DONE" ""
OUT="$(run)"; RC=$?; [ "$RC/$OUT" = "0/head-moved $H2" ] && pass "a moved head ends the watch and names the new head" || fail "moved" "$RC/$OUT"
pr OPEN "$H" "$RUN" "in-session review: /codex:review APPROVED at $H"
OUT="$(run)"; RC=$?; [ "$RC" = 3 ] && grep -q '^timeout checks 0/1 finished' <<<"$OUT" && pass "a running check keeps it waiting, even with a verdict posted" || fail "running" "$RC/$OUT"
pr OPEN "$H" "$DONE" "Review verdict @${H:0:12}: MAJOR\\nfinding 1"
OUT="$(run)"; RC=$?; [ "$RC" = 3 ] && grep -q "^timeout review of record at $H" <<<"$OUT" && pass "checks done, findings comment but no machine line yet: still waiting" || fail "no machine line" "$RC/$OUT"
pr OPEN "$H" "$DONE" "Review verdict @${H:0:12}: MAJOR\\nfinding 1" "in-session review: /codex:review CHANGES_REQUESTED at ${H:0:12}"
OUT="$(run)"; RC=$?; [ "$RC/$OUT" = "0/ready checks=1/2 review=MAJOR codex=CHANGES_REQUESTED head=$H" ] && pass "checks done and the review of record at the head: ready, with a failed check and a CHANGES_REQUESTED reported as they are" || fail "ready" "$RC/$OUT"
OUT="$(CM_REPO=other "$W" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 1 ] && grep -q '^error NONE codex=NONE repo-out-of-scope=other' <<<"$OUT" && pass "a repo out of scope can never turn ready: error, exit 1, never a wait" || fail "scope" "$RC/$OUT"
# readiness reads the machine line itself: an author lane's host has no merging-lane journal, so the gate reads NONE there
FAKE="$ROOT/fake"; mkdir -p "$FAKE"; cp "$S/pr-watch.sh" "$S/lib.sh" "$FAKE/"
printf '#!/usr/bin/env bash\necho "NONE codex=NONE head=%s"\nexit 1\n' "$H" > "$FAKE/review-verdict.sh"; chmod +x "$FAKE/review-verdict.sh"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC/$OUT" = "0/ready checks=1/2 review=NONE codex=NONE head=$H" ] && pass "the machine line at the head wakes the watch even where the gate reads NONE (no journal on this host)" || fail "unjournaled host" "$RC/$OUT"
jq '.comments |= map(.author.login = "outsider")' "$ROOT/pr.json" > "$ROOT/pr.n" && mv "$ROOT/pr.n" "$ROOT/pr.json"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && grep -q "^timeout review of record at $H" <<<"$OUT" && pass "a machine line from a login outside in_session_review_authors does not end the wait" || fail "outsider line" "$RC/$OUT"
pr OPEN "$H" "$DONE" "in-session review: /codex:review APPROVED at ${H:0:12}"
OUT="$("$FAKE/pr-watch.sh" 7 "$H" --interval 0 --max 0 2>/dev/null)"; RC=$?
[ "$RC" = 3 ] && pass "an APPROVED line with a short sha is not the machine line (full head required)" || fail "short approved" "$RC/$OUT"
mv "$ROOT/pr.json" "$ROOT/pr.off"
OUT="$(run)"; RC=$?; [ "$RC" = 3 ] && grep -q 'gh pr view failed' <<<"$OUT" && pass "a failed gh read is not a state: it waits, and a timeout says why" || fail "gh fail" "$RC/$OUT"
[ -s "$CM_HOME/watch/pr-7.alive" ] && pass "every pass writes the liveness stamp watch-check reads" || fail "alive" "no stamp"
OUT="$(CM_PR_WATCH_MIN_INTERVAL=60 "$W" 7 "$H" --interval 10 2>&1)"; RC=$?
[ "$RC" = 2 ] && grep -q 'hard rule 19' <<<"$OUT" && pass "an interval under 60 s is refused" || fail "interval" "$RC/$OUT"
"$W" 7 abc >/dev/null 2>&1; [ $? = 2 ] && pass "a short head is a usage error" || fail "usage" "not 2"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
