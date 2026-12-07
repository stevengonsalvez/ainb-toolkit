#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# resume-close-dead.sh: resume.sh on the Plugly CLI closes the worktree's dead saved tabs (terminal close --dead)
# AFTER the resume terminal was created (never before: a failed create must leave the dead tab for the retry), and fails open: an old CLI, an error, garbage output or a hang is
# logged and the resume still happens. A STUBBED plugly records every call;
# no real CLI, no host, no network. Touches nothing outside a mktemp dir.
#
#   scripts/test/resume-close-dead.sh         # exit 0 when every case passes
# shellcheck disable=SC2034  # OUT, ERR, CALLS and T0 are read by the eval-ed check bodies
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
export CM_CONFIG="$HERE/fixtures/config.test.yaml"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE
SCRIPTS="$(cd "$HERE/.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-close-dead-test.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
STUB="$ROOT/stub"
mkdir -p "$STUB"

# One stub for both CLIs. CLOSE_MODE: ok | noisy (valid JSON plus stderr noise) | asleep (skippedAsleep) | old (unknown flag, exit 1)
# | garbage (exit 0, not JSON) | hang. STUB_FAIL_CREATE=1: terminal create fails.
cat > "$STUB/cli" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/calls.log"
case "$1 $2" in
  "worktree ps")
    cat "$STUB_DIR/ps.json" ;;
  "terminal close")
    case "$(cat "$STUB_DIR/close-mode")" in
      ok) echo '{"ok":true,"result":{"closed":2,"closedTabIds":["a","b"],"kept":1,"skippedAsleep":false}}' ;;
      noisy) echo "warning: noisy stderr" >&2; echo '{"ok":true,"result":{"closed":2,"closedTabIds":["a","b"],"kept":1,"skippedAsleep":false}}' ;;
      asleep) echo '{"ok":true,"result":{"closed":0,"closedTabIds":[],"kept":3,"skippedAsleep":true}}' ;;
      old) echo "Unknown flag --dead for command: terminal close" >&2; exit 1 ;;
      garbage) echo 'not json' ;;
      hang) exec sleep 30 ;;
    esac ;;
  "terminal create")
    [ -z "${STUB_FAIL_CREATE:-}" ] || { echo '{"ok":false}'; exit 1; }
    echo '{"ok":true,"result":{"terminal":{"handle":"term_new_1"}}}' ;;
  "terminal wait") echo '{"ok":true,"result":{"wait":{"satisfied":true}}}' ;;
  "terminal read") echo '{"ok":true,"result":{"screen":"Claude Code v2\n> \n  ? for shortcuts"}}' ;;
  "terminal send") echo '{"ok":true,"result":{"send":{"accepted":true}}}' ;;
  *) echo "stub: unexpected call: $*" >&2; exit 2 ;;
esac
S
chmod +x "$STUB/cli"
export STUB_DIR="$STUB" PLUGLY_CLI_COMMAND="$STUB/cli"
export CM_TEST=1 CM_TEST_CLAUDE_CWDS_CMD="true"

jq -cn '{worktreeId: "wt-dead", path: "/x/dead-lane", liveTerminalCount: 0, agents: []}' \
  | jq -s '{ok: true, result: {worktrees: ., totalCount: length}}' > "$STUB/ps.json"

# run <cli kind> <close mode> <host>: one dead lane, a fresh CM_HOME each time. RUN_ENV holds extra VAR=value words.
RUN_ENV=()
run() {
  local n=$((${N:-0} + 1)); N=$n
  export CM_HOME="$ROOT/home$n"; mkdir -p "$CM_HOME"
  printf -- '- lane: "dead-lane"\n  host: "%s"\n  worktree: "/x/dead-lane"\n  worktreeId: "wt-dead"\n  terminal: null\n  model: "sonnet"\n  agent: "claude"\n  beadsEpic: null\n  current: "#1 work"\n  prs: [1]\n  state: "cm:running"\n  updatedAt: 2026-10-13T08:00:00Z\n' "${3:-local}" > "$CM_HOME/roster.yaml"
  printf '%s' "$2" > "$STUB/close-mode"; : > "$STUB/calls.log"
  OUT="$(env CM_CLI_KIND="$1" CM_CLOSE_DEAD_TIMEOUT_S=1 ${RUN_ENV[@]+"${RUN_ENV[@]}"} "$SCRIPTS/resume.sh" 2>"$ROOT/err$n.txt")"; RC=$?
  ERR="$(cat "$ROOT/err$n.txt")"; CALLS="$(cat "$STUB/calls.log")"
}
verbs() { printf '%s\n' "$CALLS" | awk '$1 == "terminal" && ($2 == "close" || $2 == "create") { print $2 }' | tr '\n' ' '; }

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }

run plugly ok
check "plugly: terminal created, then dead tabs closed"  '[ "$(verbs)" = "create close " ]'
check "close targets the worktree id with --dead --json"     'printf "%s\n" "$CALLS" | grep -qx "terminal close --worktree id:wt-dead --dead --json"'
check "close result is logged"                               'printf "%s\n" "$ERR" | grep -q "closed 2 dead tab(s).*kept 1"'
check "the lane is still resumed and nudged"                 'printf "%s\n" "$OUT" | grep -Eq "dead-lane +dead +claude --continue --model sonnet, nudged"'

run plugly old
check "old CLI (unknown flag): logged, still resumed"        '[ "$(verbs)" = "create close " ] && printf "%s\n" "$ERR" | grep -q "close --dead failed" && printf "%s\n" "$OUT" | grep -q "nudged"'

run plugly garbage
check "garbage output: logged, still resumed"                '[ "$(verbs)" = "create close " ] && printf "%s\n" "$ERR" | grep -q "close --dead gave no usable result" && printf "%s\n" "$OUT" | grep -q "nudged"'

T0=$SECONDS
run plugly hang
check "hung close is cut off, still resumed"                 '[ "$(verbs)" = "create close " ] && printf "%s\n" "$OUT" | grep -q "nudged" && [ $((SECONDS - T0)) -lt 20 ]'

run plugly ok remote-1
check "remote host: close carries the same --environment"    'printf "%s\n" "$CALLS" | grep -q "^terminal close --worktree id:wt-dead --dead --environment remote-1 --json$" && [ "$(verbs)" = "create close " ]'

run plugly noisy
check "stderr noise does not hide a good close result"       'printf "%s\n" "$ERR" | grep -q "closed 2 dead tab" && ! printf "%s\n" "$ERR" | grep -q "no usable result"'

run plugly asleep
check "skippedAsleep is logged as such, not as closed 0"     'printf "%s\n" "$ERR" | grep -q "close --dead skipped.*asleep.*kept 3" && ! printf "%s\n" "$ERR" | grep -q "closed 0"'

RUN_ENV=(STUB_FAIL_CREATE=1)
run plugly ok
check "failed create: no close, the dead tab stays for the retry" '[ "$(verbs)" = "create " ] && printf "%s\n" "$OUT" | grep -q "failed"'
RUN_ENV=()

# ROW_MAX: a row also needs room for the close (20 s here): 385 + 20 > 400 defers it
RUN_ENV=(CM_RESUME_BUDGET_S=400 CM_CLOSE_DEAD_TIMEOUT_S=20)
run plugly ok
check "plugly row with no room for the close step is deferred" '[ -z "$(verbs)" ] && printf "%s\n" "$OUT" | grep -q "deferred"'
RUN_ENV=()

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
