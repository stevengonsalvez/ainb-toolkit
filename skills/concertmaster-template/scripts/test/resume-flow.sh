#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# resume-flow.sh: integration test for roster.sh and resume.sh with a STUBBED
# plugly. A synthetic roster holds live, dead, offline, duplicate, missing and
# failed rows; the stub records every plugly call and the test asserts which
# calls were made (and, more important, which were not), plus the table.
# Touches nothing outside a mktemp dir. No real plugly, no network.
#
#   scripts/test/resume-flow.sh         # exit 0 when every case passes
# shellcheck disable=SC2016,SC2034  # check bodies are single-quoted on purpose: they are eval-ed later, so a variable read only there looks unused
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# Hermetic config: never the project config.yaml next to scripts/.
export CM_CONFIG="$HERE/fixtures/config.test.yaml"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE
SCRIPTS="$(cd "$HERE/.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-resume-test.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
PROC_PID=""
trap '[ -z "$PROC_PID" ] || kill "$PROC_PID" 2>/dev/null; [ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
export CM_HOME="$ROOT/home"
STUB="$ROOT/stub"
mkdir -p "$CM_HOME" "$STUB" "$ROOT/bin" "$ROOT/wtproc"
# a real process named claude, with its cwd in a throwaway worktree: exercises the real process check
cp "$(command -v sleep)" "$ROOT/bin/claude"
( cd "$ROOT/wtproc" && exec "$ROOT/bin/claude" 120 ) </dev/null >/dev/null 2>&1 &
PROC_PID=$!
PROCWT="$(cd "$ROOT/wtproc" && pwd -P)"

# ---- stubbed plugly -----------------------------------------------------------
cat > "$STUB/plugly" <<'S'
#!/usr/bin/env bash
# Records the call, serves fixtures. Env: STUB_DIR.
echo "$*" >> "$STUB_DIR/calls.log"
arg() { local a; while [ $# -gt 1 ]; do [ "$1" = "$K" ] && { printf '%s' "$2"; return; }; shift; done; }
case "$1 $2" in
  "worktree ps")
    env=local; K=--environment; v="$(arg "$@")"; [ -n "$v" ] && env="$v"
    [ -f "$STUB_DIR/ps-$env.json" ] || { echo "host offline" >&2; exit 1; }
    c=$(( $(cat "$STUB_DIR/pscount-$env" 2>/dev/null || echo 0) + 1 )); echo "$c" > "$STUB_DIR/pscount-$env"
    if [ "$c" -gt 1 ] && [ -f "$STUB_DIR/steal-lock" ]; then echo 99999 > "$CM_HOME/resume.lock/pid"; fi
    # flip-asleep: the lane is put to sleep (or its state damaged) between the census and the create; the file holds the JSON state value
    if [ "$c" -gt 1 ] && [ -f "$STUB_DIR/flip-asleep" ]; then jq --argjson v "$(cat "$STUB_DIR/flip-asleep")" '.workers |= map_values(.state = $v)' "$CM_HOME/ledger.json" > "$CM_HOME/ledger.flip" && mv "$CM_HOME/ledger.flip" "$CM_HOME/ledger.json"; fi
    # flip-raw: the ledger file is replaced by these bytes between the census and the create (null, a workers that is false or a list, a key written twice)
    if [ "$c" -gt 1 ] && [ -f "$STUB_DIR/flip-raw" ]; then cp "$STUB_DIR/flip-raw" "$CM_HOME/ledger.json"; fi
    # flip-jq: any jq program over the ledger between the census and the create (a row damaged after the roster was built)
    if [ "$c" -gt 1 ] && [ -f "$STUB_DIR/flip-jq" ]; then jq -f "$STUB_DIR/flip-jq" "$CM_HOME/ledger.json" > "$CM_HOME/ledger.flip" && mv "$CM_HOME/ledger.flip" "$CM_HOME/ledger.json"; fi
    if [ "$c" -gt 1 ] && [ -f "$STUB_DIR/ps-$env.late.json" ]; then cat "$STUB_DIR/ps-$env.late.json"; else cat "$STUB_DIR/ps-$env.json"; fi ;;
  "terminal list")
    # the per-host terminal census resume.sh reads; no terms-<env>.json means the list cannot be read
    env=local; K=--environment; v="$(arg "$@")"; [ -n "$v" ] && env="$v"
    [ -f "$STUB_DIR/terms-$env.json" ] || { echo "terminal list unavailable" >&2; exit 1; }
    # terms-<env>.late.json, when present, is what every list call after the first one sees (the re-check before a create)
    c=$(( $(cat "$STUB_DIR/tlcount-$env" 2>/dev/null || echo 0) + 1 )); echo "$c" > "$STUB_DIR/tlcount-$env"
    if [ "$c" -gt 1 ] && [ -f "$STUB_DIR/terms-$env.late.json" ]; then cat "$STUB_DIR/terms-$env.late.json"; else cat "$STUB_DIR/terms-$env.json"; fi ;;
  "terminal create")
    K=--worktree; sel="$(arg "$@")"
    case "$sel" in *fail-lane*) echo '{"ok":false}'; exit 1 ;; esac
    n=$(( $(cat "$STUB_DIR/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_DIR/n"
    echo "$sel" > "$STUB_DIR/handle-term_new_$n"
    printf '{"ok":true,"result":{"terminal":{"handle":"term_new_%s"}}}\n' "$n" ;;
  "terminal wait")
    K=--terminal; h="$(arg "$@")"
    if grep -q slow-lane "$STUB_DIR/handle-$h" 2>/dev/null; then
      echo '{"ok":true,"result":{"wait":{"satisfied":false}}}'
    else
      echo '{"ok":true,"result":{"wait":{"satisfied":true}}}'
    fi ;;
  "terminal read")
    K=--terminal; h="$(arg "$@")"
    if grep -q blind-lane "$STUB_DIR/handle-$h" 2>/dev/null; then echo "screen unavailable" >&2; exit 1; fi
    if grep -q replay-lane "$STUB_DIR/handle-$h" 2>/dev/null; then
      printf '{"ok":true,"result":{"screen":"old: Enter to select option\\n%s\\nClaude Code v2\\n> \\n  ? for shortcuts"}}\n' "$(printf 'transcript line\\n%.0s' $(seq 1 25))"
    elif grep -q shell-lane "$STUB_DIR/handle-$h" 2>/dev/null; then
      echo '{"ok":true,"result":{"screen":"bash: claude: No conversation found\n$ "}}'
    elif grep -q menu-lane "$STUB_DIR/handle-$h" 2>/dev/null; then
      echo '{"ok":true,"result":{"screen":"Which option?\n 1. yes\n Enter to select · Tab/Arrow keys to navigate"}}'
    else
      echo '{"ok":true,"result":{"screen":"Claude Code v2\n> \n  ? for shortcuts"}}'
    fi ;;
  "terminal send")
    echo '{"ok":true,"result":{"send":{"accepted":true}}}' ;;
  *) echo "stub plugly: unexpected call: $*" >&2; exit 2 ;;
esac
S
chmod +x "$STUB/plugly"
export STUB_DIR="$STUB" PLUGLY_CLI_COMMAND="$STUB/plugly"
export CM_TEST=1
export CM_TEST_CLAUDE_CWDS_CMD="cat $STUB/cwds.txt"

ps_row() { # ps_row <path> <panes> <liveTerminalCount> [worktreeId]: panes = number of top-level agent panes
  jq -cn --arg p "$1" --argjson n "$2" --argjson t "$3" --arg id "${4:-wt-$(basename "$1")}" '
    {worktreeId: $id, path: $p, liveTerminalCount: $t,
     agents: [range(0; $n) | {paneKey: "p\(.)", parentPaneKey: null, state: "working"}]}'
}
{
  ps_row /x/pr-sweep 1 1                 # live
  ps_row /x/dev-sweeper 0 1              # dead: only a bare shell tab
  ps_row /x/ops-dup 2 2                  # duplicate: two agent panes
  ps_row /x/epic-pid 1 1                 # duplicate: one pane, two claude processes
  ps_row /x/research 0 1                 # live: no agent entry, but a claude process owns the cwd
  ps_row /x/menu-lane 0 1                # dead, but the resumed session shows a question menu
  ps_row /x/fail-lane 0 0                # dead, claude --continue cannot start
  ps_row /y/remote-dead 0 0              # dead on a remote host
  ps_row /y/stale-agent 1 0              # agent entry but no live terminal: dead
  ps_row /x/blind-lane 0 1               # dead, but its screen cannot be read: nudge held
  ps_row /x/slow-lane 0 1                # dead, resumed terminal never goes idle: failed
  ps_row /x/codex-lane 0 0               # dead, but the lane runs codex: manual
  jq -cn '{worktreeId: "wt-bad-lane", path: "/x/bad-lane", liveTerminalCount: 1, agents: ["not-an-object"]}'   # unreadable: unknown
  ps_row /x/twin-a 1 1                   # two rows, one lane name: labels need the worktree
  ps_row /x/twin-b 1 1
  ps_row /x/shell-lane 0 1               # dead, claude --continue falls back to a bare shell: failed, nothing typed
  ps_row /x/noagent-lane 0 0             # dead, but the ledger has no agent: manual
  ps_row /x/idle-lane 0 0                # dead standing lane whose last status was cm:idle
  ps_row /x/inject-lane 0 0              # dead; its ledger text carries shell metacharacters
  ps_row /x/replay-lane 0 0              # dead; the old menu is only in the replayed transcript, not at the bottom
  ps_row /x/late-lane 0 0                # dead at the census, live by the re-check
  ps_row /x/shared 0 0                   # two roster rows point here: no create
  ps_row /x/sub-lane 0 1                 # live through a claude process inside a subdirectory
  ps_row /x/idshared 0 0                 # two roster rows, different paths, one worktree id: no create
  ps_row /x/variant 0 0                  # two roster rows, /x/variant and /x/./variant/: no create
  ps_row /x/byid-live 0 0 wt-byid-live   # roster path stale, matched by id; the process is in Plugly's path
  ps_row /x/byid 0 0 wt-by-id            # roster path differs, matched by worktreeId
  ps_row "$PROCWT" 0 1                   # a real claude-named process owns this cwd: live
} | jq -s '{ok: true, result: {worktrees: ., totalCount: length}}' > "$STUB/ps-local.json"
# the re-check sees a different world for late-lane: a live agent appeared after the census
jq '.result.worktrees |= map(if .path == "/x/late-lane" then .liveTerminalCount = 1 | .agents = [{paneKey: "p0", parentPaneKey: null, state: "working"}] else . end)' "$STUB/ps-local.json" > "$STUB/ps-local.late.json"
# remote host: dead row plus a stale agent entry; the offline host has no fixture
{ ps_row /y/remote-dead 0 0; ps_row /y/remote-bare 0 1; ps_row /y/lag 0 0
  jq -cn '{worktreeId: "wt-rn", path: "/y/remote-nocount", agents: [{paneKey: "p0", parentPaneKey: null, state: "working"}]}'
  jq -cn '{worktreeId: "wt-rf", path: "/y/remote-nofield"}'; } | jq -s '{ok: true, result: {worktrees: ., totalCount: length}}' > "$STUB/ps-remote-1.json"
printf '%s\n' /x/epic-pid /x/epic-pid /x/research /x/sub-lane/inner /x/byid-live > "$STUB/cwds.txt"
# terms_from_ps <ps.json>: the terminal list that goes with a worktree ps fixture. Per worktree: one identified (claude)
# terminal for each agent entry, up to liveTerminalCount, and a bare shell (agentIdentity null) for every terminal left over.
terms_from_ps() {
  jq -c '{ok: true, result: {terminals: [ .result.worktrees[] | select((.liveTerminalCount // 0) > 0) as $w
      | ($w.agents // [] | length) as $na | ($w.liveTerminalCount) as $n | ([$na, $n] | min) as $k
      | ( [range(0; $k)] | map({handle: "t-\($w.worktreeId)-a\(.)", worktreeId: $w.worktreeId, worktreePath: $w.path, tabId: "tab\(.)", leafId: "leaf0", agentIdentity: "claude"}) )
        + ( [range(0; $n - $k)] | map({handle: "t-\($w.worktreeId)-s\(.)", worktreeId: $w.worktreeId, worktreePath: $w.path, tabId: "sh\(.)", leafId: "leaf0", agentIdentity: null}) ) | .[] ]}}
    | .result.totalCount = (.result.terminals | length)' "$1"
}
terms_from_ps "$STUB/ps-local.json" > "$STUB/terms-local.json"
terms_from_ps "$STUB/ps-remote-1.json" > "$STUB/terms-remote-1.json"

row() { # row <lane> <host> <path> <current> [agent] [state] [worktreeId]
  local agent='"claude"' wid=null; [ -n "${5:-}" ] && agent="\"$5\""; [ "${5:-}" = NONE ] && agent=null
  [ -n "${7:-}" ] && wid="\"$7\""
  printf -- '- lane: "%s"\n  host: "%s"\n  worktree: "%s"\n  worktreeId: %s\n  terminal: null\n  model: "sonnet"\n  agent: %s\n  beadsEpic: null\n  current: %s\n  prs: [4612]\n  state: "%s"\n  updatedAt: 2026-10-13T08:00:00Z\n' "$1" "$2" "$3" "$wid" "$agent" "$(jq -cn --arg c "$4" '$c')" "${6:-cm:running}"
}
{
  echo '# test roster'
  row pr-sweeper local /x/pr-sweep "#4641 merge sweep"
  row dev-sweeper local /x/dev-sweeper "#4612 calendar export"
  row ops-dup local /x/ops-dup "#1700 fault"
  row epic-pid local /x/epic-pid "epic work"
  row research local /x/research "#1701 question"
  row menu-lane local /x/menu-lane "#4702 menu"
  row fail-lane local /x/fail-lane "#4703 fail"
  row remote-lane remote-1 /y/remote-dead "#4704 remote"
  row stale-lane local /y/stale-agent "#4705 stale"
  row epic-offline mac-1 /m/offline "#4706 offline"
  row ghost local /x/ghost "#4707 ghost"
  row blind-lane local /x/blind-lane "#4708 blind"
  row slow-lane local /x/slow-lane "#4709 slow"
  row codex-lane local /x/codex-lane "#4710 codex" codex
  row bad-lane local /x/bad-lane "#4711 bad"
  row remote-bare remote-1 /y/remote-bare "#4712 bare"
  row twin local /x/twin-a "twin a"
  row twin local /x/twin-b "twin b"
  row shell-lane local /x/shell-lane "#4713 shell"
  row noagent-lane local /x/noagent-lane "#4714 noagent" NONE
  row idle-lane local /x/idle-lane "#4715 idle" claude "cm:idle 3 open beads"
  row inject-lane local /x/inject-lane '#4716 migrate a > b; ls | tee x && echo `id` $(id) "q" '"'"'z'"'"
  row replay-lane local /x/replay-lane "#4719 replay"
  row late-lane local /x/late-lane "#4720 late"
  row shared-a local /x/shared "shared a"
  row shared-b local /x/shared "shared b"
  row byid-lane local /elsewhere/byid "#4721 byid" claude "cm:running" wt-by-id
  row sub-lane local /x/sub-lane "sub lane"
  row idshared-a local /nowhere/a "id shared a" claude "cm:running" wt-idshared
  row idshared-b local /nowhere/b "id shared b" claude "cm:running" wt-idshared
  row variant-a local /x/variant "variant a"
  row variant-b local /x/./variant/ "variant b"
  row lag-a remote-1 /y/lag-a "lag a" claude "cm:running" wt-lag
  row lag-b remote-1 /y/lag-b "lag b" claude "cm:running" wt-lag
  row byid-live local /stale/byid-live "#4722 byid live" claude "cm:running" wt-byid-live
  row remote-nocount remote-1 /y/remote-nocount "#4717 nocount"
  row remote-nofield remote-1 /y/remote-nofield "#4718 nofield"
} > "$CM_HOME/roster.yaml"
# a fresh roster and no ledger: used as is
: > "$STUB/calls.log"
OUT="$("$SCRIPTS/resume.sh" 2>"$ROOT/err.txt")"; RC=$?
[ "$RC" = 0 ] || [ "$RC" = 3 ] || { echo "resume.sh failed rc=$RC"; cat "$ROOT/err.txt"; exit 1; }
CALLS="$(cat "$STUB/calls.log")"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
has_line() { printf '%s\n' "$OUT" | grep -Eq "$1"; }
creates() { printf '%s\n' "$CALLS" | grep -c '^terminal create'; }
sends() { printf '%s\n' "$CALLS" | grep -c '^terminal send'; }

echo "--- table"
printf '%s\n' "$OUT"
echo "--- checks"
check "live row left alone"                        'has_line "pr-sweeper +live +left alone"'
check "dead row: claude --continue then nudged"    'has_line "dev-sweeper +dead +claude --continue --model sonnet, nudged \(#4612\)"'
check "offline host skipped, retry next tick"      'has_line "epic-offline +offline +retry next tick"'
check "two agent panes: duplicate"                 'has_line "ops-dup +duplicate +sent to neither, ask Owner"'
check "two claude processes on one cwd: duplicate" 'has_line "epic-pid +duplicate +sent to neither, ask Owner"'
check "claude process with no agent entry: live"   'has_line "research +live +left alone"'
check "menu showing: resumed, nudge held"          'has_line "menu-lane +held +claude --continue --model sonnet started in terminal term_new_[0-9]+, nudge not sent \(question menu"'
check "terminal create failure: failed"            'has_line "fail-lane +failed +.*respawn with a handover"'
check "remote dead row: resumed and nudged"        'has_line "remote-lane +dead +claude --continue --model sonnet, nudged \(#4704\)"'
check "stale agent entry, no live terminal: dead"  'has_line "stale-lane +dead +claude --continue --model sonnet, nudged \(#4705\)"'
check "worktree absent on a reachable host: missing" 'has_line "ghost +missing +"'
check "screen unreadable: resumed, nudge held, never sent" 'has_line "blind-lane +held +.*nudge not sent \(screen unreadable"'
check "terminal never idle: failed, handle reported"  'has_line "slow-lane +failed +.*never went idle \(terminal term_new_[0-9]+ left open\)"'
check "codex lane: manual, not claude --continue"   'has_line "codex-lane +manual +agent is codex"'
check "unreadable live count: unknown, left alone"  'has_line "bad-lane +unknown +live count unreadable, left alone"'
check "remote open terminal, no agent entry: unknown" 'has_line "remote-bare +unknown +terminal open, no agent entry"'
check "same lane on two rows: labelled by worktree" 'has_line "twin:twin-a +live" && has_line "twin:twin-b +live"'
check "bare shell after claude --continue: failed, nothing typed" 'has_line "shell-lane +failed +shell prompt on screen, not Claude \(terminal term_new_[0-9]+ left open\)"'
check "no agent in the ledger: manual"              'has_line "noagent-lane +manual +agent unknown"'
check "remote row with a working agent and no count: live" 'has_line "remote-nocount +live"'
check "remote row with no count and no agent: unknown"     'has_line "remote-nofield +unknown"'
check "model flag passed to claude --continue"      'printf "%s\n" "$CALLS" | grep "^terminal create" | grep "dev-sweeper" | grep -q -- "--command claude --continue --model sonnet"'
check "cm:idle lane: nudge says restore the status, not carry on" 'idle_h="$(grep -l idle-lane "$STUB"/handle-* | sed "s#.*handle-##")"; printf "%s\n" "$CALLS" | grep "^terminal send" | grep -- "--terminal $idle_h" | grep -q "restore that status"'
check "needs-attention rows: exit 3"                  '[ "$RC" = 3 ]'
check "menu only in the replayed transcript, Claude at the bottom: nudged" 'has_line "replay-lane +dead +.*nudged \(#4719\)"'
check "live agent appeared since the census: re-check stops the create" 'has_line "late-lane +live +live agent appeared since the census"'
check "two roster rows on one worktree: one decision, none acted"   'has_line "shared-a +duplicate +roster rows share" && has_line "shared-b +duplicate +roster rows share" && has_line "^ask Owner: shared-a: several roster rows"'
check "matched by worktreeId when the roster path differs"          'has_line "byid-lane +dead +.*nudged \(#4721\)"'
check "matched by id with a stale roster path: the process check uses Plugly's path" 'has_line "byid-live +live +left alone"'
check "claude process inside a subdirectory counts as live"         'has_line "sub-lane +live +left alone"'
check "nudge text has no shell metacharacter, quote or backtick"    'line="$(printf "%s\n" "$CALLS" | grep "^terminal send" | grep "migrate a")"; [ -n "$line" ] && ! printf "%s" "$line" | grep -q "[;|&<>\`$\"]" && ! printf "%s" "$line" | grep -q "[$(printf "\047")]"'
check "one worktree id, two roster paths: duplicate, none acted" 'has_line "idshared-a +duplicate +roster rows resolve to one worktree" && has_line "idshared-b +duplicate +roster rows resolve to one worktree"'
check "path variants of one worktree (/x/./variant/): duplicate"  'has_line "variant-a +duplicate" && has_line "variant-b +duplicate"'
check "remote census lag, rows differing by path, one id: duplicate" 'has_line "lag-a +duplicate +roster rows resolve to one worktree" && has_line "lag-b +duplicate +roster rows resolve to one worktree"'
check "duplicates produce ask lines"               'has_line "^ask Owner: ops-dup: 2 live agents" && has_line "^ask Owner: epic-pid: 2 live agents"'
check "no ask line for live, dead or offline rows" '! has_line "^ask Owner: (pr-sweeper|dev-sweeper|research|epic-offline)"'

echo "--- calls"
check "terminal create only for the 12 resumable dead rows (dev, menu, fail, remote, stale, blind, slow, shell, idle, inject, replay, byid)" '[ "$(creates)" = 12 ]'
check "nudge sent to exactly 7 (dev, remote, stale, idle, inject, replay, byid; never menu, fail, blind, slow, shell)" '[ "$(sends)" = 7 ]'
for forbidden in idshared variant wt-lag byid-live shared late-lane sub-lane pr-sweep ops-dup epic-pid research ghost offline codex-lane bad-lane remote-bare twin noagent-lane remote-nocount remote-nofield; do
  check "no create or send touching $forbidden"    '! printf "%s\n" "$CALLS" | grep -E "^terminal (create|send)" | grep -q "$forbidden"'
done
check "remote resume targets its environment"      'printf "%s\n" "$CALLS" | grep "^terminal create" | grep -q -- "--environment remote-1"'
check "local resume has no --environment"          '! printf "%s\n" "$CALLS" | grep "^terminal create" | grep "dev-sweeper" | grep -q -- "--environment"'
check "resume uses the worktree id, same worktree" 'printf "%s\n" "$CALLS" | grep "^terminal create" | grep -q -- "--worktree id:wt-dev-sweeper"'
check "no send to the blind or slow terminals"      'for l in blind-lane slow-lane shell-lane; do h="$(grep -l "$l" "$STUB"/handle-* | sed "s#.*handle-##")"; ! printf "%s\n" "$CALLS" | grep "^terminal send" | grep -q -- "--terminal $h" || exit 1; done'
check "nudge names current (#4612 calendar export)" 'printf "%s\n" "$CALLS" | grep "^terminal send" | grep -q "#4612 calendar export"'
check "the menu terminal got a read but no send"   'menu_h="$(grep -l menu-lane "$STUB"/handle-* | sed "s#.*handle-##")"; printf "%s\n" "$CALLS" | grep -q "^terminal read --terminal $menu_h" && ! printf "%s\n" "$CALLS" | grep "^terminal send" | grep -q -- "--terminal $menu_h"'
check "claude --continue is the command"           'printf "%s\n" "$CALLS" | grep "^terminal create" | grep -q -- "--command claude --continue"'

echo "--- a failed resume is not repeated every tick"
: > "$STUB/calls.log"
OUT="$("$SCRIPTS/resume.sh" --lane shell-lane 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
check "failed attempt in the last 30 min: no second terminal" 'has_line "shell-lane +failed +resume already tried in the last 30 min" && [ "$(creates)" = 0 ]'

echo "--- dry run"
: > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
OUT="$("$SCRIPTS/resume.sh" --dry-run 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
check "dry run: no create, no send"                '[ "$(creates)" = 0 ] && [ "$(sends)" = 0 ]'
check "dry run: dead row reported as would resume" 'has_line "dev-sweeper +dead +would claude --continue --model sonnet, nudge \(#4612\)"'
check "terminal list read once per reachable host (local, remote-1), not once per row" '[ "$(printf "%s\n" "$CALLS" | grep -c "^terminal list")" = 2 ] && printf "%s\n" "$CALLS" | grep "^terminal list" | grep -q -- "--environment remote-1 --limit 500" && printf "%s\n" "$CALLS" | grep "^terminal list" | grep -vq -- "--environment"'

echo "--- roster.sh"
FAKE_TOK="ghp""_abcdefghijkl1234"   # built at run time from two pieces: no token-shaped literal in this file
cat > "$CM_HOME/ledger.json" <<J
{"updatedAt": "2026-10-13T08:00:00Z",
 "prs": {"r#4612": {"number": 4612, "driver": "w-dev"}, "r#4637": {"number": 4637, "driver": "w-dev"}, "r#1": {"number": 1, "driver": "w-other"}},
 "workers": {
  "w-dev":  {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "terminal": "term_4535d409",
             "beadsEpic": "acme-dev", "task": "#4612 calendar export $FAKE_TOK",
             "lastComment": "cm:idle 8 open beads", "updatedAt": "2026-10-13T08:00:00Z", "secret": "must-not-appear"},
  "w-gone": {"lane": "x", "host": "local", "path": "/x/gone", "state": "gone"},
  "w-done": {"lane": "y", "host": "local", "path": "/x/done", "state": "retired"}}}
J
rm -f "$CM_HOME/roster.yaml"
"$SCRIPTS/roster.sh"; R="$CM_HOME/roster.yaml"
check "roster written with mode 600"               '[ "$(stat -c %a "$R" 2>/dev/null || stat -f %Lp "$R")" = 600 ]'
check "roster holds the active row only"           '[ "$(grep -c "^- lane:" "$R")" = 1 ] && grep -q "lane: \"dev-sweeper\"" "$R"'
check "roster carries the spec fields"             'for k in lane host worktree terminal model beadsEpic current prs state updatedAt; do grep -Eq "^(- |  )$k:" "$R" || { echo "missing $k" >&2; exit 1; }; done'
check "prs come from the PRs this worker drives"   'grep -q "prs: \[4612,4637\]" "$R"'
check "token-shaped text redacted, no extra fields" '! grep -q "$FAKE_TOK\|must-not-appear" "$R" && grep -q "\[redacted\]" "$R"'
check "no temp file left behind"                   '[ -z "$(ls -A "$CM_HOME" | grep "^\.roster")" ]'
cp "$R" "$ROOT/roster.before"
echo not-json > "$CM_HOME/ledger.json"
check "unreadable ledger: roster untouched, exit 1" '! "$SCRIPTS/roster.sh" 2>/dev/null && cmp -s "$R" "$ROOT/roster.before"'
# A ledger whose workers is false, a list or text, or that writes a key twice under workers, is not a worker map: the roster would be EMPTY (every lane gone) or built from the last of
# two equal keys. The existing roster is left untouched, exit 1, the reason said. Mutant: the gate off writes an empty roster for workers false.
for c in 'workers false|{"workers":false}' 'workers []|{"workers":[]}' 'workers text|{"workers":"x"}' 'ledger null|null' 'repeated key|{"workers":{"w-dev":{"lane":"dev-sweeper","host":"local","path":"/x/dev-sweeper","state":"asleep","state":"running"}}}'; do
  printf '%s\n' "${c#*|}" > "$CM_HOME/ledger.json"
  check "roster: ledger gate (${c%%|*}): roster untouched, exit 1, the reason said" '! "$SCRIPTS/roster.sh" 2>"$ROOT/roster.err" && cmp -s "$R" "$ROOT/roster.before" && grep -Eq "cannot be read|unreadable" "$ROOT/roster.err"'
done
MUTRO="$ROOT/mut-roster"; mkdir -p "$MUTRO" && cp -R "$SCRIPTS"/. "$MUTRO"/ 2>/dev/null
sed -i.bak 's/^if ! GATE_WHY="\$(cm_workers_gate "\$LEDGER")"; then$/if false; then/' "$MUTRO/roster.sh"
if ! cmp -s "$SCRIPTS/roster.sh" "$MUTRO/roster.sh"; then
  printf '%s\n' '{"workers":false}' > "$CM_HOME/ledger.json"
  check "roster: mutant with the gate off: workers false writes a roster again (caught)" '"$MUTRO/roster.sh" >/dev/null 2>&1; ! cmp -s "$R" "$ROOT/roster.before"'
  cp "$ROOT/roster.before" "$R"
else check "roster: mutant: the sed matches roster.sh" "no" "yes"; fi
echo not-json > "$CM_HOME/ledger.json"   # the state the sections below were written against

echo "--- resume with a missing roster"
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T08:00:00Z",
 "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running"}}}
J
rm -f "$R"; : > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
OUT="$("$SCRIPTS/resume.sh" 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
check "missing roster: rewritten from ledger, then resumed" '[ -s "$R" ] && has_line "dev-sweeper +dead +claude --continue --model sonnet, nudged \(#4612\)"'
rm -f "$R" "$CM_HOME/ledger.json"; : > "$STUB/calls.log"
check "no roster and no ledger: exit 1, no plugly call" '! "$SCRIPTS/resume.sh" >/dev/null 2>&1 && [ ! -s "$STUB/calls.log" ]'

echo "--- stale roster: a worker the ledger retired is not resumed"
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running"},
             "w-ret": {"lane": "ghost-retired", "host": "local", "path": "/x/blind-lane", "state": "retired"}}}
J
{ row dev-sweeper local /x/dev-sweeper "#4612 calendar export"; row ghost-retired local /x/blind-lane "#4708 retired"; } > "$R"
touch -d '2 hours ago' "$R" 2>/dev/null || touch -t 202610130600 "$R"
: > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
OUT="$("$SCRIPTS/resume.sh" 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
check "stale roster rewritten: retired worker left out" '! has_line "ghost-retired" && has_line "dev-sweeper +dead"'
check "retired worker's tree got no create or send"   '! printf "%s\n" "$CALLS" | grep -E "^terminal (create|send)" | grep -q "blind-lane"'

echo "--- roster.sh: a row with a field of the wrong type is left out and named"
# a host or an agent that is a list is not text: roster.sh must not pass the row on (a reader further on would join the list into text and read it as a plain host or agent)
for FRAG in '"host":["local"],"agent":"claude"' '"host":"local","agent":["claude"]' '"host":"local","agent":"claude","standing":"true"' '"host":"local","agent":"claude"'; do
cat > "$CM_HOME/ledger.json" <<J
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-bad": {"lane": "bad-lane", "path": "/x/bad-lane", "task": "#1 bad", "state": "running", $FRAG},
             "w-ok": {"lane": "ok-lane", "host": "local", "agent": "claude", "path": "/x/ok-lane", "task": "#2 ok", "state": "running"}}}
J
RO="$("$SCRIPTS/roster.sh" --stdout 2>"$ROOT/roster.err")"
if [ "$FRAG" = '"host":"local","agent":"claude"' ]; then
  check "roster control (plain host and agent): the row is listed and nothing is named" 'printf "%s\n" "$RO" | grep -q "bad-lane" && printf "%s\n" "$RO" | grep -q "ok-lane" && ! grep -q "wrong type" "$ROOT/roster.err"'
else
  check "roster: a row with $FRAG is left out, its neighbour is listed, the row is named" '! printf "%s\n" "$RO" | grep -q "bad-lane" && printf "%s\n" "$RO" | grep -q "ok-lane" && grep -q "left out of the roster.*w-bad" "$ROOT/roster.err"'
fi
done

echo "--- one row only (what the tick's standing-dead uses)"
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running"},
             "w-menu": {"lane": "menu-lane", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/menu-lane", "task": "#4702 menu", "lastComment": "cm:running"}}}
J
: > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
OUT="$("$SCRIPTS/resume.sh" --path /x/dev-sweeper/ 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
check "--path: only that row is acted on"            '[ "$(creates)" = 1 ] && has_line "dev-sweeper +dead" && ! has_line "menu-lane"'
OUT="$("$SCRIPTS/resume.sh" --lane no-such-lane 2>/dev/null)"
check "--lane with no match: nothing to resume, exit 5" '"$SCRIPTS/resume.sh" --lane no-such-lane >/dev/null 2>&1; [ $? = 5 ]'

echo "--- fail closed on the process check, truncated census, host filter, budget"
echo '{"ok":true,"result":{"worktrees":[],"truncated":true}}' > "$STUB/ps-bigbox.json"
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running"},
             "w-rem": {"lane": "remote-lane", "host": "remote-1", "agent": "claude", "model": "sonnet", "path": "/y/remote-dead", "task": "#4704 remote", "lastComment": "cm:running"},
             "w-big": {"lane": "big-lane", "host": "bigbox", "agent": "claude", "path": "/z/big", "task": "far away", "lastComment": "cm:running"}}}
J
: > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
OUT="$(CM_TEST_CLAUDE_CWDS_CMD=false "$SCRIPTS/resume.sh" --host local 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
check "process check cannot run: local dead row is unknown, no create" 'has_line "dev-sweeper +unknown +process check unavailable" && [ "$(creates)" = 0 ]'
OUT="$("$SCRIPTS/resume.sh" --host bigbox 2>/dev/null)"
check "truncated census: unknown, not missing"       'has_line "big-lane +unknown +census truncated" && ! has_line "^ask Owner"'
: > "$STUB/calls.log"
OUT="$("$SCRIPTS/resume.sh" --host remote-1 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
check "--host: only that host's row is acted on"     'has_line "remote-lane +dead" && ! has_line "dev-sweeper" && [ "$(creates)" = 1 ]'
: > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
OUT="$(CM_RESUME_BUDGET_S=-1 "$SCRIPTS/resume.sh" --host local 2>/dev/null)"
# shellcheck disable=SC2034  # BRC is read inside the eval-ed check below
BRC=$?
CALLS="$(cat "$STUB/calls.log")"
check "run budget used: dead row deferred, no create, exit 6 (run again)" 'has_line "dev-sweeper +deferred +run budget used" && [ "$(creates)" = 0 ] && [ "$BRC" = 6 ]'

jq --arg p "$PROCWT" '.workers["w-proc"] = {lane: "proc-lane", host: "local", agent: "claude", path: $p, task: "real process", lastComment: "cm:running"}' "$CM_HOME/ledger.json" > "$CM_HOME/ledger.tmp" && mv "$CM_HOME/ledger.tmp" "$CM_HOME/ledger.json"
: > "$STUB/calls.log"
OUT="$(env -u CM_TEST_CLAUDE_CWDS_CMD "$SCRIPTS/resume.sh" --lane proc-lane 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
check "real process check: a process named claude with its cwd in the worktree is live" 'has_line "proc-lane +live +left alone" && [ "$(creates)" = 0 ]'

echo "--- the respawn nudge carries the lane journal (standing lane agent only)"
# w-dev is the standing lane-a agent; w-wk is a worker the lane spawned (same lane name, not standing)
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "lane-a", "standing": true, "host": "local", "agent": "claude", "path": "/x/dev-sweeper", "task": "#13 report export", "lastComment": "cm:running"},
             "w-wk": {"lane": "lane-a", "host": "local", "agent": "claude", "path": "/x/idle-lane", "task": "#14 child task", "lastComment": "cm:running"}}}
J
rm -rf -- "${CM_HOME:?}/lanes"
"$SCRIPTS/lane-journal.sh" append lane-a 'relayed #12 to merge-ready; next: rebase and check ; ls | tee x && echo $(id) `id` "q"'
"$SCRIPTS/lane-journal.sh" append lane-a 'decided to keep the report export behind a flag'
jrun() { # jrun <path>: one resume run for that worktree, clean stub state
  : > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
  OUT="$("$SCRIPTS/resume.sh" --path "$1" 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
}
jrun /x/dev-sweeper
check "standing lane agent: the nudge carries the journal tail, oldest first, joined by //" 'line="$(printf "%s\n" "$CALLS" | grep "^terminal send" | grep "Your lane journal")"; [ -n "$line" ] && printf "%s" "$line" | grep -q "relayed #12 to merge-ready" && printf "%s" "$line" | grep -q "decided to keep the report export behind a flag" && printf "%s" "$line" | grep -q " // "'
check "journal text in the nudge is allow-listed: no metacharacter, quote, backtick or dollar" 'line="$(printf "%s\n" "$CALLS" | grep "^terminal send" | grep "Your lane journal")"; [ -n "$line" ] && ! printf "%s" "$line" | grep -q "[;|&<>\`$\"]"'
jrun /x/idle-lane
check "a worker the lane spawned (same lane name, not standing) gets no journal" '[ "$(sends)" = 1 ] && ! printf "%s\n" "$CALLS" | grep -q "Your lane journal"'
"$SCRIPTS/lane-journal.sh" append lane-a "OLDMARK $(printf 'filler %.0s' $(seq 1 140))"
"$SCRIPTS/lane-journal.sh" append lane-a "$(printf 'filler %.0s' $(seq 1 140)) NEWMARK"
jrun /x/dev-sweeper
check "a long journal: only the newest 1200 characters ride in the nudge (NEWMARK in, OLDMARK out)" 'line="$(printf "%s\n" "$CALLS" | grep "^terminal send" | grep NEWMARK)"; [ -n "$line" ] && ! printf "%s" "$line" | grep -q OLDMARK && [ "$(printf "%s" "$line" | sed "s/.*Your lane journal//" | wc -c)" -le 1400 ]'
rm -rf -- "${CM_HOME:?}/lanes"
jrun /x/dev-sweeper
check "no journal: the nudge is unchanged" '[ "$(sends)" = 1 ] && ! printf "%s\n" "$CALLS" | grep -q "Your lane journal"'
# a retired standing lane left a record at a path that is now another lane's worker: its journal is not that worker's
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-old": {"lane": "lane-a", "standing": true, "state": "gone", "host": "local", "agent": "claude", "path": "/x/idle-lane", "task": "old", "lastComment": "cm:done"},
             "w-new": {"lane": "lane-b", "host": "local", "agent": "claude", "path": "/x/idle-lane", "task": "#14 new tenant", "lastComment": "cm:running"}}}
J
"$SCRIPTS/lane-journal.sh" append lane-a 'PRIVATE note of the retired lane'
jrun /x/idle-lane
check "a gone standing record at a reused path: the new tenant gets no journal" '[ "$(sends)" = 1 ] && ! printf "%s\n" "$CALLS" | grep -q "PRIVATE note"'
# AT-B: the same record with its state damaged ("Gone", "gone ", false: not a known state): two rows answer at this path and one of them is
# unknown, so nothing is sent to the new tenant at all (fail closed, and so no journal either); a standing that is the text "true" still counts
# as standing for a running lane (control)
for bad in '"Gone"' '"gone "' false 7; do
  jq --argjson v "$bad" '.workers["w-old"].state = $v' "$CM_HOME/ledger.json" > "$CM_HOME/ledger.t" && mv "$CM_HOME/ledger.t" "$CM_HOME/ledger.json"
  jrun /x/idle-lane
  check "AT-B old record state $bad at a reused path: left alone (unknown state, or an unreadable row), nothing sent, no journal" 'has_line "lane-b +(unknown|held) +(the ledger state of this worktree is not a known state|the ledger cannot say which worker owns this worktree)" && [ "$(sends)" = 0 ] && ! printf "%s\n" "$CALLS" | grep -q "PRIVATE lane note"'
done
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "lane-a", "standing": "true", "host": "local", "agent": "claude", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running"}}}
J
jrun /x/dev-sweeper
# a standing of the wrong type (the text "true") is a row field of the wrong type: roster.sh leaves the row out of the resume list and names it, so nothing is created or sent
# (the typed boundary holds it; it is never read as "not standing" and never resumed on a guess)
check "AT-B a standing that is the text true is held with the row named, never resumed as a non-standing lane" '[ "$(creates)" = 0 ] && [ "$(sends)" = 0 ] && ! printf "%s\n" "$CALLS" | grep -q "Your lane journal"'
"$SCRIPTS/lane-journal.sh" append lane-a 'PRIVATE note of the retired lane'
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-old": {"lane": "lane-a", "standing": true, "state": "gone", "host": "local", "agent": "claude", "path": "/x/idle-lane", "task": "old", "lastComment": "cm:done"},
             "w-new": {"lane": "lane-b", "host": "local", "agent": "claude", "path": "/x/idle-lane", "task": "#14 new tenant", "lastComment": "cm:running"}}}
J
rm -rf -- "${CM_HOME:?}/lanes"
# a standing row with no lane name must not fall back to its worker id (a worker id is not a lane name)
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-nolane": {"standing": true, "host": "local", "agent": "claude", "path": "/x/idle-lane", "task": "#14 no lane", "lastComment": "cm:running"}}}
J
"$SCRIPTS/lane-journal.sh" append w-nolane 'note under the worker id'
jrun /x/idle-lane
check "a standing row with no lane name gets no journal (no fallback to the worker id)" '[ "$(sends)" = 1 ] && ! printf "%s\n" "$CALLS" | grep -q "note under the worker id"'
rm -rf -- "${CM_HOME:?}/lanes"
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-rem": {"lane": "remote-lane", "standing": true, "host": "remote-1", "agent": "claude", "path": "/y/remote-dead", "task": "#15 remote", "lastComment": "cm:running"}}}
J
"$SCRIPTS/lane-journal.sh" append remote-lane 'a note written on this host'
jrun /y/remote-dead
check "a standing agent on another host is nudged but gets no journal (its journal lives on that host)" '[ "$(sends)" = 1 ] && ! printf "%s\n" "$CALLS" | grep -q "Your lane journal"'
rm -rf -- "${CM_HOME:?}/lanes"

# a lead put to sleep after the census is not revived: the re-check reads the ledger row again
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running", "state": "running"}}}
J
: > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"; echo '"asleep"' > "$STUB/flip-asleep"
OUT="$("$SCRIPTS/resume.sh" --lane dev-sweeper 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
rm -f "$STUB/flip-asleep"; rm -rf -- "${CM_HOME:?}/resume.lock"
check "asleep since the census: skipped, no terminal created" 'has_line "dev-sweeper +asleep +put to sleep since the census" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ]'
# The row is damaged after the census ("Asleep", "asleep ", false, 7: a near miss or a wrong type of asleep): the re-check reads it as
# not-known, so nothing is created and nothing is sent (a lead put to sleep on purpose is never revived by a typo). Control: "running" proceeds.
for bad in '"Asleep"' '"asleep "' false 7 '"Parked"' running; do
  cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running", "state": "running"}}}
J
  : > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
  case "$bad" in running) printf '"running"' > "$STUB/flip-asleep" ;; *) printf '%s' "$bad" > "$STUB/flip-asleep" ;; esac
  OUT="$("$SCRIPTS/resume.sh" --lane dev-sweeper 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
  rm -f "$STUB/flip-asleep"; rm -rf -- "${CM_HOME:?}/resume.lock"
  if [ "$bad" = running ]; then
    check "control: state running at the re-check proceeds (a terminal is created)" '[ "$(creates)" = 1 ]'
  else
    check "state $bad at the re-check: unknown, no terminal created, nothing sent" 'has_line "dev-sweeper +unknown +the ledger state of this worktree is not a known state" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ]'
  fi
done
# Hidden rows: the row is damaged after the census in a way that hides it from the path match (the whole row false, its path false, its host
# a number or blank, a second row that is not an object, workers not an object): "no row" is never read as "not asleep", so nothing is created.
# Control: an intact ledger at the re-check proceeds.
for flip in '.workers["w-dev"] = false' '.workers["w-dev"].path = false' '.workers["w-dev"].host = 7' '.workers["w-dev"].host = ""' '.workers["w-ghost"] = null' '.workers = false' '.workers["w-dev"].path = "  "' 'del(.workers["w-ghost"])'; do
  cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running", "state": "running"}}}
J
  : > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
  printf '%s' "$flip" > "$STUB/flip-jq"
  OUT="$("$SCRIPTS/resume.sh" --lane dev-sweeper 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
  rm -f "$STUB/flip-jq"; rm -rf -- "${CM_HOME:?}/resume.lock"
  case "$flip" in
    'del('*) check "hidden row control: an intact ledger at the re-check proceeds ($flip)" '[ "$(creates)" = 1 ]' ;;
    *) check "hidden row re-check ($flip): unknown, no terminal created, nothing sent" '[ "$(creates)" = 0 ] && [ "$(sends)" = 0 ] && has_line "dev-sweeper +unknown +the ledger (holds a worker row that cannot be read|state of this worktree is not a known state|unreadable|cannot be read at the re-check)"' ;;
  esac
done
# The ledger file is damaged after the census so that it is not ONE object with a worker map and no repeated key: `null`, workers false or a list, and a row that writes
# state twice ("asleep" first, "running" last: jq keeps the last). The re-check used to count "0 0 0" and the resume went on. Now it holds: no terminal created, nothing sent. The same damage
# BEFORE the run is held by roster.sh (cm_workers_gate), then by the re-check. Mutant: both gates off and every one of them resumes again.
RAWBASE='{"updatedAt": "2026-10-13T09:00:00Z", "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running", "state": "asleep", "state": "running"}}}'
rawcase() { # <label> <raw ledger text for the re-check, or - for none> <ledger text before the run, or ->  [script dir]
  if [ "$3" = - ]; then printf '%s\n' '{"updatedAt": "2026-10-13T09:00:00Z", "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running", "state": "running"}}}' > "$CM_HOME/ledger.json"
  else printf '%s\n' "$3" > "$CM_HOME/ledger.json"; fi
  : > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
  if [ "$2" != - ]; then printf '%s\n' "$2" > "$STUB/flip-raw"; fi
  OUT="$("${4:-$SCRIPTS}/resume.sh" --lane dev-sweeper 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
  rm -f "$STUB/flip-raw"; rm -rf -- "${CM_HOME:?}/resume.lock"
}
for c in 'ledger null at the re-check|null|-' 'workers false at the re-check|{"workers":false}|-' 'workers [] at the re-check|{"workers":[]}|-' \
         'a repeated state key at the re-check|'"$RAWBASE"'|-' 'ledger null before the run|-|null' 'a repeated state key before the run|-|'"$RAWBASE"; do
  IFS='|' read -r rl rraw rpre <<<"$c"
  rawcase "$rl" "$rraw" "$rpre"
  check "$rl: held or unknown, no terminal created, nothing sent" '[ "$(creates)" = 0 ] && [ "$(sends)" = 0 ] && has_line "dev-sweeper +(unknown|held) "' 
done
rawcase ctl - -
check "control: an intact ledger is resumed (a terminal is created)" '[ "$(creates)" = 1 ]'
MUTR="$ROOT/mut-resume"; mkdir -p "$MUTR" && cp -R "$SCRIPTS"/. "$MUTR"/ 2>/dev/null
sed -i.bak 's/^    if ! gwhy="\$(cm_workers_gate "\$LEDGER")"; then /    if false; then /' "$MUTR/resume.sh"
if ! cmp -s "$SCRIPTS/resume.sh" "$MUTR/resume.sh"; then
  for c in 'ledger null at the re-check|null|-' 'a repeated state key at the re-check|'"$RAWBASE"'|-' 'ledger null before the run|-|null' 'a repeated state key before the run|-|'"$RAWBASE"; do
    IFS='|' read -r rl rraw rpre <<<"$c"
    rawcase "m $rl" "$rraw" "$rpre" "$MUTR"
    check "mutant with both ledger gates off: $rl resumes again (caught)" '[ "$(creates)" = 1 ]'
  done
else check "mutant: the sed matches resume.sh" "no" "yes"; fi
# A ledger of ZERO bytes is a ledger that cannot be read, never "no ledger". `[ -s ]` read it as missing, so the lane resumed from the roster (creates=1, sends=1). Held now: no terminal created, nothing sent. Both moments: the file is empty before the run, and it is emptied
# between the census and the create. An intact run goes first so the roster exists (the harm needs one).
zbrun() { # <pre|re> [script dir]
  local dir="${2:-$SCRIPTS}"
  rawcase "zb prime" - - "$dir"
  : > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"
  if [ "$1" = pre ]; then : > "$CM_HOME/ledger.json"; else : > "$STUB/flip-raw"; fi
  OUT="$("$dir/resume.sh" --lane dev-sweeper 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
  rm -f "$STUB/flip-raw"; rm -rf -- "${CM_HOME:?}/resume.lock"
}
for zm in pre re; do
  zbrun "$zm"
  check "a zero-byte ledger ($zm): held or unknown, no terminal created, nothing sent" '[ "$(creates)" = 0 ] && [ "$(sends)" = 0 ] && has_line "dev-sweeper +(unknown|held) "'
done
rawcase ctl - -
MUTZ="$ROOT/mut-zero"; mkdir -p "$MUTZ" && cp -R "$SCRIPTS"/. "$MUTZ"/ 2>/dev/null
sed -i.bak 's/^if \[ -e "\$LEDGER" \]; then$/if [ -s "$LEDGER" ]; then/; s/^  if \[ -e "\$LEDGER" \]; then$/  if [ -s "$LEDGER" ]; then/' "$MUTZ/resume.sh"
if ! cmp -s "$SCRIPTS/resume.sh" "$MUTZ/resume.sh"; then
  for zm in pre re; do
    zbrun "$zm" "$MUTZ"
    check "mutant with -s back at the re-check: a zero-byte ledger ($zm) resumes again, a terminal is created" '[ "$(creates)" = 1 ]'
  done
  rawcase ctl - - "$MUTZ"
else check "mutant: the sed edit matches resume.sh" "no" "yes"; fi
# A lead whose state is a near miss ("Asleep") is left out of the roster on purpose; run the way the tick runs it (--host --path) the
# empty filter names the unknown state and never says "respawn by hand"
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "sonnet", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running", "state": "Asleep", "standing": true}}}
J
: > "$STUB/calls.log"; rm -rf -- "${CM_HOME:?}/resume.attempts"
O3OUT="$("$SCRIPTS/resume.sh" --host local --path /x/dev-sweeper 2>&1)"; O3RC=$?; CALLS="$(cat "$STUB/calls.log")"
check "O3 an unknown-state lead, the tick filter: exit 5, names the unknown state, no respawn advice, nothing created" '[ "$O3RC" = 5 ] && printf "%s" "$O3OUT" | grep -q "not a known state" && ! printf "%s" "$O3OUT" | grep -q "respawn by hand" && [ "$(creates)" = 0 ]'
sed -i.bak 's/"state": "Asleep"/"state": "asleep"/' "$CM_HOME/ledger.json"
O3OUT="$("$SCRIPTS/resume.sh" --host local --path /x/dev-sweeper 2>&1)"; O3RC=$?
check "O3 a lead put to sleep, the tick filter: exit 5, says asleep, no respawn advice" '[ "$O3RC" = 5 ] && printf "%s" "$O3OUT" | grep -q "put to sleep" && ! printf "%s" "$O3OUT" | grep -q "respawn by hand"'
sed -i.bak 's/"state": "asleep"/"state": "parked"/' "$CM_HOME/ledger.json"
O3OUT="$("$SCRIPTS/resume.sh" --host local --path /x/dev-sweeper 2>&1)"; O3RC=$?
check "O3 a parked lead, the tick filter: exit 5, says parked, no respawn advice, nothing created" '[ "$O3RC" = 5 ] && printf "%s" "$O3OUT" | grep -q "parked on purpose" && ! printf "%s" "$O3OUT" | grep -q "respawn by hand" && [ "$(creates)" = 0 ]'
sed -i.bak 's/"state": "parked"/"state": "running"/' "$CM_HOME/ledger.json"
O3OUT="$("$SCRIPTS/resume.sh" --host local --path /nowhere/else 2>&1)"; O3RC=$?
check "O3 control: a filter that matches no ledger row keeps the old line" '[ "$O3RC" = 5 ] && printf "%s" "$O3OUT" | grep -q "respawn by hand"'


echo "--- lock ownership is checked again right before a create"
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-10-13T09:00:00Z",
 "workers": {"w-dev": {"lane": "dev-sweeper", "host": "local", "agent": "claude", "model": "--dangerously-skip-permissions", "path": "/x/dev-sweeper", "task": "#4612 calendar export", "lastComment": "cm:running"}}}
J
: > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-*; rm -rf -- "${CM_HOME:?}/resume.attempts"; touch "$STUB/steal-lock"
OUT="$("$SCRIPTS/resume.sh" --lane dev-sweeper 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
rm -f "$STUB/steal-lock"; rm -rf -- "${CM_HOME:?}/resume.lock"
check "lock taken over after the census: unknown, no create" 'has_line "dev-sweeper +unknown +lost the resume lock" && [ "$(creates)" = 0 ]'
OUT="$("$SCRIPTS/resume.sh" --dry-run --lane dev-sweeper 2>/dev/null)"
check "a model value starting with a dash is not passed to claude" '! has_line "--model" && has_line "dev-sweeper +dead +would claude --continue, nudge"'
env -u CM_TEST "$SCRIPTS/resume.sh" --dry-run --lane dev-sweeper > /dev/null 2> "$ROOT/gate.err"
check "process-check override is ignored without CM_TEST=1"  'grep -q "ignored (it needs CM_TEST=1)" "$ROOT/gate.err"'

echo "--- lock"
mkdir "$CM_HOME/resume.lock"; echo "$$" > "$CM_HOME/resume.lock/pid"
: > "$STUB/calls.log"
check "live lock holder: exit 4, no plugly call"       '"$SCRIPTS/resume.sh" >/dev/null 2>&1; [ $? = 4 ] && [ ! -s "$STUB/calls.log" ]'
echo 999999 > "$CM_HOME/resume.lock/pid"
check "stale lock reclaimed, run proceeds, lock released" '"$SCRIPTS/resume.sh" >/dev/null 2>&1; [ ! -d "$CM_HOME/resume.lock" ]'

echo "--- live count from terminal identity and live states, not from agents[] history"
# agents[] keeps every past session of a worktree (a real one held 12, all `done`, with 2 terminals open). A terminal counts as an
# agent only with a non-empty agentIdentity; a bare shell (claude exited) is dead. Counted: the larger of identified terminals of the
# worktree and live-state top-level agents[] paneKeys. Each lane below has its own worktree, ledger row and terminal list.
hist() { jq -cn --argjson n "$1" --arg s "$2" '[range(0; $n) | {paneKey: "hist\(.)", parentPaneKey: null, state: $s}]'; }
lps() { # lps <path> <liveTerminalCount> <agents-json>
  jq -cn --arg p "$1" --argjson t "$2" --argjson a "$3" '{worktreeId: "wt-\($p | split("/") | last)", path: $p, liveTerminalCount: $t, agents: $a}'; }
trow() { # trow <worktree-path> <handle> <agentIdentity or null>
  jq -cn --arg p "$1" --arg h "$2" --arg i "$3" '{handle: $h, worktreeId: "wt-\($p | split("/") | last)", worktreePath: $p, tabId: "tab-\($h)", leafId: "leaf0", agentIdentity: (if $i == "null" then null else $i end)}'; }
{
  lps /z/shell-only 1 "$(hist 12 'done')"          # claude exited: old done entries + one open bare shell
  lps /z/hist-one 2 "$(hist 12 'done')"            # 12 done entries, one real agent terminal and one shell
  lps /z/two-term 2 "$(hist 12 'done')"            # 12 done entries, two real agent terminals
  lps /z/nolist 1 "$(hist 3 'done')"               # shell only, but the terminal list cannot be read
  lps /z/ent-only 1 "$(hist 1 working)"            # a working entry, no terminal row for it at all
  lps /z/other-tree 1 "$(hist 3 'done')"           # bare shell here; the identified terminal belongs to another worktree
  lps /z/by-path 1 "$(hist 3 'done')"              # identified terminal has no worktreeId, only an un-normalised path
  lps /z/zero-ltc 0 "$(hist 4 'done')"             # Plugly says no terminal is open: dead without needing the list
  lps /z/late-term 1 "$(hist 3 'done')"            # bare shell at the census; an identified terminal shows up before the re-check
  lps /z/no-row 1 "$(hist 3 'done')"               # a terminal is open, but no list row names this worktree
  lps /z/no-row-proc 1 "$(hist 3 'done')"          # the same, and a claude process owns the cwd
  lps /z/refused 0 "$(hist 1 'done')"              # dead if read here: only a lane on another host, whose selector is refused
} | jq -s '{ok: true, result: {worktrees: ., totalCount: length}}' > "$STUB/ps-local.json"
rm -f "$STUB/ps-local.late.json"
{
  trow /z/shell-only s1 null
  trow /z/hist-one a1 claude; trow /z/hist-one s1 null
  trow /z/two-term a1 claude; trow /z/two-term a2 claude
  trow /z/nolist s1 null
  trow /z/other-tree s1 null; trow /z/elsewhere a-elsewhere claude
  jq -cn '{handle: "p1", worktreePath: "/z/./by-path/", tabId: "tab-p1", leafId: "leaf0", agentIdentity: "claude"}'
  trow /z/late-term s1 null
  jq -cn '{handle: "r1", tabId: "tab-r1", leafId: "leaf0", agentIdentity: null}'   # a row with no worktree fields (another list shape)
} | jq -s '{ok: true, result: {totalCount: length, terminals: .}}' > "$STUB/terms-local.json"
jq -c --argjson r "$(trow /z/late-term a-late claude)" '.result.terminals += [$r] | .result.totalCount += 1' "$STUB/terms-local.json" > "$STUB/terms-local.late.json"
# a remote host with the same shape: an open terminal, no list row for the worktree, no process backstop there
lps /w/no-row-r 1 "$(hist 3 'done')" | jq -s '{ok: true, result: {worktrees: ., totalCount: length}}' > "$STUB/ps-remote-2.json"
jq -cn '{ok: true, result: {totalCount: 1, terminals: [{handle: "r2", tabId: "tab-r2", leafId: "leaf0", agentIdentity: null}]}}' > "$STUB/terms-remote-2.json"
: > "$STUB/cwds.txt"
cat > "$CM_HOME/ledger.json" <<'J'
{"updatedAt": "2026-11-19T06:00:00Z",
 "workers": {
  "w-shell":  {"lane": "shell-only", "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/shell-only", "task": "#9001 shell only", "lastComment": "cm:running"},
  "w-hist":   {"lane": "hist-one",   "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/hist-one",   "task": "#9002 history", "lastComment": "cm:running"},
  "w-two":    {"lane": "two-term",   "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/two-term",   "task": "#9003 two", "lastComment": "cm:running"},
  "w-nolist": {"lane": "nolist",     "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/nolist",     "task": "#9004 nolist", "lastComment": "cm:running"},
  "w-ent":    {"lane": "ent-only",   "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/ent-only",   "task": "#9005 entry", "lastComment": "cm:running"},
  "w-other":  {"lane": "other-tree", "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/other-tree", "task": "#9006 other", "lastComment": "cm:running"},
  "w-path":   {"lane": "by-path",    "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/by-path",    "task": "#9007 path", "lastComment": "cm:running"},
  "w-zero":   {"lane": "zero-ltc",   "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/zero-ltc",   "task": "#9008 zero", "lastComment": "cm:running"},
  "w-late":   {"lane": "late-term",  "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/late-term",  "task": "#9009 late", "lastComment": "cm:running"},
  "w-norow":  {"lane": "no-row",     "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/no-row",     "task": "#9010 no row", "lastComment": "cm:running"},
  "w-norowp": {"lane": "no-row-proc", "host": "local", "agent": "claude", "model": "sonnet", "path": "/z/no-row-proc", "task": "#9011 no row proc", "lastComment": "cm:running"},
  "w-norowr": {"lane": "no-row-r",   "host": "remote-2", "agent": "claude", "model": "sonnet", "path": "/w/no-row-r", "task": "#9012 no row remote", "lastComment": "cm:running"},
  "w-refused": {"lane": "refused",   "host": "refused-host", "agent": "claude", "model": "sonnet", "path": "/z/refused", "task": "#9013 refused", "lastComment": "cm:running"}}}
J
rm -f "$CM_HOME/roster.yaml"
lrun() { # lrun <lane>: one resume run for that lane, clean stub state
  : > "$STUB/calls.log"; rm -f -- "${STUB:?}"/handle-* "${STUB:?}/n" "${STUB:?}"/pscount-* "${STUB:?}"/tlcount-*; rm -rf -- "${CM_HOME:?}/resume.attempts" "${CM_HOME:?}/resume.lock"
  OUT="$("$SCRIPTS/resume.sh" --lane "$1" 2>/dev/null)"; RC=$?; CALLS="$(cat "$STUB/calls.log")"
}
lrun shell-only
check "(1) shell-only: terminal agentIdentity null, 3+ old done entries: dead, resumed, nudged, no ask" 'has_line "shell-only +dead +claude --continue --model sonnet, nudged \(#9001\)" && [ "$(creates)" = 1 ] && [ "$(sends)" = 1 ] && ! has_line "^ask Owner" && [ "$RC" = 0 ]'
lrun hist-one
check "(2) 12 done entries + one identified terminal (+ a shell): exactly 1 live agent, left alone, no ask" 'has_line "hist-one +live +left alone" && ! has_line "duplicate" && ! has_line "^ask Owner" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ]'
lrun two-term
check "(3) two identified terminals: 2 live agents, duplicate, ask raised, nothing sent" 'has_line "two-term +duplicate +sent to neither" && has_line "^ask Owner: two-term: 2 live agents" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ] && [ "$RC" = 3 ]'
mv "$STUB/terms-local.json" "$STUB/terms-local.keep"
lrun nolist
check "(4a) terminal list cannot be read (CLI fails): unknown, left alone, nothing created or sent" 'has_line "nolist +unknown +live count unreadable, left alone" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ] && [ "$RC" = 3 ]'
lrun zero-ltc
check "(4b) unreadable list, liveTerminalCount 0 (Plugly: nothing open): still dead and resumed, the list is not needed" 'has_line "zero-ltc +dead +claude --continue --model sonnet, nudged \(#9008\)" && [ "$(creates)" = 1 ]'
echo 'this is not json' > "$STUB/terms-local.json"
lrun nolist
check "(4c) malformed terminal list: unknown, left alone" 'has_line "nolist +unknown +live count unreadable, left alone" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ]'
echo '{"ok":true,"result":{"terminals":[],"truncated":true}}' > "$STUB/terms-local.json"
lrun nolist
check "(4d) terminal list cut off (truncated): unknown, not 'fewer terminals'" 'has_line "nolist +unknown +live count unreadable, left alone" && [ "$(creates)" = 0 ]'
echo '{"ok":true,"result":{"terminals":[],"totalCount":9}}' > "$STUB/terms-local.json"
lrun nolist
check "(4e) terminal list with totalCount above its rows: unknown" 'has_line "nolist +unknown +live count unreadable, left alone" && [ "$(creates)" = 0 ]'
echo '{"ok":true,"result":{"terminals":["not-an-object"]}}' > "$STUB/terms-local.json"
lrun nolist
check "(4f) terminal list holding a row that is not an object: unknown" 'has_line "nolist +unknown +live count unreadable, left alone" && [ "$(creates)" = 0 ]'
mv "$STUB/terms-local.keep" "$STUB/terms-local.json"
lrun ent-only
check "(5) live-state (working) entry with no terminal row: still 1 live agent, never respawned on doubt" 'has_line "ent-only +live +left alone" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ]'
lrun other-tree
check "(6) an identified terminal of ANOTHER worktree does not make this bare-shell lane live" 'has_line "other-tree +dead +claude --continue --model sonnet, nudged \(#9006\)" && [ "$(creates)" = 1 ]'
lrun by-path
check "(7) terminal row with no worktreeId is matched by normalised path (/z/./by-path/): live" 'has_line "by-path +live +left alone" && [ "$(creates)" = 0 ]'
lrun late-term
check "(9) identified terminal appears after the census: the re-check reads a fresh list, live agent appeared, no create" 'has_line "late-term +live +live agent appeared since the census, left alone" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ] && [ "$(printf "%s\n" "$CALLS" | grep -c "^terminal list")" = 2 ]'
# liveTerminalCount 1, only done entries, no terminal row matched to the worktree (a stale count after a reboot, a row
# with no worktree fields): the local process backstop decides; a remote host has none, so it stays unknown with a
# distinct line and an ask, never resumed
lrun no-row
check "(10a) local, no row matched, no claude process: dead and resumed (the process backstop)" 'has_line "no-row +dead +claude --continue --model sonnet, nudged \(#9010\)" && [ "$(creates)" = 1 ] && [ "$(sends)" = 1 ]'
printf '%s\n' /z/no-row-proc > "$STUB/cwds.txt"
lrun no-row-proc
check "(10b) local, no row matched, a claude process in the worktree: live, no create" 'has_line "no-row-proc +live +left alone" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ]'
: > "$STUB/cwds.txt"
lrun no-row-r
check "(10c) remote, no row matched: unknown, terminal count 1 but no listed row (stale count?), an ask, nothing created" 'has_line "no-row-r +unknown +terminal count 1 but no listed row \(stale count\?\), left alone, never resumed on it" && has_line "^ask Owner: no-row-r: unknown: terminal count 1 but no listed row \(stale count\?\) on remote-2; check the lane by hand" && [ "$(creates)" = 0 ] && [ "$(sends)" = 0 ] && [ "$RC" = 3 ]'
# the fetch is once per host even over a many-row run
rm -f -- "${STUB:?}"/tlcount-*
: > "$STUB/calls.log"; rm -rf -- "${CM_HOME:?}/resume.attempts" "${CM_HOME:?}/resume.lock"
OUT="$("$SCRIPTS/resume.sh" --dry-run 2>/dev/null)"; CALLS="$(cat "$STUB/calls.log")"
NLOCAL="$(jq '[.workers[] | select((.host // "local") == "local")] | length' "$CM_HOME/ledger.json")"
check "(8) $NLOCAL rows on the local host (counted from the fixture ledger): one local terminal list call in the census" '[ "$(printf "%s\n" "$CALLS" | grep "^terminal list" | grep -vc -- "--environment")" = 1 ]'

# (11) a refused host selector (cm_cli_host_into fails for the host) must never fall back to the local host: the lane is
# unknown, and no worktree ps and no terminal create runs, though the local census holds a dead worktree at its path.
# The selector fails here only through a stubbed cm_cli_host_into in a copy of the scripts.
REF="$ROOT/scripts-refused"; rm -rf -- "$REF"; cp -R "$SCRIPTS" "$REF"
cat >> "$REF/lib.sh" <<'L'
eval "$(declare -f cm_cli_host_into | sed '1s/^cm_cli_host_into/_test_real_host_into/')"
cm_cli_host_into() { case "${2-}" in refused-host) eval "$1=()"; return 2 ;; esac; _test_real_host_into "$@"; }
L
: > "$STUB/calls.log"; rm -f -- "${STUB:?}"/pscount-* "${STUB:?}"/tlcount-*; rm -rf -- "${CM_HOME:?}/resume.attempts" "${CM_HOME:?}/resume.lock"
OUT="$("$REF/resume.sh" --lane refused 2>/dev/null)"; RC=$?; CALLS="$(cat "$STUB/calls.log")"
check "(11) refused host selector: unknown, no worktree ps, no terminal list, no terminal create" 'has_line "refused +unknown +host selector refused for refused-host, left alone" && ! printf "%s\n" "$CALLS" | grep -q "^worktree ps" && ! printf "%s\n" "$CALLS" | grep -q "^terminal" && [ "$RC" = 3 ]'
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
