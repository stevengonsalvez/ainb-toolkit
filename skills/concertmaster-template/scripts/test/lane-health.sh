#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose: they are eval-ed later
# lane-health.sh (test): behaviour tests for scripts/lane-health.sh, scripts/cm-status.sh, the asleep state in
# roster.sh, and the lead refusal in teardown.sh. Stubbed plugly CLI,
# stubbed ssh, hostname, uptime, last, journalctl, systemctl and curl, a fake /proc per host (CM_PROC_ROOT and
# CM_HEALTH_REMOTE_PROC_ROOT, CM_TEST=1), fake transcripts and a temp CM_HOME. Synthetic names only: lead-a, task-1,
# host-b. Covers: each status word, the reboot and preemption causes and hostEvents, a daemon restart, auto-resume once
# and verified (and never a second time), the settle wait, the lead teardown refusal, unknown-worker sleep and the
# lead-shaped unknown that is never slept, duplicate detection, alert dedup, the sleep and wake subcommands, roster.sh
# skipping asleep rows, lead mode (--lead, --line) and the cm-status view. Nothing outside the mktemp dir; no network.
#
#   scripts/test/lane-health.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE \
      CM_SSH_TARGET CM_LEDGER CM_IGNORE_UNTRACKED PLUGLY_CLI_COMMAND CM_HEALTH_SEND CM_PROJECT_ID
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-lane-health.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
for t in jq yq git; do command -v "$t" >/dev/null 2>&1 || { echo "missing dependency: $t" >&2; exit 1; }; done
export HOME="$ROOT/home" CM_HOME="$ROOT/cm" CM_TEST=1
STUB="$ROOT/stub"; BIN="$ROOT/bin"; P="$ROOT/proc"; PR="$ROOT/proc-b"; W="$ROOT/acme"; DEAD="$ROOT/dead"
PROJ="$HOME/.claude/projects"
mkdir -p "$HOME" "$CM_HOME/cache" "$STUB" "$BIN" "$P" "$PR" "$W" "$DEAD" "$PROJ"
export STUB P PR DEAD PROJ
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | head -n 40; }
check() { if (eval "$2"); then ok "$1"; else bad "$1" "${3:-}"; fi; }

# ---- config ---------------------------------------------------------------------------------------
cat > "$ROOT/config.yaml" <<EOF
schema: concertmaster.config/v1
project: { name: Acme, owner: { name: Owner, id: owner } }
github: { org: AcmeOrg, main_repo: acme-app }
schedule: { timezone: UTC, timezone_label: UTC }
worktrees: { path_match: "/acme/", self_name: concertmaster, plugly_repo: acme-app, never_touch: [other-thing] }
lanes:
  - { name: pr-sweeper, standing: true }
  - { name: lead-a, standing: true, model: claude-x-1-0 }
  - { name: lane-a, standing: false, model: claude-x-1-0 }   # the default lane of row(): a resume needs a model (lane_model)
messaging: { owner_digest: { adapter: none, to: self, send: "true" } }
spawn: { expected_model: claude-x-1-0, expected_effort: high }
health:
  settle_minutes: 5
  stuck_minutes: 30
  cloud: gce
  daemon_units: [plugly-serve.service]
  host_aliases:
    host-f: [vm-0-12]
    host-b: [ip-b-1]
hosts:
  per_host:
    host-e: { hostname: Alpha-Laptop-5 }
EOF
export CM_CONFIG="$ROOT/config.yaml"

# ---- fake processes -------------------------------------------------------------------------------
# mkproc <root> <pid> <ppid> <cwd> <environ-kv|""> <argv...>: a pid dir as the kernel writes it (a pty, state S)
cat > "$ROOT/fake.sh" <<'EOF'
mkproc() {
  local root="$1" pid="$2" ppid="$3" cwd="$4" env="$5" tty="${FAKE_TTY:-34816}"; shift 5
  case "${1##*/}" in plugly-serve|node) tty=0 ;; esac
  mkdir -p "$root/$pid"
  printf '%s (%s) S %s %s %s %s -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 0 1000 1\n' "$pid" "${1##*/}" "$ppid" "$pid" "$pid" "$tty" > "$root/$pid/stat"
  printf '%s\n' "${1##*/}" > "$root/$pid/comm"
  ln -sfn "$cwd" "$root/$pid/cwd"
  printf '%s\0' "$@" > "$root/$pid/cmdline"
  if [ -n "$env" ]; then printf 'HOME=/h\0%s\0' "$env" > "$root/$pid/environ"; else printf 'HOME=/h\0' > "$root/$pid/environ"; fi
}
munge() { printf '%s' "$1" | sed 's#[^A-Za-z0-9]#-#g'; }
isoz() { jq -nr --argjson t "$1" '$t | todate'; }   # portable: no GNU date -d
transcript() { # <worktree> <sid> <epoch>
  mkdir -p "$PROJ/$(munge "$1")"; : > "$PROJ/$(munge "$1")/$2.jsonl"
  touch -t "$(jq -nr --argjson t "$3" '$t | localtime | strflocaltime("%Y%m%d%H%M.%S")')" "$PROJ/$(munge "$1")/$2.jsonl"
}
EOF
# shellcheck source=/dev/null
. "$ROOT/fake.sh"
NOW="$(date +%s)"
export CM_NOW="$NOW"
setboot() { printf 'cpu 1 2 3\nbtime %s\n' "$2" > "$1/stat"; }   # <proc root> <epoch>
runtimes() { # the two daemons every fake agent hangs off
  mkproc "$1" 1000 1 / "" /opt/plugly/plugly-serve --port 1
  mkproc "$1" 2000 1 / "" node /opt/plugly/daemon.js
}
reset_world() {
  local d
  for d in "$P" "$PR"; do mv "$d" "$DEAD/w.$RANDOM$RANDOM" 2>/dev/null; mkdir -p "$d"; runtimes "$d"; done
  setboot "$P" $((NOW - 86400)); setboot "$PR" $((NOW - 86400))
  mv "$STUB" "$DEAD/s.$RANDOM$RANDOM"; mkdir -p "$STUB"; : > "$STUB/calls.log"
  mv "$CM_HOME" "$DEAD/c.$RANDOM$RANDOM"; mkdir -p "$CM_HOME/cache"
  mv "$PROJ" "$DEAD/p.$RANDOM$RANDOM"; mkdir -p "$PROJ"
  printf '{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"}]}}\n' > "$STUB/hosts.json"
}

# ---- stub CLI for plugly -------------------------------------------------------------------------
cat > "$BIN/plugly" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
. "$STUB/../fake.sh"
kind="$(basename "$0")"; host=local; cmd=""; handle=""; wt=""; comment=""
args=("$@"); i=0
while [ $i -lt ${#args[@]} ]; do
  case "${args[$i]}" in
    --environment) host="${args[$((i + 1))]}" ;;
    --command) cmd="${args[$((i + 1))]}" ;;
    --terminal) handle="${args[$((i + 1))]}" ;;
    --worktree) wt="${args[$((i + 1))]}" ;;
    --comment) comment="${args[$((i + 1))]}" ;;
  esac
  i=$((i + 1))
done
echo "$kind $1 $2 host=$host handle=$handle wt=$wt cmd=$cmd" >> "$STUB/calls.log"
case "$1 $2" in
  "host list") cat "$STUB/hosts.json" ;;
  "worktree list") if [ -f "$STUB/wl-$host.json" ]; then cat "$STUB/wl-$host.json"; else echo '{"ok":true,"result":{"worktrees":[]}}'; fi ;;
  "terminal read")
    [ -f "$STUB/pane-$handle.txt" ] || { echo '{"ok":false,"error":{"message":"no such terminal"}}'; exit 1; }
    jq -Rs '{ok:true, result:{terminal:{tail:(split("\n"))}}}' "$STUB/pane-$handle.txt"
    # a pane that can be read once (force-bypass-once): the next read finds no terminal
    [ ! -f "$STUB/pane-$handle.once" ] || { mv "$STUB/pane-$handle.txt" "$DEAD/o1.$RANDOM"; mv "$STUB/pane-$handle.once" "$DEAD/o2.$RANDOM"; } ;;
  "terminal create")
    [ ! -f "$STUB/create-fail" ] || { echo '{"ok":false}'; exit 1; }
    n=$(( $(cat "$STUB/seq" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB/seq"; h="term_new_$n"
    path="${wt#path:}"; sid="$(printf '%s\n' "$cmd" | sed -n 's/.*--resume \([^ ]*\).*/\1/p')"
    root="$P"; [ "$host" = local ] || root="$PR"
    ppid=1000; [ "$kind" = plugly ] && ppid=2000
    if [ ! -f "$STUB/resume-dies" ]; then
      # shellcheck disable=SC2086
      hv=PLUGLY_TERMINAL_HANDLE
      mkproc "$root" $((9000 + n)) "$ppid" "$path" "$hv=$h" $cmd
      transcript "$path" "$sid" "$(date +%s)"
      # another copy of the same session shows up while the resume is verified (dup-on-create)
      [ ! -f "$STUB/dup-on-create" ] || mkproc "$root" 101 "$ppid" "$path" "$hv=term_dup" claude --resume "$sid"
      if [ -f "$STUB/resume-menu" ]; then printf 'Do you trust the files in this folder?\n  1. Yes, proceed\n  2. No, exit\nEnter to confirm · Esc to cancel\n' > "$STUB/pane-$h.txt"
      elif [ -f "$STUB/force-bypass-error" ]; then printf 'API Error: 500 overloaded_error\n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n' > "$STUB/pane-$h.txt"
      elif [ -f "$STUB/force-bypass-once" ]; then printf '> \n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n' > "$STUB/pane-$h.txt"; : > "$STUB/pane-$h.once"
      elif [ -f "$STUB/settings-force-bypass" ]; then printf '> \n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n' > "$STUB/pane-$h.txt"   # a policy the flag cannot override
      else case " $cmd " in
        *" --dangerously-skip-permissions "*) printf '> \n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n' > "$STUB/pane-$h.txt" ;;
        # a user settings defaultMode of bypassPermissions: wins unless the command line names a mode itself
        *" --permission-mode "*) printf '> \n  ? for shortcuts\n' > "$STUB/pane-$h.txt" ;;
        *) if [ -f "$STUB/settings-default-bypass" ]; then printf '> \n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n' > "$STUB/pane-$h.txt"
           else printf '> \n  ? for shortcuts\n' > "$STUB/pane-$h.txt"; fi ;;
      esac; fi
    fi
    printf '{"ok":true,"result":{"terminal":{"handle":"%s"}}}\n' "$h" ;;
  "terminal close") echo '{"ok":true,"result":{"closed":true}}' ;;
  "worktree show")
    f="$STUB/wl-$host.json"
    case "$wt" in path:*) ;; *) echo '{"ok":false,"error":{"message":"stub: selector must be path:"}}'; exit 1 ;; esac
    jq -e --arg p "${wt#path:}" 'any(.result.worktrees[]; .path == $p)' "$f" >/dev/null 2>&1 || { echo '{"ok":false,"error":{"message":"no such worktree"}}'; exit 1; }
    jq --arg p "${wt#path:}" '{ok: true, result: {worktree: (.result.worktrees[] | select(.path == $p))}}' "$f" ;;
  "worktree set")
    f="$STUB/wl-$host.json"
    case "$wt" in path:*) ;; *) echo '{"ok":false,"error":{"message":"stub: selector must be path:"}}'; exit 1 ;; esac
    jq -e --arg p "${wt#path:}" 'any(.result.worktrees[]; .path == $p)' "$f" >/dev/null 2>&1 || { echo '{"ok":false,"error":{"message":"no such worktree"}}'; exit 1; }
    printf '%s' "$comment" > "$STUB/set-comment-$host.txt"
    jq --arg p "${wt#path:}" --arg c "$comment" '.result.worktrees |= map(if .path == $p then .comment = $c else . end)' "$f" > "$f.n" && mv "$f.n" "$f"
    echo '{"ok":true,"result":{}}' ;;
  *) echo '{"ok":false,"error":{"message":"stub: unhandled"}}'; exit 1 ;;
esac
EOF
chmod +x "$BIN/plugly"
cat > "$BIN/ssh" <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -o) shift 2 ;; --) shift; break ;; *) break ;; esac; done
t="$1"; shift
echo "ssh $t $*" >> "$STUB/calls.log"
# an ssh-down file may hold the message ssh prints (a stale name does not resolve, a stale host key fails)
[ ! -f "$STUB/ssh-down-$t" ] || { m="$(cat "$STUB/ssh-down-$t")"; echo "${m:-ssh: connect to host $t: Connection refused}" >&2; exit 255; }
# an answers file is what `hostname -s` prints there when that is not the ssh name
FAKE_HOST="$t" FAKE_ANSWER="$(cat "$STUB/answers-$t" 2>/dev/null)" exec bash -s
EOF
printf '#!/usr/bin/env bash\necho "${FAKE_ANSWER:-${FAKE_HOST:-testbox}}"\n' > "$BIN/hostname"
# uptime sleeps as long as $STUB/slow says (a probe on a loaded machine)
printf '#!/usr/bin/env bash\n[ ! -f "$STUB/slow" ] || { [ ! -f "$STUB/slow.log" ] || echo "$(date +%%s) start ${FAKE_HOST:-local}" >> "$STUB/slow.log"; sleep "$(cat "$STUB/slow")"; [ ! -f "$STUB/slow.log" ] || echo "$(date +%%s) end ${FAKE_HOST:-local}" >> "$STUB/slow.log"; }\necho "2026-11-11 10:27:00"\n' > "$BIN/uptime"
# timeout: the real one, unless $STUB/fake-142 asks for what the perl alarm fallback of cm_timeout exits with (SIGALRM)
REAL_TIMEOUT="$(command -v timeout || command -v gtimeout || true)"; export REAL_TIMEOUT
printf '#!/usr/bin/env bash\nif [ -f "$STUB/fake-142" ]; then cat >/dev/null 2>&1; exit 142; fi\nexec "$REAL_TIMEOUT" "$@"\n' > "$BIN/timeout"
printf '#!/usr/bin/env bash\necho "reboot   system boot  6.8.0 Wed Nov 11 10:27   still running"\necho "shutdown system down  6.8.0 Wed Nov 11 10:20"\n' > "$BIN/last"
printf '#!/usr/bin/env bash\ncat "$STUB/powerkey-${FAKE_HOST:-local}" 2>/dev/null; exit 0\n' > "$BIN/journalctl"
printf '#!/usr/bin/env bash\ncase "$*" in *preempted*) cat "$STUB/preempted-${FAKE_HOST:-local}" 2>/dev/null || echo FALSE ;; *provisioning-model*) echo SPOT ;; esac\n' > "$BIN/curl"
printf '#!/usr/bin/env bash\ncase "$*" in *ActiveEnterTimestamp*) cat "$STUB/daemon-${FAKE_HOST:-local}" 2>/dev/null ;; esac\nexit 0\n' > "$BIN/systemctl"
printf '#!/usr/bin/env bash\necho "kill $1" >> "$STUB/calls.log"\nr="$P"; [ -z "${FAKE_HOST:-}" ] || r="$PR"\nmv "$r/$1" "$DEAD/k.$1.$RANDOM" 2>/dev/null\n' > "$BIN/fakekill"
chmod +x "$BIN"/*
export PATH="$BIN:$PATH" PLUGLY_CLI_COMMAND="$BIN/plugly"
export CM_PROC_ROOT="$P" CM_HEALTH_REMOTE_PROC_ROOT="$PR" CM_HEALTH_KILL_CMD="$BIN/fakekill" CM_HEALTH_AGENT_BIN=/opt/claude/bin/claude
export CM_HEALTH_VERIFY_S=4 CM_HEALTH_POLL_S=1 CM_HEALTH_SEND='printf "%s|%s\n" {to} {text} >> "$STUB/sent.log"'
LH="$SCRIPTS/lane-health.sh"

# ledger <workers-json>: a fresh ledger with these workers
ledger() { jq -n --argjson w "$1" '{schema: "concertmaster.ledger/v1", workers: $w, hosts: {"host-b": {hostname: "host-b"}}}' > "$CM_HOME/ledger.json"; }
row() { # <path> <extra json>
  jq -nc --arg p "$1" --argjson x "${2:-{\}}" '{host: "local", path: $p, state: "running", standing: false, agent: "claude", lane: "lane-a"} + $x'
}
lhj() { "$LH" "$@" --json 2>"$ROOT/lh.err"; }
word() { jq -r --arg k "$2" '.sessions[] | select(.key == $k or .name == $k) | .word' <<<"$1"; }
meaning() { jq -r --arg k "$2" '.sessions[] | select(.key == $k or .name == $k) | .meaning // ""' <<<"$1"; }
creates() { grep -c 'terminal create' "$STUB/calls.log"; }
mkdir -p "$W/lead-a" "$W/task-1" "$W/task-2" "$W/task-3" "$W/task-4"
LEAD_A="$W/lead-a"; T1="$W/task-1"; T2="$W/task-2"; T3="$W/task-3"; T4="$W/task-4"
SID_A=aaaaaaaa-0000-4000-8000-000000000001; SID_1=11111111-0000-4000-8000-000000000001

echo "--- /cm-status must not cry wolf (probe timeout, host aliases, stale hosts, retired workers)"
wlrow() { jq -n --arg p "$1" --arg c "$2" '{ok: true, result: {worktrees: [{path: $p, comment: $c}]}}'; }   # $2 holds a literal \n
box() { printf '%s\n' "$1" | awk 'NR > 1 { if ($0 == "") exit; print }'; }   # the NEEDS A LOOK rows of a cm-status view
# (a) the local probe runs out: ONE host row, never one row per session. A loaded machine needs far more than 40 s
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}'),
         \"w-task-1\":$(row "$T1" '{"parent":"w-lead-a"}'),
         \"w-task-2\":$(row "$T2" '{"parent":"w-lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"; printf 'working\n  esc to interrupt\n' > "$STUB/pane-term_a.txt"
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_1.txt"
mkproc "$P" 103 1000 "$T2" "PLUGLY_TERMINAL_HANDLE=term_2" claude; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_2.txt"
transcript "$LEAD_A" "$SID_A" "$NOW"; transcript "$T1" "$SID_1" $((NOW - 3600)); transcript "$T2" bbbbbbbb-0000-4000-8000-000000000002 $((NOW - 3600))
echo 3 > "$STUB/slow"
OUT="$(CM_HEALTH_PROBE_S=1 lhj --all --no-write)"
check "(a) a probe that runs out marks the host timeout, with a plain hint" \
  '[ "$(jq -r ".hosts[] | select(.host == \"local\") | [.ok, .kind] | @tsv" <<<"$OUT")" = "$(printf "false\ttimeout")" ] && jq -r ".hosts[0].hint" <<<"$OUT" | grep -q "probe timed out: the machine is busy"' "$OUT"
V="$(CM_HEALTH_PROBE_S=1 "$SCRIPTS/cm-status.sh" 2>&1)"; VRC=$?
check "(a) cm-status: a timed-out local probe is ONE row in NEEDS A LOOK (3 sessions, 1 row), exit 3" \
  '[ "$VRC" = 3 ] && printf "%s\n" "$V" | head -n 1 | grep -q "^NEEDS A LOOK (1)$" && [ "$(box "$V" | wc -l)" = 1 ] && box "$V" | grep -q "^  local .*✗ down .*probe timed out.*; 3 sessions not checked" && ! box "$V" | grep -q "task-"' "$V"
check "(a) the timed-out sessions are counted under the host line, not listed" \
  'printf "%s\n" "$V" | grep -q "^  host offline: 3 sessions not checked (lead lead-a)" && ! printf "%s\n" "$V" | grep -qE "^ +(task-1|task-2) "' "$V"
# the same probe, the old 40 s ssh bound shrunk to 1 s: the probe has its own, longer bound, so it still answers
echo 2 > "$STUB/slow"
OUT="$(CM_HEALTH_SSH_S=1 lhj --all --no-write)"
check "(a) the probe is bounded by health.probe_seconds, not by the ssh bound: a slow probe still answers" \
  '[ "$(jq -r ".hosts[0].ok" <<<"$OUT")" = true ] && [ "$(word "$OUT" w-lead-a)" = running ] && [ "$(word "$OUT" w-task-1)" = idle ]' "$(jq -c '[.hosts[] | [.host, .ok, .error]], [.sessions[] | [.name, .word, .meaning]]' <<<"$OUT")"
rm -f "$STUB/slow"

# (c) + (d) + (4): stale hosts, done and retired workers
reset_world
mkdir -p "$W/lead-c" "$W/k1" "$W/k2" "$W/lead-d" "$W/lead-g" "$W/done-1" "$W/retired-1" "$W/wt-A" "$W/retired-2"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}'),
         \"w-lead-c\":$(row "$W/lead-c" '{"host":"host-m","standing":true,"lane":"lead-c"}'),
         \"w-k1\":$(row "$W/k1" '{"host":"host-m","parent":"w-lead-c"}'),
         \"w-k2\":$(row "$W/k2" '{"host":"host-m","parent":"w-lead-c"}'),
         \"w-lead-d\":$(row "$W/lead-d" '{"host":"host-m","standing":true,"lane":"lead-d","lastComment":"cm:done old report"}'),
         \"w-lead-g\":$(row "$W/lead-g" '{"host":"host-g","standing":true,"lane":"lead-g"}'),
         \"w-done-1\":$(row "$W/done-1" '{"host":"host-m","state":"done"}'),
         \"w-retired-1\":$(row "$W/retired-1" '{"host":"host-g","state":"retired"}'),
         \"w-wt-A\":$(row "$W/wt-A" '{"host":"host-m","lastComment":"cm:done shipped"}'),
         \"w-retired-2\":$(row "$W/retired-2" '{"state":"retired"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"; printf 'working\n  esc to interrupt\n' > "$STUB/pane-term_a.txt"; transcript "$LEAD_A" "$SID_A" "$NOW"
mkproc "$P" 106 1000 "$W/retired-2" "PLUGLY_TERMINAL_HANDLE=term_x" claude; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_x.txt"; transcript "$W/retired-2" "$SID_1" $((NOW - 3600))
echo "ssh: Could not resolve hostname host-m: Name or service not known" > "$STUB/ssh-down-host-m"
echo "Host key verification failed." > "$STUB/ssh-down-host-g"
OUT="$(lhj --all --no-write)"
check "(c) a name that does not resolve and a failing host key are told apart, each in plain words" \
  '[ "$(jq -r ".hosts[] | select(.host == \"host-m\") | .kind" <<<"$OUT")" = unresolvable ] && jq -r ".hosts[] | select(.host == \"host-m\") | .hint" <<<"$OUT" | grep -q "does not resolve: stale name in config, check hosts" && [ "$(jq -r ".hosts[] | select(.host == \"host-g\") | .kind" <<<"$OUT")" = hostkey ] && jq -r ".hosts[] | select(.host == \"host-g\") | .hint" <<<"$OUT" | grep -q "host key verification failed"' "$OUT"
check "(d) done, retired and cm:done workers on a host that did not answer are not reported; a standing lead with a cm:done comment is" \
  '[ "$(jq -r "[.sessions[] | select(.host == \"host-m\" or .host == \"host-g\") | .name] | sort | join(\",\")" <<<"$OUT")" = "k1,k2,lead-c,lead-d,lead-g" ]' "$(jq -c '[.sessions[] | [.name, .host, .word]]' <<<"$OUT")"
# hosts.per_host.<h>.cli_only (#247 P-S10): a host the fleet CLI reaches and ssh never does is not probed and its lanes are
# left out (never "did not answer" every tick); stderr names it once
OUTCO="$(CM_CLI_ONLY_HOSTS=host-g lhj --all --no-write)"
check "cli_only host: not probed, its lanes left out, named once on stderr" \
  '[ -z "$(jq -c ".hosts[] | select(.host == \"host-g\")" <<<"$OUTCO")" ] && [ -z "$(jq -c ".sessions[] | select(.host == \"host-g\")" <<<"$OUTCO")" ] && [ -n "$(jq -c ".sessions[] | select(.host == \"host-m\")" <<<"$OUTCO")" ] && grep -q "cli_only host(s) not scanned.*host-g" "$ROOT/lh.err"' \
  "$(jq -c '[.hosts[].host]' <<<"$OUTCO") $(cat "$ROOT/lh.err")"
# the cli_only match is on the whole name: a configured host named "x host-m" (a space in it) never hides host-m
sed 's/^    host-e: { hostname: Alpha-Laptop-5 }$/    host-e: { hostname: Alpha-Laptop-5 }\n    "x host-m": { cli_only: true }/' "$ROOT/config.yaml" > "$ROOT/cfg-co.yaml"
OUTCO2="$(CM_CONFIG="$ROOT/cfg-co.yaml" lhj --all --no-write)"
check "cli_only host: a name that contains another host's name hides only itself" \
  'grep -q "x host-m" "$ROOT/cfg-co.yaml" && [ -n "$(jq -c ".sessions[] | select(.host == \"host-m\")" <<<"$OUTCO2")" ]' "$(jq -c '[.sessions[].host] | unique' <<<"$OUTCO2")"
check "(d) retired work that is running again is still reported (it is not expected to run, but it does)" \
  '[ "$(word "$OUT" w-retired-2)" = unknown ] && meaning "$OUT" w-retired-2 | grep -q "retired work came back"'
V="$("$SCRIPTS/cm-status.sh" 2>&1)"; VRC=$?
check "(4) cm-status: each stale host is ONE row (2 rows for 5 sessions), exit 3" \
  '[ "$VRC" = 3 ] && printf "%s\n" "$V" | head -n 1 | grep -q "^NEEDS A LOOK (3)$" && [ "$(box "$V" | wc -l)" = 3 ]' "$V"
check "(4) the rows say what is wrong and how many sessions were not checked" \
  'box "$V" | grep -q "^  host-m .*✗ down .*does not resolve: stale name in config, check hosts.*; 4 sessions not checked" && box "$V" | grep -q "^  host-g .*✗ down .*host key verification failed.*; 1 session not checked"' "$V"
check "(4) the host row names the leads it could not check" \
  'box "$V" | grep -q "^  host-m .*; 4 sessions not checked (leads lead-c, lead-d)" && box "$V" | grep -q "^  host-g .*; 1 session not checked (lead lead-g)"' "$V"
check "(4) none of the sessions on those hosts is a row of its own; the tree counts them under the host" \
  '! box "$V" | grep -qE "^  [^ ]+ +(lead-c|k1|k2|lead-d|lead-g) " && printf "%s\n" "$V" | grep -q "^  host offline: 4 sessions not checked (leads lead-c, lead-d)" && printf "%s\n" "$V" | grep -q "^  host offline: 1 session not checked (lead lead-g)"' "$V"
check "(d) done and retired workers are not shown anywhere in the view" \
  '! printf "%s\n" "$V" | grep -qE "(done-1|retired-1|wt-A)"' "$V"
check "(4) the retired worker that came back is still a row of its own" 'box "$V" | grep -q "retired-2"' "$V"
V="$("$SCRIPTS/cm-status.sh" --detail 2>&1)"
check "(4) --detail lists the sessions of an offline host" 'printf "%s\n" "$V" | grep -qE "^ +k1 +· unknown"' "$V"
# a status document saved before lane-health skipped them: cm-status hides a done or retired row that runs nothing
jq -n '{generatedAt: "2026-11-19T10:00:00Z", mode: "all", hosts: [{host: "local", ok: true}],
        sessions: [{key: "a", name: "deploy-20261001", host: "host-m", isLead: false, state: "done", word: "unknown", mark: "·", pids: [], meaning: "host did not answer"},
                   {key: "b", name: "lead-a", host: "local", isLead: true, state: "running", word: "running", mark: "●", pids: [1], task: "ok"}]}' > "$ROOT/old-doc.json"
V="$("$SCRIPTS/cm-status.sh" --from "$ROOT/old-doc.json" 2>&1)"; VRC=$?
check "(d) cm-status --from: a done worker on a host that did not answer, in an older document, is hidden: all clear, exit 0" \
  '[ "$VRC" = 0 ] && printf "%s\n" "$V" | head -n 1 | grep -q "^NEEDS A LOOK (0): all clear" && ! printf "%s\n" "$V" | grep -q deploy-2026' "$V"
rm -f "$STUB/ssh-down-host-m" "$STUB/ssh-down-host-g"

# (b) host identity: the name a host answers as is not always its Plugly name
reset_world
ledger "{\"w-f\":$(row "$T1" '{"host":"host-f"}'),\"w-d\":$(row "$T3" '{"host":"host-d"}')}"
echo vm-0-12 > "$STUB/answers-host-f"; echo ip-d-1 > "$STUB/answers-host-d"
mkproc "$PR" 301 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_r" claude --resume "$SID_1"; transcript "$T1" "$SID_1" "$NOW"; printf '  esc to interrupt\n' > "$STUB/pane-term_r.txt"
OUT="$(lhj --all --no-write)"
INFO="$(jq -c '[.hosts[] | [.host, .ok, .error]], [.sessions[] | [.name, .word, .meaning]]' <<<"$OUT")"
check "(b) a host that answers as a health.host_aliases name is the host asked about (host-f answers vm-0-12)" \
  '[ "$(word "$OUT" w-f)" = running ] && [ "$(jq -r ".hosts[] | select(.host == \"host-f\") | .ok" <<<"$OUT")" = true ]' "$INFO"
check "(b) a name that is neither the expected one nor an alias is a wrong machine: not read, and the hint says how to fix it" \
  '[ "$(word "$OUT" w-d)" = unknown ] && [ "$(jq -r ".hosts[] | select(.host == \"host-d\") | .kind" <<<"$OUT")" = identity ] && jq -r ".hosts[] | select(.host == \"host-d\") | .hint" <<<"$OUT" | grep -q "answered as ip-d-1, expected host-d: add that name to health.host_aliases"' "$INFO"
V="$("$SCRIPTS/cm-status.sh" 2>&1)"
check "(b) cm-status: only the wrong machine is a row, once" \
  'printf "%s\n" "$V" | head -n 1 | grep -q "^NEEDS A LOOK (1)$" && box "$V" | grep -q "^  host-d .*✗ down .*health.host_aliases.*; 1 session not checked"' "$V"
# no ledger hostname: hosts.per_host.<h>.hostname is expected (the same file teardown.sh reads), case ignored
reset_world
ledger "{\"w-e\":$(row "$T2" '{"host":"host-e"}')}"
echo alpha-laptop-5 > "$STUB/answers-host-e"
mkproc "$PR" 302 1000 "$T2" "PLUGLY_TERMINAL_HANDLE=term_s" claude --resume "$SID_1"; transcript "$T2" "$SID_1" "$NOW"; printf '  esc to interrupt\n' > "$STUB/pane-term_s.txt"
OUT="$(lhj --all --no-write)"
check "(b) hosts.per_host.<h>.hostname is expected when the ledger holds none, case ignored (host-e answers alpha-laptop-5)" \
  '[ "$(word "$OUT" w-e)" = running ]' "$(jq -c '[.hosts[] | [.host, .ok, .error]]' <<<"$OUT")"
rm -f "$STUB"/answers-*

# (b) the stop check before a sleep honours the aliases too: a merged, clean, idle worker on a host that answers as an alias
reset_world
ledger '{}'
git init -q --bare -b main "$ROOT/origin-r.git"
git clone -q "$ROOT/origin-r.git" "$ROOT/acme/main-r" 2>/dev/null
( cd "$ROOT/acme/main-r" && git checkout -q -b main 2>/dev/null; echo one > a.txt && git add a.txt && git commit -q -m init && git push -q origin main 2>/dev/null )
git -C "$ROOT/acme/main-r" worktree add -q -b done-r "$W/done-r" main 2>/dev/null
( cd "$W/done-r" && echo two > b.txt && git add b.txt && git commit -q -m work )
( cd "$ROOT/acme/main-r" && git merge -q --no-ff -m merge done-r && git push -q origin main 2>/dev/null && git fetch -q origin )
git -C "$ROOT/acme/main-r" remote set-head origin main >/dev/null 2>&1
mkproc "$PR" 401 1000 "$W/done-r" "PLUGLY_TERMINAL_HANDLE=term_dr" claude --resume "$SID_1"
transcript "$W/done-r" "$SID_1" $((NOW - 7200)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_dr.txt"
wlrow "$W/done-r" 'cm:done shipped' > "$STUB/wl-host-b.json"
printf '{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"},{"name":"host-b"}]}}\n' > "$STUB/hosts.json"
echo ip-b-1 > "$STUB/answers-host-b"
OUT="$(CM_HEALTH_ACTION_PROBE_S=100 CM_HEALTH_RUN_BUDGET_S=250 lhj --all --act)"
check "a sleep is DEFERRED when its probe bound puts the worst case (probe, pane, comment, stop, close, comment back) past the run budget" \
  '! grep -q "^kill 401$" "$STUB/calls.log" && jq -r ".actions[0].detail" <<<"$OUT" | grep -q "its worst case 310s would pass the 250s run budget"' "$(jq -c '.actions' <<<"$OUT")"
OUT="$(lhj --all --act)"
check "(b) --act: the worker on host-b (answers as its alias ip-b-1) is stopped by exact pid over ssh, terminal closed" \
  'grep -q "^kill 401$" "$STUB/calls.log" && grep -q "terminal close .*host=host-b.*handle=term_dr" "$STUB/calls.log"' "$OUT$(cat "$ROOT/lh.err")"
rm -f "$STUB"/answers-*
printf '{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"}]}}\n' > "$STUB/hosts.json"

# review round, headless agents: the quiet rule is about an unreachable HOST, never about a missing pid
reset_world
mkdir -p "$W/retired-h"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}'),\"w-retired-h\":$(row "$W/retired-h" '{"state":"retired"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"; printf 'working\n  esc to interrupt\n' > "$STUB/pane-term_a.txt"; transcript "$LEAD_A" "$SID_A" "$NOW"
FAKE_TTY=0 mkproc "$P" 107 1000 "$W/retired-h" "" claude -p hi
OUT="$(lhj --all --no-write)"
V="$("$SCRIPTS/cm-status.sh" 2>&1)"; VRC=$?
check "a live HEADLESS agent in a retired worktree (host answered, no pid in the document) is reported by lane-health and by cm-status, exit 3" \
  '[ "$(word "$OUT" w-retired-h)" = unknown ] && meaning "$OUT" w-retired-h | grep -q "no terminal" && [ "$VRC" = 3 ] && printf "%s\n" "$V" | head -n 1 | grep -q "^NEEDS A LOOK (1)$" && box "$V" | grep -q "retired-h"' "$V"
jq -n '{generatedAt: "2026-11-19T16:00:00Z", mode: "all", hosts: [{host: "local", ok: true}],
        sessions: [{key: "w1", name: "w1", host: "local", isLead: false, state: "retired", word: "unknown", mark: "·", pids: [], meaning: "an agent with no terminal runs in this worktree: not judged, never resumed beside it"},
                   {key: "L", name: "lead1", host: "local", isLead: true, state: "done", word: "unknown", mark: "·", pids: [], meaning: "an agent with no terminal runs in this worktree"}]}' > "$ROOT/doc-headless.json"
V="$("$SCRIPTS/cm-status.sh" --from "$ROOT/doc-headless.json" 2>&1)"
# shellcheck disable=SC2034  # VRC is read inside the eval of check()
VRC=$?
check "cm-status --from: retired and done rows on a host that answered are shown, the exit code counts them (NEED uses the same rule)" \
  '[ "$VRC" = 3 ] && printf "%s\n" "$V" | head -n 1 | grep -q "^NEEDS A LOOK (2)$" && box "$V" | grep -q " w1 " && box "$V" | grep -q " lead1 "' "$V"
jq -n '{generatedAt: "2026-11-19T16:00:00Z", mode: "all", hosts: [{host: "host-m", ok: false, hint: "does not resolve"}],
        sessions: [{key: "w1", name: "w1", host: "host-m", isLead: false, state: "retired", word: "unknown", mark: "·", pids: [], meaning: "host did not answer"},
                   {key: "L", name: "lead1", host: "host-m", isLead: true, state: "done", word: "unknown", mark: "·", pids: [], meaning: "host did not answer"}]}' > "$ROOT/doc-lead-down.json"
V="$("$SCRIPTS/cm-status.sh" --from "$ROOT/doc-lead-down.json" 2>&1)"
check "cm-status --from: on a host that did not answer a retired worker is quiet but a lead is never (1 session not checked, lead lead1)" \
  'printf "%s\n" "$V" | grep -q "^  host offline: 1 session not checked (lead lead1)" && box "$V" | grep -q "; 1 session not checked"' "$V"

# a standing lead is never skipped, whatever its state, on a host that did not answer
reset_world
mkdir -p "$W/lead-z" "$W/done-z"
ledger "{\"w-lead-z\":$(row "$W/lead-z" '{"host":"host-z","standing":true,"lane":"lead-z","state":"done"}'),\"w-done-z\":$(row "$W/done-z" '{"host":"host-z","state":"done"}')}"
touch "$STUB/ssh-down-host-z"
OUT="$(lhj --all --no-write)"
check "a standing lead whose state is done on a host that did not answer is still reported; a done worker beside it is not" \
  '[ "$(jq -r "[.sessions[] | select(.host == \"host-z\") | .name] | join(\",\")" <<<"$OUT")" = lead-z ]' "$(jq -c '[.sessions[] | [.name, .state, .word]]' <<<"$OUT")"
rm -f "$STUB/ssh-down-host-z"

# the probes run at the same time and the bound has a ceiling
reset_world
ledger "{\"w-b\":$(row "$T1" '{"host":"host-b"}'),\"w-c\":$(row "$T2" '{"host":"host-c"}'),\"w-d\":$(row "$T3" '{"host":"host-d"}')}"
echo 3 > "$STUB/slow"; : > "$STUB/slow.log"
OUT="$(lhj --all --no-write)"
check "four hosts (this one and three remote) are probed at the same time (the last probe starts before the first one ends)" \
  '[ "$(grep -c " start " "$STUB/slow.log")" = 4 ] && [ "$(grep " start " "$STUB/slow.log" | cut -d" " -f1 | sort -n | tail -n 1)" -lt "$(grep " end " "$STUB/slow.log" | cut -d" " -f1 | sort -n | head -n 1)" ]' "$(cat "$STUB/slow.log")"
rm -f "$STUB/slow" "$STUB/slow.log"
OUT="$(CM_HEALTH_PROBE_S=99999 lhj --all --no-write)"
check "CM_HEALTH_PROBE_S above the ceiling is cut to 300 with a warning" 'grep -q "probe_seconds 99999 is above 300: using 300" "$ROOT/lh.err"' "$(cat "$ROOT/lh.err")"
OUT="$(CM_HEALTH_PROBE_S=300 lhj --all --no-write)"
check "300 itself is allowed, silently" '! grep -q "above 300" "$ROOT/lh.err"' "$(cat "$ROOT/lh.err")"

# no timeout(1): cm_timeout falls back to a perl alarm, which exits 142, not 124
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"; transcript "$LEAD_A" "$SID_A" "$NOW"
touch "$STUB/fake-142"
OUT="$(lhj --all --no-write)"
check "a probe that ends with the perl alarm's 142 is a timeout, not 'other'" \
  '[ "$(jq -r ".hosts[] | select(.host == \"local\") | .kind" <<<"$OUT")" = timeout ]' "$(jq -c '.hosts' <<<"$OUT")"
rm -f "$STUB/fake-142"

# review round, action bounds: the worst case of an action is built from the bound of the probes it makes, and a lead-shaped row is never skipped
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running","healthySince":"2026-11-11T00:00:00Z"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":false}}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
OUT="$(CM_HEALTH_ACTION_PROBE_S=100 CM_HEALTH_RUN_BUDGET_S=300 lhj --all --act)"
check "a resume is DEFERRED when its probes (2 x the action probe bound) put the worst case past the run budget; the message gives the exact figure" \
  '[ "$(creates)" = 0 ] && jq -r ".actions[0].detail" <<<"$OUT" | grep -q "its worst case 365s would pass the 300s run budget"' "$(jq -c '.actions' <<<"$OUT")"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running","healthySince":"2026-11-11T00:00:00Z"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":false}}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
OUT="$(CM_HEALTH_ACTION_PROBE_S=10 CM_HEALTH_RUN_BUDGET_S=300 lhj --all --act)"
check "the same resume with a small action probe bound fits the budget and starts" '[ "$(creates)" = 1 ]' "$(jq -c '.actions' <<<"$OUT")"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running","healthySince":"2026-11-11T00:00:00Z"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":false}}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
echo 3 > "$STUB/slow"
OUT="$(CM_HEALTH_ACTION_PROBE_S=1 lhj --all --act)"
check "the probe an action makes before the create runs under the action bound (1 s): a slow probe stops the resume, nothing is created" \
  '[ "$(creates)" = 0 ] && jq -r ".actions[0].detail" <<<"$OUT" | grep -q "stopped answering"' "$(jq -c '.actions' <<<"$OUT")"
rm -f "$STUB/slow"

# a lead-shaped row (pr-sweeper) with no standing flag and a stale cm:done comment, on a host that did not answer, stays listed
reset_world
mkdir -p "$W/pr-sweeper" "$W/task-q"
ledger "{\"w-sweeper\":$(row "$W/pr-sweeper" '{"host":"host-z","standing":false,"lastComment":"cm:done old sweep"}'),\"w-task-q\":$(row "$W/task-q" '{"host":"host-z","lastComment":"cm:done shipped"}')}"
touch "$STUB/ssh-down-host-z"
OUT="$(lhj --all --no-write)"
check "a lead-shaped name (pr-sweeper) with no standing flag and a stale cm:done comment stays listed on a down host; a plain done worker beside it does not" \
  '[ "$(jq -r "[.sessions[] | select(.host == \"host-z\") | .name] | join(\",\")" <<<"$OUT")" = pr-sweeper ]' "$(jq -c '[.sessions[] | [.name, .state, .word]]' <<<"$OUT")"
rm -f "$STUB/ssh-down-host-z"

# CM_LH_ONLY=false-rows runs this section alone (a mutation check does not need the other 400 cases)
if [ "${CM_LH_ONLY:-}" = false-rows ]; then printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"; [ "$FAIL" = 0 ]; exit $?; fi

echo "--- the seven words"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}'),
         \"w-task-1\":$(row "$T1" '{"parent":"w-lead-a"}'),
         \"w-task-2\":$(row "$T2" '{"parent":"w-lead-a"}'),
         \"w-task-3\":$(row "$T3" '{"parent":"w-lead-a"}'),
         \"w-task-4\":$(row "$T4" '{"parent":"w-lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --dangerously-skip-permissions --resume "$SID_A" --model claude-x-1-0 --effort high
transcript "$LEAD_A" "$SID_A" "$NOW"
printf 'working\n  esc to interrupt\n' > "$STUB/pane-term_a.txt"
mkproc "$P" 102 2000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude --model claude-x-1-0
transcript "$T1" "$SID_1" $((NOW - 3600))
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_1.txt"
mkproc "$P" 103 1000 "$T2" "PLUGLY_TERMINAL_HANDLE=term_2" claude
printf 'Which option?\n  1. yes\n  2. no\nEnter to select · Tab/Arrow keys to navigate · Esc to cancel\n' > "$STUB/pane-term_2.txt"
mkproc "$P" 104 1000 "$T3" "PLUGLY_TERMINAL_HANDLE=term_3" claude
printf 'You have hit your usage limit. Resets at 5pm\n  1. Stop and wait for limit to reset\n  2. Switch to usage credits\nEnter to confirm\n' > "$STUB/pane-term_3.txt"
mkdir -p "$W/stray-1"; mkproc "$P" 105 1000 "$W/stray-1" "PLUGLY_TERMINAL_HANDLE=term_s" claude
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_s.txt"
printf '{"ok":true,"result":{"worktrees":[{"path":"%s","comment":"cm:running route-guard PR #10\\ncm:child task-1"}]}}\n' "$LEAD_A" > "$STUB/wl-local.json"
OUT="$(lhj --all)"
# shellcheck disable=SC2034  # RC is read inside an eval-ed check below
RC=$?
check "running: a busy pane" '[ "$(word "$OUT" w-lead-a)" = running ]' "$OUT"
check "the last task line is the first line of the worktree comment" '[ "$(jq -r ".sessions[] | select(.key == \"w-lead-a\") | .task" <<<"$OUT")" = "cm:running route-guard PR #10" ]'
check "live facts: pid, session id from --resume, plugly from the parent chain, model, effort, handle" \
  '[ "$(jq -c ".sessions[] | select(.key == \"w-lead-a\") | .live | [.pid, .sessionId, .sessionSource, .runtime, .model, .effort, .handle]" <<<"$OUT")" = "[101,\"$SID_A\",\"cmdline\",\"plugly\",\"claude-x-1-0\",\"high\",\"term_a\"]" ]' "$OUT"
check "idle: a quiet pane and an hour-old transcript; session id from the single transcript; plugly runtime" \
  '[ "$(word "$OUT" w-task-1)" = idle ] && [ "$(jq -c ".sessions[] | select(.key == \"w-task-1\") | .live | [.sessionId, .sessionSource, .runtime]" <<<"$OUT")" = "[\"$SID_1\",\"transcript\",\"plugly\"]" ]' "$OUT"
check "waiting on you: a question menu" '[ "$(word "$OUT" w-task-2)" = "waiting on you" ] && meaning "$OUT" w-task-2 | grep -q "question menu"'
check "stuck: a usage limit with the credits menu" '[ "$(word "$OUT" w-task-3)" = stuck ] && meaning "$OUT" w-task-3 | grep -q "account limit"'
check "asleep: an asleep row with no process" '[ "$(word "$OUT" w-task-4)" = asleep ]'
check "unknown: an agent in a project worktree no ledger row holds" '[ "$(word "$OUT" stray-1)" = unknown ]'
check "exit 3: something needs a look" '[ "$RC" = 3 ]'
check "nothing typed into any pane, nothing created without --act" '! grep -q "terminal send" "$STUB/calls.log" && [ "$(creates)" = 0 ]'
check "facts recorded in the ledger through cm_ledger_write (a backup in the ring)" \
  '[ "$(jq -r ".workers[\"w-lead-a\"].live.sessionId" "$CM_HOME/ledger.json")" = "$SID_A" ] && [ "$(jq -r ".workers[\"w-task-3\"].health.word" "$CM_HOME/ledger.json")" = stuck ] && ls "$CM_HOME/ledger.bak/" | grep -q json'
check "the menu is stuck once it has waited 30 min" 'jq ".workers[\"w-task-2\"].health.paneSince = \"$(isoz $((NOW - 2400)))\"" "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json" \
  && { O2="$(lhj --all)"; true; } && [ "$(word "$O2" w-task-2)" = stuck ] && meaning "$O2" w-task-2 | grep -q "waited 40 min"'

echo "--- stopped, the cause, hostEvents"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running","healthySince":"2026-11-01T00:00:00Z"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","model":"claude-x-1-0","effort":"high"}}')}"
jq --arg b "$(isoz $((NOW - 86400 * 2)))" '.hosts.local = {bootAt: $b}' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
setboot "$P" $((NOW - 900))
OUT="$(lhj --all)"
check "stopped: should run, no process" '[ "$(word "$OUT" w-lead-a)" = stopped ]' "$OUT"
check "cause reboot: the boot is after its last transcript write" '[ "$(jq -r ".sessions[0].cause" <<<"$OUT")" = reboot ] && meaning "$OUT" w-lead-a | grep -q "server restarted at"'
check "a reboot event in hostEvents, marked watched (the host was seen up before)" \
  '[ "$(jq -r "[.hostEvents[] | select(.host == \"local\" and .kind == \"reboot\")] | length" "$CM_HOME/ledger.json")" = 1 ] && [ "$(jq -r "[.hostEvents[] | select(.host == \"local\")][0].watched" "$CM_HOME/ledger.json")" = true ] && jq -r "[.hostEvents[] | select(.host == \"local\")][0].evidence" "$CM_HOME/ledger.json" | grep -q "last -x"'
check "lastStopAt, lastStopCause and stopHistory recorded" \
  '[ "$(jq -r ".workers[\"w-lead-a\"] | [.lastStopCause, (.stopHistory | length), (.lastStopAt != null)] | @tsv" "$CM_HOME/ledger.json")" = "$(printf "reboot\t1\ttrue")" ]'
OUT="$(lhj --all)"
check "a second pass adds no second event and keeps the episode" \
  '[ "$(jq -r "[.hostEvents[] | select(.host == \"local\")] | length" "$CM_HOME/ledger.json")" = 1 ] && [ "$(jq -r ".workers[\"w-lead-a\"].stopHistory | length" "$CM_HOME/ledger.json")" = 1 ]'
printf 'Nov 11 10:26:58 host systemd-logind[1]: Power key pressed short.\n' > "$STUB/powerkey-local"
jq '.hostEvents = [] | .workers["w-lead-a"].health.word = "running" | .hosts = {}' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
OUT="$(lhj --all)"
check "cause preemption: a power-key press logged by the previous boot" '[ "$(jq -r ".sessions[0].cause" <<<"$OUT")" = preemption ] && meaning "$OUT" w-lead-a | grep -q "Spot preemption"'
check "a host seen for the first time: its boot is recorded, not watched (no alert for an old boot)" '[ "$(jq -r "[.hostEvents[] | select(.host == \"local\")][0].watched" "$CM_HOME/ledger.json")" = false ]'
rm_pk() { mv "$STUB/powerkey-local" "$DEAD/pk.$RANDOM"; }; rm_pk
setboot "$P" $((NOW - 86400))
jq -nr --argjson t $((NOW - 600)) '$t | strftime("%a %Y-%m-%d %H:%M:%S UTC")' > "$STUB/daemon-local"
jq '.hostEvents = [] | .workers["w-lead-a"].health.word = "running"' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
OUT="$(lhj --all)"
check "cause daemon restart: the runtime unit restarted after the last write" '[ "$(jq -r ".sessions[0].cause" <<<"$OUT")" = "daemon restart" ] && jq -e "any(.hostEvents[]; .kind == \"daemon-restart\")" "$CM_HOME/ledger.json" >/dev/null'
mv "$STUB/daemon-local" "$DEAD/d.$RANDOM"
jq '.hostEvents = [] | .workers["w-lead-a"].health.word = "running"' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
OUT="$(lhj --all)"
check "cause crash: no boot or restart after its last write" '[ "$(jq -r ".sessions[0].cause" <<<"$OUT")" = crash ]'

echo "--- auto-resume once"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running","healthySince":"2026-11-11T00:00:00Z"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","model":"claude-x-1-0","effort":"high","bypass":true}}')}"
jq --arg b "$(isoz $((NOW - 86400 * 3)))" '.hosts.local = {bootAt: $b}' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
setboot "$P" $((NOW - 120))
OUT="$(lhj --all --act)"
check "settle: no resume within 5 min of the boot" '[ "$(creates)" = 0 ] && meaning "$OUT" w-lead-a | grep -q "settle"' "$OUT"
check "no lead-stopped alert while it waits to settle" '[ ! -s "$STUB/sent.log" ]'
export CM_NOW=$((NOW + 780))   # 15 min after the boot: settled
OUT="$(lhj --all --act)"
check "resumed once, in its owner runtime (plugly), with --dangerously-skip-permissions --resume <id>, model and effort" \
  '[ "$(creates)" = 1 ] && grep "terminal create" "$STUB/calls.log" | grep -q "^plugly terminal create .*wt=path:$LEAD_A cmd=/opt/claude/bin/claude --dangerously-skip-permissions --resume $SID_A --model claude-x-1-0 --effort high"' "$(cat "$STUB/calls.log")"
check "verified: the action says one process, bypass footer, same transcript; the word is running" \
  '[ "$(jq -r ".actions[] | select(.kind == \"resume\") | .result" <<<"$OUT")" = resumed ] && jq -r ".actions[0].detail" <<<"$OUT" | grep -q "one process on $SID_A, bypass footer, same transcript" && [ "$(word "$OUT" w-lead-a)" = running ] && [ "$(jq -r ".workers[\"w-lead-a\"].resumeAttempts" "$CM_HOME/ledger.json")" = 1 ]' "$OUT"
check "one reboot alert, sent once the host settled, lists what came back" '[ "$(grep -c "local restarted at .*Came back: 1 (lead-a). Not back: 0" "$STUB/sent.log")" = 1 ]' "$(cat "$STUB/sent.log" 2>/dev/null)"
# it stops again soon after: never a second try, one alert, deduplicated
mv "$P/9001" "$DEAD/again"
OUT="$(lhj --all --act)"
check "stopped again inside the reset window: no second resume" '[ "$(creates)" = 1 ] && meaning "$OUT" w-lead-a | grep -q "retry 1 already used"' "$OUT"
check "lead-stopped alert sent once, with the reason" '[ "$(grep -c "lead lead-a on local is stopped" "$STUB/sent.log")" = 1 ]' "$(cat "$STUB/sent.log" 2>/dev/null)"
check "an inbox note for the alert" 'ls "$CM_HOME/inbox/" | grep -q "^lane-health-lead-stopped-"'
OUT="$(lhj --all --act)"
check "the same event never alerts twice" '[ "$(grep -c "lead lead-a on local is stopped" "$STUB/sent.log")" = 1 ] && [ "$(creates)" = 1 ] && [ "$(grep -c "restarted at" "$STUB/sent.log")" = 1 ]'
export CM_NOW="$NOW"
# a resume that does not come up: one try, failed, alerted
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"idle"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":false}}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200)); touch "$STUB/resume-dies"
OUT="$(lhj --all --act)"
check "a resume that never shows a process: failed, counted, alerted" \
  '[ "$(creates)" = 1 ] && meaning "$OUT" w-lead-a | grep -q "retry 1 failed" && [ "$(jq -r ".workers[\"w-lead-a\"].resumeAttempts" "$CM_HOME/ledger.json")" = 1 ] && grep -q "lead lead-a on local is stopped" "$STUB/sent.log"' "$OUT"
OUT="$(lhj --all --act)"
check "and is not tried a second time" '[ "$(creates)" = 1 ]'
# a session id it cannot know: no resume, alert
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running"}}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200)); transcript "$LEAD_A" "$SID_1" $((NOW - 1300))
OUT="$(lhj --all --act)"
check "two transcripts and no recorded id: not resumed, said plainly" '[ "$(creates)" = 0 ] && meaning "$OUT" w-lead-a | grep -q "no session id recorded"'
# a child of a live lead is the lead's to resume
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}'),\"w-task-1\":$(row "$T1" '{"parent":"w-lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"; printf '  esc to interrupt\n' > "$STUB/pane-term_a.txt"
transcript "$T1" "$SID_1" $((NOW - 1200))
OUT="$(lhj --all --act)"
check "--all leaves a lead's child to the lead" '[ "$(creates)" = 0 ] && meaning "$OUT" w-task-1 | grep -q "its lead w-lead-a resumes it"' "$OUT"
OUT="$("$LH" --lead w-lead-a --act --json 2>/dev/null)"
check "--lead resumes its own child once (and writes no ledger)" \
  '[ "$(creates)" = 1 ] && [ "$(word "$OUT" w-task-1)" = running ] && [ -s "$CM_HOME/cache/lane-health-lead-w-lead-a.json" ] && [ "$(jq -r ".workers[\"w-task-1\"].resumeAttempts // 0" "$CM_HOME/ledger.json")" = 0 ]' "$OUT"
LINE="$("$LH" --lead w-lead-a --line --no-write 2>/dev/null)"
check "--line prints one cm:health line for the lead comment" 'printf "%s" "$LINE" | grep -Eq "^cm:health 1/1 ok \| at "' "$LINE"

echo "--- duplicates"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"
mkproc "$P" 106 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_b" claude --resume "$SID_A"
OUT="$(lhj --all --act)"
check "two processes on one worktree: waiting on you, nothing touched" \
  '[ "$(word "$OUT" w-lead-a)" = "waiting on you" ] && meaning "$OUT" w-lead-a | grep -q "two copies" && ! grep -qE "kill|terminal (create|close|send)" "$STUB/calls.log"' "$OUT"
check "a duplicate alert, once" '[ "$(grep -c "two copies of lead-a" "$STUB/sent.log")" = 1 ] && "$LH" --all --act >/dev/null 2>&1; [ "$(grep -c "two copies of lead-a" "$STUB/sent.log")" = 1 ]'
rm -rf "${P:?}/106"; mkproc "$P" 108 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_b" claude --resume "$SID_A"
"$LH" --all --act >/dev/null 2>&1
check "a duplicate with new pids on the same path: still one alert" '[ "$(grep -c "two copies of lead-a" "$STUB/sent.log")" = 1 ]'
rm -rf "${P:?}/108"; "$LH" --all --act >/dev/null 2>&1
mkproc "$P" 109 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_b" claude --resume "$SID_A"
"$LH" --all --act >/dev/null 2>&1
check "a duplicate that cleared and came back: alerts again" '[ "$(grep -c "two copies of lead-a" "$STUB/sent.log")" = 2 ]'
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}'),\"w-task-1\":$(row "$T1" '{}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"
mkproc "$P" 107 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_c" claude --resume "$SID_A"
OUT="$(lhj --all)"
check "one session id in two worktrees: a duplicate too" '[ "$(word "$OUT" w-lead-a)" = "waiting on you" ] && meaning "$OUT" w-task-1 | grep -q "two copies of session aaaaaaaa"' "$OUT"

echo "--- unknown sessions: sleep a merged clean worker, never a lead"
reset_world
ledger '{}'
# origin: a bare repo at a path that reads as a AcmeOrg GitHub repo (teardown.sh exits at once on any other origin,
# the plugly only_repos patch, so the standing-row check below would never be reached with a bare origin.git)
mkdir -p "$ROOT/github.com/AcmeOrg"
git init -q --bare -b main "$ROOT/github.com/AcmeOrg/acme-app.git"
git clone -q "$ROOT/github.com/AcmeOrg/acme-app.git" "$ROOT/acme/main-co" 2>/dev/null
( cd "$ROOT/acme/main-co" && git checkout -q -b main 2>/dev/null; echo one > a.txt && git add a.txt && git commit -q -m init && git push -q origin main 2>/dev/null )
git -C "$ROOT/acme/main-co" worktree add -q -b done-9 "$W/done-9" main 2>/dev/null
( cd "$W/done-9" && echo two > b.txt && git add b.txt && git commit -q -m work )
( cd "$ROOT/acme/main-co" && git merge -q --no-ff -m merge done-9 && git push -q origin main 2>/dev/null && git fetch -q origin )
git -C "$ROOT/acme/main-co" remote set-head origin main >/dev/null 2>&1
git -C "$ROOT/acme/main-co" worktree add -q -b fresh-7 "$W/fresh-7" main 2>/dev/null
git -C "$ROOT/acme/main-co" worktree add -q -b epic-big "$W/epic-big" done-9 2>/dev/null
mkproc "$P" 201 1000 "$W/done-9" "PLUGLY_TERMINAL_HANDLE=term_d" claude --resume "$SID_1"
transcript "$W/done-9" "$SID_1" $((NOW - 7200)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_d.txt"
mkproc "$P" 202 1000 "$W/fresh-7" "PLUGLY_TERMINAL_HANDLE=term_f" claude
transcript "$W/fresh-7" bbbbbbbb-0000-4000-8000-000000000002 $((NOW - 7200))
mkproc "$P" 203 1000 "$W/epic-big" "PLUGLY_TERMINAL_HANDLE=term_e" claude
transcript "$W/epic-big" cccccccc-0000-4000-8000-000000000003 $((NOW - 7200))
mkdir -p "$W/other-thing"; mkproc "$P" 204 1000 "$W/other-thing" "" claude
wlrow() { jq -n --arg p "$1" --arg c "$2" '{ok: true, result: {worktrees: [{path: $p, comment: $c}]}}'; }   # $2 holds a literal \n
wlrow "$W/done-9" 'cm:done shipped\nnotes' > "$STUB/wl-local.json"
OUT="$(lhj --all)"
check "read-only pass: the merged clean worker would be slept, nothing killed" \
  'meaning "$OUT" done-9 | grep -q "put to sleep" && ! grep -q "^kill" "$STUB/calls.log"' "$OUT"
check "a worktree on the main line is not merged work: not slept" 'meaning "$OUT" fresh-7 | grep -q "main line"'
check "a lead-shaped unknown is never slept, the owner is asked" 'meaning "$OUT" epic-big | grep -q "looks like a lead"'
check "never_touch worktrees are not even listed" '[ -z "$(word "$OUT" other-thing)" ]'
OUT="$(lhj --all --act)"
check "--act: killed by exact pid, terminal closed, an asleep ledger row adopted" \
  'grep -q "^kill 201$" "$STUB/calls.log" && grep -q "terminal close .*handle=term_d" "$STUB/calls.log" && [ "$(jq -r ".workers[\"w-done-9\"] | [.state, .standing, .live.sessionId] | @tsv" "$CM_HOME/ledger.json")" = "$(printf "asleep\tfalse\t%s" "$SID_1")" ]' "$OUT"
check "the lead-shaped and main-line ones are untouched" '! grep -qE "^kill (202|203)$" "$STUB/calls.log"'
check "the slept worker's comment is marked cm:asleep with its adopted id, the rest kept byte for byte" \
  '[ "$(cat "$STUB/set-comment-local.txt")" = "$(printf "cm:asleep %s put to sleep by lane-health; wake with scripts/lane-health.sh wake w-done-9 --apply\n%s" "$(isoz "$NOW")" "cm:done shipped\\nnotes")" ]' "$(cat "$STUB/set-comment-local.txt" 2>/dev/null)"
reset_world
ledger '{}'
mkproc "$P" 201 1000 "$W/done-9" "PLUGLY_TERMINAL_HANDLE=term_d" claude --resume "$SID_1"
transcript "$W/done-9" "$SID_1" $((NOW - 7200)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_d.txt"
OUT="$(lhj --all --act)"
check "a comment that cannot be marked cm:asleep: the worker is not slept (fail closed)" '! grep -q "^kill" "$STUB/calls.log" && meaning "$OUT" done-9 | grep -q "could not be marked"' "$OUT"
echo "--- sleep and wake a lead, the resume path and teardown"
reset_world
git -C "$ROOT/acme/main-co" worktree add -q -b lead-g "$W/lead-g" main 2>/dev/null
LEAD_A="$W/lead-g"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan\ncm:child task-1' > "$STUB/wl-local.json"
mkproc "$P" 101 2000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --dangerously-skip-permissions --resume "$SID_A" --model claude-x-1-0
transcript "$LEAD_A" "$SID_A" "$NOW"; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$("$LH" sleep w-lead-a 2>&1)"
check "sleep is a dry run by default" 'printf "%s" "$OUT" | grep -q "dry run" && ! grep -q "^kill" "$STUB/calls.log"' "$OUT"
OUT="$("$LH" sleep w-lead-a --apply 2>&1)"
check "sleep --apply: process stopped, terminal closed, state asleep, session id kept" \
  'grep -q "^kill 101$" "$STUB/calls.log" && grep -q "^plugly terminal close .*handle=term_a" "$STUB/calls.log" && [ "$(jq -r ".workers[\"w-lead-a\"] | [.state, .asleepFrom, .live.sessionId] | @tsv" "$CM_HOME/ledger.json")" = "$(printf "asleep\trunning\t%s" "$SID_A")" ]' "$OUT"
check "sleep marks the worktree comment cm:asleep first and keeps the rest byte for byte" \
  '[ "$(jq -r --arg p "$LEAD_A" ".result.worktrees[] | select(.path == \$p) | .comment" "$STUB/wl-local.json" | head -n 1 | cut -c1-9)" = "cm:asleep" ] && [ "$(jq -r --arg p "$LEAD_A" ".result.worktrees[] | select(.path == \$p) | .comment" "$STUB/wl-local.json" | tail -n 1)" = '"'"'cm:running plan\ncm:child task-1'"'"' ]'
check "roster.sh leaves an asleep row out (resume.sh never revives it)" '"$SCRIPTS/roster.sh" --stdout | grep -q "^\[\]$"'
OUT="$(lhj --all --act)"
check "an asleep lead is never resumed by the check" '[ "$(creates)" = 0 ] && [ "$(word "$OUT" w-lead-a)" = asleep ]'
check "teardown.sh refuses a standing row and says only the owner cleans up a lead" \
  'T="$("$SCRIPTS/teardown.sh" local "$LEAD_A" 2>&1)"; printf "%s" "$T" | grep -q "only Owner cleans up a lead"' "$("$SCRIPTS/teardown.sh" local "$LEAD_A" 2>&1 | tail -n 5)"
OUT="$("$LH" wake w-lead-a --apply 2>&1)"
check "wake --apply resumes the same session id, sets the state back and drops the cm:asleep line" \
  '[ "$(creates)" = 1 ] && grep "terminal create" "$STUB/calls.log" | grep -q -- "--resume $SID_A --model claude-x-1-0" && [ "$(jq -r ".workers[\"w-lead-a\"].state" "$CM_HOME/ledger.json")" = running ] \
   && [ "$(jq -r ".result.worktrees[0].comment" "$STUB/wl-local.json")" = '"'"'cm:running plan\ncm:child task-1'"'"' ]' "$OUT"

# a state that is a near miss of asleep ("Asleep", "asleep ") or a wrong type (false, 7) is UNKNOWN: never resumed (--act creates nothing,
# kills nothing), never shown as stopped or asleep, and its row says why. A standing that is the text "true" is still a lead (isLead).
: > "$STUB/calls.log"
for bad in '"Asleep"' '"asleep "' false 7 '{}'; do
  reset_world
  ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","asleepAt":"2026-11-10T09:00:00Z","lastStopCause":"sleep","live":{"sessionId":"'"$SID_A"'","runtime":"plugly"}}' | jq -c --argjson v "$bad" '.state = $v')}"
  wlrow "$LEAD_A" 'cm:running plan\ncm:child task-1' > "$STUB/wl-local.json"
  transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
  OUT="$(lhj --all --act)"
  check "state $bad on a lead with no process: unknown, never resumed or killed" \
    '[ "$(word "$OUT" w-lead-a)" = unknown ] && [ "$(creates)" = 0 ] && ! grep -q "^kill" "$STUB/calls.log" && meaning "$OUT" w-lead-a | grep -q "not a known state"' "$OUT"
  check "state $bad: roster.sh leaves it out and says so" '"$SCRIPTS/roster.sh" --stdout | grep -q "^# state not a known state, so NOT listed and never resumed (fix the ledger row): w-lead-a"'
done
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":"true","lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
OUT="$(lhj --all)"
check "a standing that is the text true: the row is still a lead (never skipped as done or retired)" '[ "$(jq -r ".sessions[] | select(.name == \"lead-a\" or .key == \"w-lead-a\") | .isLead" <<<"$OUT")" = true ]' "$OUT"

LEAD_A="$W/lead-a"
echo "--- remote hosts"
reset_world
ledger "{\"w-b\":$(row "$T1" '{"host":"host-b"}'),\"w-c\":$(row "$T2" '{"host":"host-c"}')}"
mkproc "$PR" 301 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_r" claude --resume "$SID_1"; transcript "$T1" "$SID_1" "$NOW"
printf '  esc to interrupt\n' > "$STUB/pane-term_r.txt"
touch "$STUB/ssh-down-host-c"
OUT="$(lhj --all)"
check "a remote host is read over ssh; its pane through --environment" \
  '[ "$(word "$OUT" w-b)" = running ] && grep -q "^ssh host-b" "$STUB/calls.log" && grep -q "terminal read host=host-b handle=term_r" "$STUB/calls.log"' "$OUT"
check "an unreachable host: unknown, host down" '[ "$(word "$OUT" w-c)" = unknown ] && meaning "$OUT" w-c | grep -q "did not answer"'
reset_world
ledger "{\"w-c\":$(row "$T2" '{"host":"host-c","standing":true,"model":"claude-x-1-0","health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","runtime":"plugly","bypass":false}}')}"
transcript "$T2" "$SID_1" $((NOW - 1800)); touch "$STUB/ssh-down-host-c"
OUT="$(lhj --all --act)"
check "--act with the host down: never resumed anywhere, and the last verdict is kept" \
  '[ "$(creates)" = 0 ] && [ "$(jq -r ".workers[\"w-c\"].health.word" "$CM_HOME/ledger.json")" = running ]' "$OUT"
mv "$STUB/ssh-down-host-c" "$DEAD/up.$RANDOM"
OUT="$(lhj --all --act)"
check "the host is back: the session that ran fine before is resumed there, over --environment" \
  '[ "$(creates)" = 1 ] && grep -q "^plugly terminal create host=host-c" "$STUB/calls.log" && [ "$(word "$OUT" w-c)" = running ]' "$OUT"

echo "--- review cases: what must never be slept, resumed or run"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"; transcript "$LEAD_A" "$SID_A" "$NOW"
printf '  esc to interrupt\n' > "$STUB/pane-term_a.txt"
mkproc "$P" 401 1000 "$W/done-9" "PLUGLY_TERMINAL_HANDLE=term_x" codex
mkproc "$P" 402 1000 "$W/epic-big" "" claude --resume "$SID_A"
OUT="$(lhj --all --act)"
check "an unknown agent with no transcript (codex) is never slept, even merged and clean" \
  'meaning "$OUT" done-9 | grep -q "no session id" && ! grep -q "^kill 401" "$STUB/calls.log"' "$OUT"
check "an unknown running a ledger session id is a duplicate, never slept" \
  '! grep -q "^kill 402" "$STUB/calls.log" && [ "$(word "$OUT" w-lead-a)" = "waiting on you" ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_A"'"}}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1800))
mkdir -p "$P/499"; printf 'x' > "$P/499/stat"; chmod 000 "$P/499/stat"
OUT="$(lhj --all --act)"
chmod 600 "$P/499/stat"
check "an unreadable process entry: the scan is incomplete, nothing is resumed" '[ "$(creates)" = 0 ] && [ "$(word "$OUT" w-lead-a)" = unknown ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"idle"},"live":{"sessionId":"'"$SID_1"'"}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
printf '{"ok":true,"result":{"worktrees":[{"path":"%s","comment":"cm:done shipped PR #9"}]}}\n' "$T1" > "$STUB/wl-local.json"
OUT="$(lhj --all --act)"
check "a worker whose comment says cm:done is not stopped and not resumed" '[ "$(creates)" = 0 ] && [ -z "$(word "$OUT" w-task-1)" ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"
transcript "$LEAD_A" "$SID_A" $((NOW - 3600)); transcript "$LEAD_A" "$SID_1" $((NOW - 60))
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(lhj --all)"
check "after /clear the newer transcript is the session the process is on" \
  '[ "$(jq -r ".sessions[0].live | [.sessionId, .sessionSource] | @tsv" <<<"$OUT")" = "$(printf "%s\tnewest-transcript" "$SID_1")" ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"
mkproc "$P" 106 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_b" claude --resume "$SID_A"
printf '  esc to interrupt\n' > "$STUB/pane-term_a.txt"
export CM_HEALTH_SEND='printf "%s\n" {text} >> "$STUB/sent.log"'
jq '.workers["w-lead-a"].path = "'"$W"'/lead-a;$(touch '"$STUB"'/pwned)"' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
mkdir -p "$W/lead-a;\$(touch $STUB/pwned)"
mkproc "$P" 107 1000 "$W/lead-a;\$(touch $STUB/pwned)" "" claude --resume "$SID_1"
mkproc "$P" 108 1000 "$W/lead-a;\$(touch $STUB/pwned)" "" claude --resume "$SID_1"
OUT="$(lhj --all --act)"
check "alert text that holds shell syntax is sent as data, never run" '[ ! -e "$STUB/pwned" ] && grep -q "touch" "$STUB/sent.log"' "$(cat "$STUB/sent.log" 2>/dev/null)"
export CM_HEALTH_SEND='printf "%s|%s\n" {to} {text} >> "$STUB/sent.log"'
# a lead on a host with no ledger reads its children from its own comment: a slept child stays asleep
reset_world
printf '{"ok":true,"result":{"worktrees":[{"path":"%s","comment":"cm:running\\ncm:child task-1"},{"path":"%s","comment":"cm:running work"}]}}\n' "$LEAD_A" "$T1" > "$STUB/wl-local.json"
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude --resume "$SID_1"; transcript "$T1" "$SID_1" "$NOW"
printf '  esc to interrupt\n' > "$STUB/pane-term_1.txt"
OUT="$(CM_LEDGER="$ROOT/no-ledger.json" "$LH" --lead lead-a --json 2>&1)"
check "--lead with no ledger: children come from its cm:child lines" '[ "$(word "$OUT" task-1@local)" = running ]' "$OUT"
mv "$P/102" "$DEAD/t1.$RANDOM"
jq --arg p "$T1" '.result.worktrees |= map(if .path == $p then .comment = "cm:asleep 2026-11-11T10:00:00Z put to sleep by lane-health" else . end)' "$STUB/wl-local.json" > "$ROOT/w.json" && cp "$ROOT/w.json" "$STUB/wl-local.json"
OUT="$(CM_LEDGER="$ROOT/no-ledger.json" "$LH" --lead lead-a --act --json 2>&1)"
check "--lead with no ledger: a child whose comment says cm:asleep is asleep, never resumed" '[ "$(word "$OUT" task-1@local)" = asleep ] && [ "$(creates)" = 0 ]' "$OUT"
# a retired record on the same path as a live lead never takes its process (and so never gets it slept)
reset_world
ledger "{\"w-old\":$(row "$W/epic-big" '{"state":"retired"}'),\"w-lead-e\":$(row "$W/epic-big" '{"standing":true,"lane":"epic-big"}')}"
mkproc "$P" 203 1000 "$W/epic-big" "PLUGLY_TERMINAL_HANDLE=term_e" claude --resume "$SID_A"; transcript "$W/epic-big" "$SID_A" $((NOW - 7200))
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_e.txt"
OUT="$(lhj --all --act)"
check "a live lead wins its path over a retired record: idle, never slept" '[ "$(word "$OUT" w-lead-e)" = idle ] && ! grep -q "^kill" "$STUB/calls.log"' "$OUT"

reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
printf '{"ok":true,"result":{"worktrees":[{"path":"%s","comment":"cm:running\\ncm:child task-1"}]}}\n' "$W/far-lead" > "$STUB/wl-local.json"
OUT="$(lhj --all --act)"
check "a row no ledger parent names, but a lead comment claims: left to that lead" '[ "$(creates)" = 0 ] && meaning "$OUT" w-task-1 | grep -q "its lead far-lead resumes it"' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_A"'","bypass":false}}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1800))
OUT="$(CM_HEALTH_RUN_BUDGET_S=10 "$LH" --all --act --json 2>/dev/null)"
check "a resume whose worst case would pass the run budget is deferred, not started" \
  '[ "$(creates)" = 0 ] && jq -r ".actions[0].detail" <<<"$OUT" | grep -q "deferred to the next pass"' "$OUT"

reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
FAKE_TTY=0 mkproc "$P" 501 1000 "$T1" "" claude -p --resume "$SID_1" "summarise"
OUT="$(lhj --all --act)"
check "a headless agent on the session (no terminal) is a copy: not judged, never resumed beside it" '[ "$(creates)" = 0 ] && [ "$(word "$OUT" w-task-1)" = unknown ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}'),\"w-lead-b\":$(row "$T3" '{"host":"host-b","standing":true,"lane":"lead-b"}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkproc "$PR" 601 1000 "$T3" "PLUGLY_TERMINAL_HANDLE=term_lb" claude --resume "$SID_A"; printf '  esc to interrupt\n' > "$STUB/pane-term_lb.txt"
printf '{"ok":false,"error":{"message":"timed out"}}\n' > "$STUB/wl-host-b.json"
OUT="$(lhj --all --act)"
check "a host whose comments could not be read may hold a cm:child claim: a parentless worker is not resumed" \
  '[ "$(creates)" = 0 ] && meaning "$OUT" w-task-1 | grep -q "comments of host-b were not read"' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"standing":"true","health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}'),\"w-lead-b\":$(row "$T3" '{"host":"host-b","standing":true,"lane":"lead-b"}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkproc "$PR" 601 1000 "$T3" "PLUGLY_TERMINAL_HANDLE=term_lb" claude --resume "$SID_A"; printf '  esc to interrupt\n' > "$STUB/pane-term_lb.txt"
printf '{"ok":false,"error":{"message":"timed out"}}\n' > "$STUB/wl-host-b.json"
OUT="$(lhj --all --act)"
check "a standing value that is not true or false (\"true\") on a stopped parentless worker is never resumed automatically, whatever the host reads say" \
  '[ "$(creates)" = 0 ] && meaning "$OUT" w-task-1 | grep -q "standing value in the ledger is not true or false"' "$OUT"
reset_world
ledger "{\"w-done-9\":$(row "$W/done-9" '{"state":"gone"}')}"
mkproc "$P" 201 1000 "$W/done-9" "PLUGLY_TERMINAL_HANDLE=term_d" claude --resume "$SID_1"
transcript "$W/done-9" "$SID_1" $((NOW - 7200)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_d.txt"
wlrow "$W/done-9" 'cm:done shipped' > "$STUB/wl-local.json"
OUT="$(lhj --all --act)"
check "an adopted id never overwrites a dead ledger record of the same name" \
  '[ "$(jq -r ".workers[\"w-done-9\"].state" "$CM_HOME/ledger.json")" = gone ] && [ "$(jq -r ".workers[\"w-done-9-local\"].state" "$CM_HOME/ledger.json")" = asleep ]' "$OUT"

# code-review and Codex cases
reset_world
ledger "{\"w-old\":$(row "$W/done-9" '{"state":"done"}')}"
mkproc "$P" 201 1000 "$W/done-9" "PLUGLY_TERMINAL_HANDLE=term_d" claude --resume "$SID_1"
transcript "$W/done-9" "$SID_1" $((NOW - 7200)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_d.txt"
wlrow "$W/done-9" 'cm:done shipped' > "$STUB/wl-local.json"
OUT="$(lhj --all --act)"
check "done work that came back with an ordinary name: classified (no jq error) and slept, the row becomes asleep" \
  '[ "$(jq -r ".workers[\"w-old\"].state" "$CM_HOME/ledger.json")" = asleep ] && grep -q "^kill 201$" "$STUB/calls.log"' "$OUT$(cat "$ROOT/lh.err")"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"live":{"pid":999,"sessionId":"'"$SID_A"'"}}')}"
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude --continue
transcript "$T1" "$SID_1" $((NOW - 7200)); transcript "$T1" bbbbbbbb-0000-4000-8000-000000000002 $((NOW - 7300))
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_1.txt"
OUT="$(lhj --all)"
check "a recorded session id is not carried to a new process; the newest transcript written since it started is its session" \
  '[ "$(jq -r ".sessions[0].live.sessionId" <<<"$OUT")" = "$SID_1" ]' "$OUT"
reset_world
ledger "{\"w-a\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}'),\"w-b\":$(row "$T2" '{"host":"host-b","health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
OUT="$(lhj --all --act)"
check "two ledger rows on one session id: neither is resumed" '[ "$(creates)" = 0 ] && meaning "$OUT" w-a | grep -q "share session"' "$OUT"
jq '.health = {checkedAt: "'"$(isoz "$NOW")"'", summary: {}} | .hostEvents = [{host: "local", at: "'"$(isoz $((NOW - 600)))"'", kind: "reboot", watched: false}]' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
D="$(CM_DIGEST_GH_TIMEOUT=1 "$SCRIPTS/digest.sh" 2>/dev/null)"
check "digest: a first-seen boot (not watched) is not counted as a restart" '! printf "%s\n" "$D" | grep -q "restarts in the window"' "$D"

echo "--- review fixes: lead id forms, adopted sessions, own worktree, resume model fallback"
# a lead is named by its ledger key (w-lead-a); the bare lane name finds the same children
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}'),\"w-task-1\":$(row "$T1" '{"parent":"w-lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"; printf '  esc to interrupt\n' > "$STUB/pane-term_a.txt"
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_t1" claude --resume "$SID_1"; printf '  esc to interrupt\n' > "$STUB/pane-term_t1.txt"
transcript "$T1" "$SID_1" $((NOW - 30))
L_KEY="$("$LH" --lead w-lead-a --line --no-write 2>/dev/null)"; L_NAME="$("$LH" --lead lead-a --line --no-write 2>/dev/null)"
check "--lead <ledger key> sees its child" 'printf "%s" "$L_KEY" | grep -Eq "^cm:health 1/1 ok \| at "' "$L_KEY"
check "--lead <lane name> is the same lead: no false green 0/0" '[ "$L_NAME" = "$L_KEY" ]' "$L_NAME"
check "--lead with a name no ledger key matches stays 0/0 (nothing invented)" '"$LH" --lead nobody --line --no-write 2>/dev/null | grep -Eq "^cm:health 0/0"'

# ownership.adopted: an unknown session the owner put under a lane is never slept or stopped
adopt_cfg() { # <file> <adopted key>
  { cat "$ROOT/config.yaml"; printf 'ownership:\n  adopted:\n    "%s": dev-sweeper\n' "$2"; } > "$1"
}
for key in "local/done-9" "done-9" "Done 9"; do
  reset_world; ledger '{}'
  mkproc "$P" 201 1000 "$W/done-9" "PLUGLY_TERMINAL_HANDLE=term_d" claude --resume "$SID_1"
  transcript "$W/done-9" "$SID_1" $((NOW - 7200)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_d.txt"
  adopt_cfg "$ROOT/cfg-adopt.yaml" "$key"
  OUT="$(CM_CONFIG="$ROOT/cfg-adopt.yaml" lhj --all --act)"
  check "adopted as \"$key\": never slept or stopped, said so" \
    '! grep -q "^kill" "$STUB/calls.log" && ! grep -q "terminal close" "$STUB/calls.log" && meaning "$OUT" done-9 | grep -q "adopted by dev-sweeper"' "$OUT"
done
reset_world; ledger '{}'
mkproc "$P" 201 1000 "$W/done-9" "PLUGLY_TERMINAL_HANDLE=term_d" claude --resume "$SID_1"
transcript "$W/done-9" "$SID_1" $((NOW - 7200)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_d.txt"
adopt_cfg "$ROOT/cfg-adopt.yaml" "host-b/done-9"
wlrow "$W/done-9" 'cm:done shipped' > "$STUB/wl-local.json"
OUT="$(CM_CONFIG="$ROOT/cfg-adopt.yaml" lhj --all --act)"
check "adopted on another host does not shield the same name here: slept as before" 'grep -q "^kill 201$" "$STUB/calls.log"' "$OUT"

# the concertmaster's own worktree (worktrees.self_path) is not an unknown session in its own report
reset_world; ledger '{}'
mkproc "$P" 203 1000 "$W/epic-big" "PLUGLY_TERMINAL_HANDLE=term_e" claude
transcript "$W/epic-big" cccccccc-0000-4000-8000-000000000003 $((NOW - 7200))
OUT="$(lhj --all)"
check "without self_path a lead-shaped unknown is listed (control)" '[ "$(word "$OUT" epic-big)" = unknown ]' "$OUT"
sed "s#never_touch: \[other-thing\] }#never_touch: [other-thing], self_path: \"$W/epic-big\" }#" "$ROOT/config.yaml" > "$ROOT/cfg-self.yaml"
grep -q "self_path" "$ROOT/cfg-self.yaml" || bad "test setup: self_path not written" "$(cat "$ROOT/cfg-self.yaml")"
OUT="$(CM_CONFIG="$ROOT/cfg-self.yaml" lhj --all)"
# shellcheck disable=SC2034  # RC is read inside the check string
RC=$?
check "with self_path its own worktree is left out, and the pass exits 0" '[ -z "$(word "$OUT" epic-big)" ] && [ "$RC" = 0 ]' "$OUT"

# resume model and effort: the old command line, then the ledger, then lanes[].model and spawn.expected_effort; never the host default
resume_cmd() { grep "terminal create" "$STUB/calls.log" | sed 's/.*cmd=//'; }
stopped_lead() { # <extra row json>
  reset_world
  ledger "{\"w-lead-a\":$(row "$LEAD_A" "$1")}"
  transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
}
LIVE0='"health":{"word":"idle"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}'
sed 's/- { name: pr-sweeper, standing: true }/- { name: pr-sweeper, standing: true, model: claude-lane-9 }/' "$ROOT/config.yaml" > "$ROOT/cfg-lane.yaml"
sed -e '/^spawn:/d' -e '/name: lead-a, standing: true, model:/d' "$ROOT/config.yaml" > "$ROOT/cfg-nospawn.yaml"
stopped_lead '{"standing":true,"lane":"pr-sweeper",'"$LIVE0"'}'
OUT="$(CM_CONFIG="$ROOT/cfg-lane.yaml" lhj --all --act)"
check "nothing on the old command line or in the ledger: lanes[].model and spawn.expected_effort" \
  '[ "$(creates)" = 1 ] && [ "$(resume_cmd)" = "/opt/claude/bin/claude --dangerously-skip-permissions --resume $SID_A --model claude-lane-9 --effort high" ]' "$(resume_cmd)"
stopped_lead '{"standing":true,"lane":"pr-sweeper","model":"claude-row-1","effort":"low",'"$LIVE0"'}'
OUT="$(CM_CONFIG="$ROOT/cfg-lane.yaml" lhj --all --act)"
check "the ledger row's model and effort win over the lane and spawn defaults" \
  '[ "$(resume_cmd)" = "/opt/claude/bin/claude --dangerously-skip-permissions --resume $SID_A --model claude-row-1 --effort low" ]' "$(resume_cmd)"
sed '/name: lead-a, standing: true, model:/d' "$ROOT/config.yaml" > "$ROOT/cfg-nolanemodel.yaml"
stopped_lead '{"standing":true,"lane":"lead-a",'"$LIVE0"'}'
OUT="$(CM_CONFIG="$ROOT/cfg-nolanemodel.yaml" lhj --all --act)"
check "no lane model: spawn.expected_model (a display form) is never passed to the CLI, so no resume" \
  '[ "$(creates)" = 0 ] && meaning "$OUT" w-lead-a | grep -q "not resumed on the host default"' "$OUT"
stopped_lead '{"standing":true,"lane":"lead-a",'"$LIVE0"'}'
OUT="$(CM_CONFIG="$ROOT/cfg-nospawn.yaml" lhj --all --act)"
check "no model or effort known anywhere: not resumed on the host default, said plainly" \
  '[ "$(creates)" = 0 ] && meaning "$OUT" w-lead-a | grep -q "not resumed on the host default"' "$OUT"

echo "--- states with no session to resume: parked and spawning are never stopped and never resumed"
for st in parked spawning; do
  reset_world
  ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"'"$st"'","health":{"word":"running","healthySince":"2026-11-11T00:00:00Z"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","model":"claude-x-1-0","effort":"high","bypass":true}}')}"
  jq --arg b "$(isoz $((NOW - 86400 * 3)))" '.hosts.local = {bootAt: $b}' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
  transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
  setboot "$P" $((NOW - 900))
  OUT="$(lhj --all --act)"
  check "a $st row with no process is not stopped and never resumed" '[ "$(word "$OUT" w-lead-a)" != stopped ] && [ "$(creates)" = 0 ]' "$OUT"
done
# control: the same row in state running is resumed after the boot (one terminal created), so the rows above bite
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"running","health":{"word":"running","healthySince":"2026-11-11T00:00:00Z"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","model":"claude-x-1-0","effort":"high","bypass":true}}')}"
jq --arg b "$(isoz $((NOW - 86400 * 3)))" '.hosts.local = {bootAt: $b}' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
setboot "$P" $((NOW - 900))
OUT="$(lhj --all --act)"
check "control: the same row in state running with no process after a boot is resumed" '[ "$(creates)" = 1 ]' "$OUT"

echo "--- a resume keeps the permission mode (it never widens it)"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}'),
         \"w-task-1\":$(row "$T1" '{"health":{"word":"idle"},"live":{"sessionId":"'"$SID_1"'","runtime":"plugly","bypass":false}}'),
         \"w-task-2\":$(row "$T2" '{"health":{"word":"idle"},"live":{"sessionId":"bbbbbbbb-0000-4000-8000-000000000002","runtime":"plugly"}}')}"
jq --arg b "$(isoz $((NOW - 86400 * 3)))" '.hosts.local = {bootAt: $b}' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200)); transcript "$T1" "$SID_1" $((NOW - 1200)); transcript "$T2" bbbbbbbb-0000-4000-8000-000000000002 $((NOW - 1200))
OUT="$(lhj --all --act)"
check "resume keeps the permission mode: --dangerously-skip-permissions only for the session that ran with it" \
  'grep "terminal create .*wt=path:$LEAD_A " "$STUB/calls.log" | grep -q -- "cmd=/opt/claude/bin/claude --dangerously-skip-permissions --resume $SID_A" \
   && grep "terminal create .*wt=path:$T1 " "$STUB/calls.log" | grep -q -- "cmd=/opt/claude/bin/claude --resume $SID_1" \
   && [ "$(grep -c "terminal create .*dangerously" "$STUB/calls.log")" = 1 ]' "$(cat "$STUB/calls.log")"
check "a permission mode never recorded is not resumed automatically, said plainly" \
  '! grep -q "terminal create .*wt=path:$T2 " "$STUB/calls.log" && meaning "$OUT" w-task-2 | grep -q "permission mode (bypass or not) was never recorded"' "$OUT"
check "a resume without the bypass is verified on the agent footer, never expecting the bypass one" \
  'jq -r ".actions[] | select(.key == \"w-task-1\") | .detail" <<<"$OUT" | grep -q "agent footer"' "$OUT"
"$LH" --all >/dev/null 2>&1
check "the next pass records each resumed process's own permission mode" \
  '[ "$(jq -c "[.workers[\"w-lead-a\"].live.bypass, .workers[\"w-task-1\"].live.bypass, .workers[\"w-task-2\"].live.bypass]" "$CM_HOME/ledger.json")" = "[true,false,null]" ]' "$(jq -c ".workers | map_values(.live)" "$CM_HOME/ledger.json")"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":false}}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200)); touch "$STUB/resume-menu"
OUT="$(lhj --all --act)"
check "a resume that comes up on a menu (a trust dialog) is not verified: retry 1 failed, the pane named" \
  '[ "$(creates)" = 1 ] && [ "$(jq -r ".actions[0].result" <<<"$OUT")" = failed ] && jq -r ".actions[0].detail" <<<"$OUT" | grep -q "pane: menu"' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --permission-mode bypassPermissions --resume "$SID_A"
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude "explain --dangerously-skip-permissions please"
OUT="$(lhj --all --no-write)"
check "/proc: --permission-mode bypassPermissions is the bypass; a prompt that only mentions the flag is not" \
  '[ "$(jq -r ".sessions[] | select(.key == \"w-lead-a\") | .live.bypass" <<<"$OUT")" = true ] && [ "$(jq -r ".sessions[] | select(.name == \"task-1\") | .live.bypass" <<<"$OUT")" = false ]' "$OUT"

reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 2000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"
transcript "$LEAD_A" "$SID_A" "$NOW"; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
"$LH" sleep w-lead-a --apply >/dev/null 2>&1
OUT="$("$LH" wake w-lead-a --bypass 2>&1)"
check "wake --bypass of a session recorded without it: refused, wake never widens" \
  'printf "%s" "$OUT" | grep -q "never widens" && [ "$(creates)" = 0 ]' "$OUT"
OUT="$("$LH" wake w-lead-a --apply 2>&1)"
check "wake of a session that ran without the bypass: resumed without it" \
  '[ "$(creates)" = 1 ] && grep "terminal create" "$STUB/calls.log" | grep -q -- "cmd=/opt/claude/bin/claude --resume $SID_A" && ! grep -q "terminal create .*dangerously" "$STUB/calls.log"' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly"}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply 2>&1)"
check "wake of a session whose permission mode was never recorded: refused until the owner says which" \
  'printf "%s" "$OUT" | grep -q "add --bypass or --no-bypass" && [ "$(creates)" = 0 ]' "$OUT"
OUT="$("$LH" wake w-lead-a --apply --bypass 2>&1)"
check "wake --apply --bypass on the owner's word: resumed with the bypass" \
  '[ "$(creates)" = 1 ] && grep "terminal create" "$STUB/calls.log" | grep -q -- "--dangerously-skip-permissions --resume $SID_A" && [ "$(jq -r ".workers[\"w-lead-a\"].state" "$CM_HOME/ledger.json")" = running ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply --no-bypass 2>&1)"
check "wake --apply --no-bypass of a bypass row: resumed narrowed and the ledger records bypass false" \
  '[ "$(creates)" = 1 ] && ! grep -q "terminal create .*dangerously" "$STUB/calls.log" && [ "$(jq -r ".workers[\"w-lead-a\"].live.bypass" "$CM_HOME/ledger.json")" = false ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply 2>&1)"
check "wake --apply of a bypass row: resumed with the bypass and the ledger keeps bypass true" \
  '[ "$(creates)" = 1 ] && grep "terminal create" "$STUB/calls.log" | grep -q -- "--dangerously-skip-permissions --resume $SID_A" && [ "$(jq -r ".workers[\"w-lead-a\"].live.bypass" "$CM_HOME/ledger.json")" = true ]' "$OUT"
echo "--- a narrowed resume never comes back in bypass (a settings defaultMode of bypassPermissions)"
reset_world; touch "$STUB/settings-default-bypass"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply --no-bypass 2>&1)"
check "wake --apply --no-bypass names the mode itself: --permission-mode default, no bypass flag" \
  'grep "terminal create" "$STUB/calls.log" | grep -q -- "cmd=/opt/claude/bin/claude --resume $SID_A --permission-mode default" && ! grep -q "terminal create .*dangerously" "$STUB/calls.log"' "$OUT"
check "with a settings defaultMode of bypass, the narrowed wake is resumed narrowed: agent footer, ledger bypass false" \
  'printf "%s" "$OUT" | grep -q ": resumed (" && printf "%s" "$OUT" | grep -q "agent footer" && [ "$(jq -r ".workers[\"w-lead-a\"].live.bypass" "$CM_HOME/ledger.json")" = false ]' "$OUT"
reset_world; touch "$STUB/settings-force-bypass"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply --no-bypass 2>&1)"
check "wake --apply --no-bypass that comes up in bypass anyway is not resumed: state stays asleep, ledger not flipped to false" \
  '! printf "%s" "$OUT" | grep -q ": resumed (" && printf "%s" "$OUT" | grep -q "state stays asleep" && printf "%s" "$OUT" | grep -q "bypass footer" && [ "$(jq -r ".workers[\"w-lead-a\"].state" "$CM_HOME/ledger.json")" = asleep ] && [ "$(jq -r ".workers[\"w-lead-a\"].live.bypass" "$CM_HOME/ledger.json")" = true ]' "$OUT"
check "wake --apply --no-bypass that comes up in bypass anyway: the widened process is stopped and its terminal closed" \
  'grep -q "^kill 9001$" "$STUB/calls.log" && grep -q "terminal close .*handle=term_new_1" "$STUB/calls.log" && [ ! -d "$P/9001" ] && printf "%s" "$OUT" | grep -q "process stopped, terminal"' "$OUT"
reset_world; touch "$STUB/settings-default-bypass"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply 2>&1)"
check "wake --apply of a bypass row: the bypass command is unchanged, no --permission-mode" \
  'grep "terminal create" "$STUB/calls.log" | grep -q -- "cmd=/opt/claude/bin/claude --dangerously-skip-permissions --resume $SID_A" && ! grep -q "terminal create .*permission-mode" "$STUB/calls.log" && printf "%s" "$OUT" | grep -q ": resumed ("' "$OUT"
reset_world; touch "$STUB/settings-default-bypass"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":false}}')}"
jq --arg b "$(isoz $((NOW - 86400 * 3)))" '.hosts.local = {bootAt: $b}' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
OUT="$(lhj --all --act)"
check "auto-resume of a non-bypass session passes --permission-mode default and is resumed narrowed" \
  'grep "terminal create .*wt=path:$LEAD_A " "$STUB/calls.log" | grep -q -- "cmd=/opt/claude/bin/claude --resume $SID_A --permission-mode default" && ! grep -q "terminal create .*dangerously" "$STUB/calls.log" && [ "$(jq -r ".actions[] | select(.kind == \"resume\") | .result" <<<"$OUT")" = resumed ]' "$OUT"
reset_world; touch "$STUB/settings-force-bypass"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":false}}')}"
jq --arg b "$(isoz $((NOW - 86400 * 3)))" '.hosts.local = {bootAt: $b}' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
OUT="$(lhj --all --act)"
check "auto-resume that comes up in bypass anyway is failed, never resumed" \
  '[ "$(jq -r ".actions[] | select(.kind == \"resume\") | .result" <<<"$OUT")" = failed ] && jq -r ".actions[] | select(.kind == \"resume\") | .detail" <<<"$OUT" | grep -q "bypass footer"' "$OUT"
check "auto-resume that comes up in bypass anyway: the widened process is stopped and its terminal closed" \
  'grep -q "^kill 9001$" "$STUB/calls.log" && grep -q "terminal close .*handle=term_new_1" "$STUB/calls.log"' "$OUT"
# a copy of the session appears during the verification: nothing is signalled, only the terminal this call made is closed
reset_world; touch "$STUB/settings-force-bypass" "$STUB/dup-on-create"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply --no-bypass 2>&1)"
check "a second copy of the session during a widened resume: neither process is signalled, the new terminal is closed" \
  '! grep -q "^kill " "$STUB/calls.log" && [ -d "$P/101" ] && [ -d "$P/9001" ] && grep -q "terminal close .*handle=term_new_1" "$STUB/calls.log" && printf "%s" "$OUT" | grep -q "state stays asleep" && printf "%s" "$OUT" | grep -q "nothing was stopped"' "$OUT"
# the bypass footer on a pane that is an error, or readable only once, is still a widened resume
reset_world; touch "$STUB/force-bypass-error"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply --no-bypass 2>&1)"
check "a bypass footer on an API-error pane is a widened resume: stopped and closed at once" \
  'grep -q "^kill 9001$" "$STUB/calls.log" && grep -q "terminal close .*handle=term_new_1" "$STUB/calls.log" && ! printf "%s" "$OUT" | grep -q ": resumed ("' "$OUT"
reset_world; touch "$STUB/force-bypass-once"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply --no-bypass 2>&1)"
check "a bypass footer seen once, then an unreadable pane, is still a widened resume: stopped and closed" \
  'grep -q "^kill 9001$" "$STUB/calls.log" && grep -q "terminal close .*handle=term_new_1" "$STUB/calls.log" && printf "%s" "$OUT" | grep -q "process stopped"' "$OUT"
# a stop that fails still closes the terminal this call created
reset_world; touch "$STUB/settings-force-bypass"
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$(CM_HEALTH_KILL_CMD=true "$LH" wake w-lead-a --apply --no-bypass 2>&1)"
check "a stop that fails (TERM does nothing): the terminal this call created is closed anyway, said plainly" \
  'grep -q "terminal close .*handle=term_new_1" "$STUB/calls.log" && printf "%s" "$OUT" | grep -q "could not be stopped" && printf "%s" "$OUT" | grep -q "terminal term_new_1 closed" && [ "$(jq -r ".workers[\"w-lead-a\"].state" "$CM_HOME/ledger.json")" = asleep ]' "$OUT"
# /proc scan: node -r esm <agent> with no --resume has no command-line id (-r is the runtime's preload)
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" node -r esm /bin/claude
printf '101 (node) S 1000 101 101 34816 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 0 1000 1\n' > "$P/101/stat"
setboot "$P" $((NOW - 100)); transcript "$LEAD_A" "$SID_A" $((NOW - 600)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$("$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "proc scan: node -r esm <agent> with no --resume has no command-line session id (esm is not an id)" \
  '[ "$(jq -r ".sessions[0].live.sessionId" <<<"$OUT")" != esm ] && [ "$(jq -r ".sessions[0].live.sessionSource" <<<"$OUT")" != cmdline ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
OUT="$("$LH" wake w-lead-a --apply --no-bypass 2>&1)"
check "wake --apply --no-bypass with no settings bypass is resumed on the agent footer" \
  'printf "%s" "$OUT" | grep -q ": resumed (" && printf "%s" "$OUT" | grep -q "agent footer" && [ "$(jq -r ".workers[\"w-lead-a\"].live.bypass" "$CM_HOME/ledger.json")" = false ]' "$OUT"
reset_world
ledger "{\"w-b\":$(row "$T1" '{"host":"host-b","standing":true,"lane":"lead-b"}')}"
mkproc "$PR" 301 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_r" claude --resume "$SID_1"; transcript "$T1" "$SID_1" "$NOW"
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_r.txt"; wlrow "$T1" 'cm:running remote' > "$STUB/wl-host-b.json"
OUT="$("$LH" sleep w-b --apply 2>&1)"
check "/proc on a remote host: sleep --apply checks the cwd there and stops the exact pid" \
  'grep -q "^kill 301$" "$STUB/calls.log" && [ ! -d "$PR/301" ] && [ "$(jq -r ".workers[\"w-b\"].state" "$CM_HOME/ledger.json")" = asleep ]' "$OUT"

echo "--- no /proc (macOS): ps, lsof and sysctl"
# A host with no /proc: CM_PROC_ROOT=ps and CM_HEALTH_REMOTE_PROC_ROOT=ps force the ps scan, and these stubs serve the
# same fake processes the way macOS shows them (ps -A tables, `ps -E` with the environment after the command, lsof
# -d cwd, sysctl kern.boottime, an uptime with no -s). A pid dir with a `uid` file belongs to another user; one with a
# `nolsof` file is a process whose cwd lsof cannot read (`lsof-ok` holding N: it answers N times, then not); one with a
# `noargs` file is missing from the ps args table; `args2` is what `ps -p <pid> -o args=` shows later (pid reused), and
# `argsfail` makes that later `ps -p <pid> -o args=` fail while the pid still runs; `argsdup` adds a second (forged)
# args line for the pid; `argsparen` shows the args column as (comm), what ps prints when it cannot read them.
MACBIN="$ROOT/macbin"; mkdir -p "$MACBIN"
cat > "$MACBIN/ps" <<'EOF'
#!/usr/bin/env bash
root="$P"; [ -z "${FAKE_HOST:-}" ] || root="$PR"
orig=("$@"); env=0; o=""; pid=""
# macOS flags: -E shows the environment after the command; -e (like -A) would list every process
while [ $# -gt 0 ]; do case "$1" in -E) env=1 ;; -e|eww) echo "ps: -e lists every process on macOS" >&2; exit 64 ;; -o) o="$2"; shift ;; -p) pid="$2"; shift ;; esac; shift; done
echo "ps $o${pid:+ -p $pid}" >> "$STUB/ps.log"
argsof() { tr '\0' ' ' < "$1/cmdline" | sed 's/ $//'; }
fmt() {   # as ps prints etime: [[dd-]hh:]mm:ss
  if [ "$1" -ge 86400 ]; then printf '%d-%02d:%02d:%02d' $(($1 / 86400)) $(($1 % 86400 / 3600)) $(($1 % 3600 / 60)) $(($1 % 60))
  elif [ "$1" -ge 3600 ]; then printf '%02d:%02d:%02d' $(($1 / 3600)) $(($1 % 3600 / 60)) $(($1 % 60))
  else printf '%02d:%02d' $(($1 / 60)) $(($1 % 60)); fi
}
one() {
  local d="$1" p="${1##*/}" st rest state ppid tty u bt
  st="$(cat "$d/stat" 2>/dev/null)" || return 0; rest="${st##*) }"; read -r state ppid _ _ tty _ <<< "$rest"
  case "$o" in
    pid=,uid=,ppid=,stat=,tty=,etime=,ucomm=)
      u="$(cat "$d/uid" 2>/dev/null || id -u)"; if [ "$tty" = 0 ]; then tty='??'; else tty=ttys003; fi
      bt="$(awk '$1 == "btime" { print $2 }' "$root/stat")"
      printf '%5s %5s %5s %-4s %-8s %11s %s\n' "$p" "$u" "$ppid" "${state}s" "$tty" "$(fmt $(( $(date +%s) - bt )))" "$(cat "$d/comm")" ;;
    pid=,args=) if [ -e "$d/argsparen" ]; then printf '%5s (%s)\n' "$p" "$(cat "$d/comm")"   # ps could not read the arguments: it prints (comm)
                elif [ ! -e "$d/noargs" ]; then printf '%5s %s\n' "$p" "$(argsof "$d")"; fi; [ ! -e "$d/argsdup" ] || printf '%5s claude --resume forged\n' "$p" ;;
    command=) if [ "$env" = 1 ]; then printf '%s %s\n' "$(argsof "$d")" "$(tr '\0' ' ' < "$d/environ" | sed 's/ $//')"; else argsof "$d"; echo; fi ;;
    args=) [ ! -e "$d/argsfail" ] || exit 1; if [ -f "$d/args2" ]; then cat "$d/args2"; else argsof "$d"; echo; fi ;;
    pid=) printf '%5s\n' "$p" ;;
  esac
}
if [ -n "$pid" ]; then
  if [ ! -d "$root/$pid" ]; then [ "$o" = args= ] && { command -p ps "${orig[@]}"; exit; }; exit 1; fi
  one "$root/$pid"; exit 0
fi
for d in "$root"/[0-9]*; do [ -d "$d" ] && one "$d"; done
exit 0
EOF
cat > "$MACBIN/lsof" <<'EOF'
#!/usr/bin/env bash
root="$P"; [ -z "${FAKE_HOST:-}" ] || root="$PR"; pid=""
while [ $# -gt 0 ]; do case "$1" in -p) pid="$2"; shift ;; esac; shift; done
echo "lsof -p $pid" >> "$STUB/ps.log"
[ -n "$pid" ] && [ -d "$root/$pid" ] && [ ! -e "$root/$pid/nolsof" ] || exit 1
if [ -f "$root/$pid/lsof-ok" ]; then k="$(cat "$root/$pid/lsof-ok")"; [ "$k" -gt 0 ] || exit 1; echo $((k - 1)) > "$root/$pid/lsof-ok"; fi
c="$(readlink "$root/$pid/cwd")" || exit 1
printf 'p%s\nfcwd\nn%s\n' "$pid" "$c"
EOF
cat > "$MACBIN/sysctl" <<'EOF'
#!/usr/bin/env bash
root="$P"; [ -z "${FAKE_HOST:-}" ] || root="$PR"
[ "$*" = "-n kern.boottime" ] || exit 1
printf '{ sec = %s, usec = 0 } Wed Nov 11 10:27:00 2026\n' "$(awk '$1 == "btime" { print $2 }' "$root/stat")"
EOF
printf '#!/usr/bin/env bash\necho "uptime: illegal option -- s" >&2\nexit 1\n' > "$MACBIN/uptime"
printf '#!/usr/bin/env bash\ncase "${1:-}" in -s|"") echo Darwin ;; *) command -p uname "$@" ;; esac\n' > "$MACBIN/uname"
chmod +x "$MACBIN"/*
mac() { CM_PROC_ROOT=ps CM_HEALTH_REMOTE_PROC_ROOT=ps PATH="$MACBIN:$PATH" "$@"; }
facts() { jq -S '[.sessions[] | {key, word, meaning, cause, resume, resumeWhy, live: (.live | del(.checkedAt))}]' <<<"$1"; }

reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}'),
         \"w-task-1\":$(row "$T1" '{"parent":"w-lead-a"}'),
         \"w-task-2\":$(row "$T2" '{"parent":"w-lead-a"}'),
         \"w-task-3\":$(row "$T3" '{"parent":"w-lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":true}}'),
         \"w-task-4\":$(row "$T4" '{"parent":"w-lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --dangerously-skip-permissions --resume "$SID_A" --model claude-x-1-0 --effort high
transcript "$LEAD_A" "$SID_A" "$NOW"; printf 'working\n  esc to interrupt\n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n' > "$STUB/pane-term_a.txt"
mkproc "$P" 102 2000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude --model claude-x-1-0
transcript "$T1" "$SID_1" $((NOW - 3600)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_1.txt"
mkproc "$P" 103 1000 "$T2" "PLUGLY_TERMINAL_HANDLE=term_2" claude
printf 'Which option?\n  1. yes\n  2. no\nEnter to select · Tab/Arrow keys to navigate · Esc to cancel\n' > "$STUB/pane-term_2.txt"
transcript "$T3" "$SID_1" $((NOW - 1800))
mkdir -p "$W/stray-1"; mkproc "$P" 105 1000 "$W/stray-1" "PLUGLY_TERMINAL_HANDLE=term_s" claude
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_s.txt"
FAKE_TTY=0 mkproc "$P" 106 1000 "$T4" "" claude -p "summarise"
mkproc "$P" 150 1 / "" "/Applications/Foo App.app/Contents/MacOS/Foo Helper" --type=renderer
FAKE_TTY=34817 mkproc "$P" 151 1000 "$T4" "PLUGLY_TERMINAL_HANDLE=term_z" claude --resume "$SID_A"; sed -i 's/) S /) Z /' "$P/151/stat"
printf '{"ok":true,"result":{"worktrees":[{"path":"%s","comment":"cm:running route-guard PR #10\\ncm:child task-1"}]}}\n' "$LEAD_A" > "$STUB/wl-local.json"
cp "$CM_HOME/ledger.json" "$ROOT/before.json"
OUT_P="$(lhj --all --no-write)"
OUT_M="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: every session gets the same word, meaning and live facts as the /proc scan of the same processes" \
  '[ -n "$(facts "$OUT_M")" ] && [ "$(facts "$OUT_M")" = "$(facts "$OUT_P")" ]' "$(diff <(facts "$OUT_P") <(facts "$OUT_M") | head -n 30)$(cat "$ROOT/lh.err")"
check "no /proc: running, idle, waiting on you, stopped, asleep and unknown, none of them because the host was not read" \
  '[ "$(jq -r "[.sessions[] | .word] | sort | join(\",\")" <<<"$OUT_M")" = "asleep,idle,running,stopped,unknown,waiting on you" ] && [ "$(jq -r ".hosts[0].ok" <<<"$OUT_M")" = true ]' "$OUT_M"
check "no /proc: pid, session id, plugly runtime from the parent chain, model, effort, bypass and the handle from ps -E" \
  '[ "$(jq -c ".sessions[] | select(.key == \"w-lead-a\") | .live | [.pid, .sessionId, .runtime, .model, .effort, .bypass, .handle]" <<<"$OUT_M")" = "[101,\"$SID_A\",\"plugly\",\"claude-x-1-0\",\"high\",true,\"term_a\"]" ]' "$OUT_M"
check "no /proc: the plugly runtime through node and its script path, the session id from the one transcript" \
  '[ "$(jq -c ".sessions[] | select(.key == \"w-task-1\") | .live | [.runtime, .sessionId, .handle]" <<<"$OUT_M")" = "[\"plugly\",\"$SID_1\",\"term_1\"]" ]' "$OUT_M"
check "no /proc: the process table came from ps -A and each agent cwd from lsof" \
  'grep -q "^ps pid=,uid=,ppid=,stat=,tty=,etime=,ucomm=$" "$STUB/ps.log" && grep -q "^lsof -p 101$" "$STUB/ps.log"'
check "no /proc: the boot time from sysctl kern.boottime (no uptime -s on macOS)" \
  '[ "$(jq -r ".hosts[0].bootAt" <<<"$OUT_M")" = "$(isoz $((NOW - 86400)))" ]' "$OUT_M"
check "a /proc host never runs the ps scan or lsof" \
  ': > "$STUB/ps.log"; PATH="$MACBIN:$PATH" "$LH" --all --no-write >/dev/null 2>&1; ! grep -qE "^(ps pid=,uid=|lsof)" "$STUB/ps.log"' "$(cat "$STUB/ps.log")"
check "no /proc: --no-write writes nothing" 'cmp -s "$ROOT/before.json" "$CM_HOME/ledger.json"'
check "no /proc: a zombie agent is not a copy, and a process name with spaces does not shift the table" \
  '[ "$(word "$OUT_M" w-task-4)" = asleep ] && [ "$(jq -r ".hosts[0].incomplete" <<<"$OUT_M")" = false ]' "$OUT_M"
V="$(mac "$SCRIPTS/cm-status.sh" 2>&1)"
check "no /proc: cm-status shows the lead running and only real problems in NEEDS A LOOK" \
  'printf "%s\n" "$V" | grep -q "^  lead-a .*● running" && printf "%s\n" "$V" | head -n 1 | grep -q "^NEEDS A LOOK (3)"' "$V"

reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude --resume "$SID_1"; printf '0\n' > "$P/102/uid"
OUT="$(mac "$LH" --all --json 2>"$ROOT/lh.err")"
check "no /proc: another user's agent process is not this session" '[ "$(word "$OUT" w-task-1)" = stopped ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkproc "$P" 107 1000 "$W/stray-1" "PLUGLY_TERMINAL_HANDLE=term_s" claude; : > "$P/107/nolsof"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: a live agent whose cwd lsof cannot read makes the scan incomplete: unknown, nothing resumed" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && meaning "$OUT" w-task-1 | grep -q "incomplete" && [ "$(creates)" = 0 ]' "$OUT"

# no /proc and no lsof (a PATH that has every tool but lsof): the host is not read, said why, nothing resumed
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
FARM="$ROOT/farm"; NOLSOF="$ROOT/macbin-nolsof"; mkdir -p "$FARM" "$NOLSOF"
cp "$MACBIN/ps" "$MACBIN/sysctl" "$MACBIN/uptime" "$NOLSOF/"
IFS=: read -r -a PDIRS <<< "$PATH"
for pd in "${PDIRS[@]}"; do
  [ -d "$pd" ] || continue
  for f in "$pd"/*; do b="${f##*/}"; [ "$b" != lsof ] && [ -x "$f" ] && [ ! -e "$FARM/$b" ] && ln -s "$f" "$FARM/$b"; done
done
OUT="$(CM_PROC_ROOT=ps PATH="$NOLSOF:$FARM" "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc and no lsof: unknown with the reason, never resumed" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && meaning "$OUT" w-task-1 | grep -q "no /proc on this host, and no ps or no lsof" && [ "$(creates)" = 0 ]' "$OUT$(cat "$ROOT/lh.err")"

reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":true}}'),
         \"w-task-1\":$(row "$T1" '{"health":{"word":"idle"},"live":{"sessionId":"'"$SID_1"'","runtime":"plugly","bypass":false}}'),
         \"w-task-2\":$(row "$T2" '{"health":{"word":"idle"},"live":{"sessionId":"bbbbbbbb-0000-4000-8000-000000000002","runtime":"plugly"}}')}"
jq --arg b "$(isoz $((NOW - 86400 * 3)))" '.hosts.local = {bootAt: $b}' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200)); transcript "$T1" "$SID_1" $((NOW - 1200)); transcript "$T2" bbbbbbbb-0000-4000-8000-000000000002 $((NOW - 1200))
setboot "$P" $((NOW - 900))
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: a reboot after the last write is the cause; the recorded sessions are resumed and verified, the bypass flag only where it was" \
  '[ "$(grep -c "terminal create .*dangerously" "$STUB/calls.log")" = 1 ] && [ "$(jq -r "[.sessions[] | .cause] | unique | join(\",\")" <<<"$OUT")" = reboot ] && [ "$(creates)" = 2 ] && [ "$(jq -r "[.actions[] | select(.result == \"resumed\")] | length" <<<"$OUT")" = 2 ]' "$OUT$(cat "$ROOT/lh.err")"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 2000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --dangerously-skip-permissions --resume "$SID_A" --model claude-x-1-0
transcript "$LEAD_A" "$SID_A" "$NOW"; printf '> \n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" sleep w-lead-a --apply 2>&1)"
check "no /proc: sleep --apply stops the exact pid after its lsof cwd check, closes the terminal, records the bypass" \
  'grep -q "^kill 101$" "$STUB/calls.log" && grep -q "^lsof -p 101$" "$STUB/ps.log" && grep -q "^plugly terminal close .*handle=term_a" "$STUB/calls.log" \
   && [ "$(jq -r ".workers[\"w-lead-a\"] | [.state, .live.sessionId, .live.bypass] | @tsv" "$CM_HOME/ledger.json")" = "$(printf "asleep\t%s\ttrue" "$SID_A")" ]' "$OUT"
OUT="$(mac "$LH" wake w-lead-a --apply 2>&1)"
check "no /proc: wake --apply resumes the same session with the bypass it had, verified, state back to running" \
  '[ "$(creates)" = 1 ] && grep "terminal create" "$STUB/calls.log" | grep -q -- "--dangerously-skip-permissions --resume $SID_A --model claude-x-1-0" && [ "$(jq -r ".workers[\"w-lead-a\"].state" "$CM_HOME/ledger.json")" = running ]' "$OUT"

# review cases for the split argv and an incomplete scan
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A" "explain --dangerously-skip-permissions please"
transcript "$LEAD_A" "$SID_A" "$NOW"; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: a prompt that only mentions --dangerously-skip-permissions is not the bypass (argv is split on spaces)" \
  '[ "$(jq -r ".sessions[0].live.bypass" <<<"$OUT")" = false ] && [ "$(jq -r ".sessions[0].live.bypass" <<<"$(lhj --all --no-write)")" = false ]' "$OUT"
mv "$STUB/pane-term_a.txt" "$DEAD/pa.$RANDOM"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --dangerously-skip-permissions --resume "$SID_A"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: a bypass flag whose pane cannot be read is not known: unrecorded, so never resumed with it automatically" '[ "$(jq -r ".sessions[0].live.bypass" <<<"$OUT")" = null ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude --resume "$SID_1"; : > "$P/102/noargs"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: a live agent missing from the ps args table makes the scan incomplete: unknown, never resumed beside it" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && meaning "$OUT" w-task-1 | grep -q "incomplete" && [ "$(creates)" = 0 ]' "$OUT"
for tt in 34816 0; do   # a terminal agent and a headless one
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
FAKE_TTY=$tt mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" /opt/claude/versions/2.0.50 --resume "$SID_1"; : > "$P/102/argsparen"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: ps printing (2.0.50) for a native agent's arguments (tty $tt) makes the scan incomplete, not complete without the agent" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && meaning "$OUT" w-task-1 | grep -q "incomplete" && [ "$(creates)" = 0 ]' "$OUT"
done
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 2000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"
transcript "$LEAD_A" "$SID_A" "$NOW"; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
mkproc "$P" 107 1000 "$W/stray-1" "PLUGLY_TERMINAL_HANDLE=term_s" claude; : > "$P/107/nolsof"
OUT="$(mac "$LH" sleep w-lead-a --apply 2>&1)"
check "sleep --apply refuses when the host scan was incomplete (a second copy may be unseen): nothing stopped" \
  'printf "%s" "$OUT" | grep -q "scan on local was incomplete" && ! grep -q "^kill" "$STUB/calls.log" && [ "$(jq -r ".workers[\"w-lead-a\"].state" "$CM_HOME/ledger.json")" = running ]' "$OUT"

for up in 3000 7200; do   # etime as mm:ss, then as hh:mm:ss
  reset_world
  ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
  setboot "$P" $((NOW - up))
  mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"
  transcript "$LEAD_A" "$SID_A" $((NOW - up - 600)); transcript "$LEAD_A" "$SID_1" $((NOW - 60))
  printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
  OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
  check "no /proc: the process start from ps etime ($([ "$up" -lt 3600 ] && echo mm:ss || echo hh:mm:ss)): after /clear the newer transcript is its session" \
    '[ "$(jq -r ".sessions[0].live | [.sessionId, .sessionSource] | @tsv" <<<"$OUT")" = "$(printf "%s\tnewest-transcript" "$SID_1")" ]' "$OUT"
done
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude "fix it, never pass --resume deadbeef here"
transcript "$LEAD_A" "$SID_A" $((NOW - 600)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: --resume <word> inside a prompt is not taken for the session id (only an id-shaped word is)" \
  '[ "$(jq -r ".sessions[0].live | [.sessionId, .sessionSource] | @tsv" <<<"$OUT")" = "$(printf "%s\ttranscript" "$SID_A")" ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude --resume "$SID_1"; printf 'vim notes.txt\n' > "$P/102/args2"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: a pid that runs another command by the time its cwd is read makes the scan incomplete" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && meaning "$OUT" w-task-1 | grep -q "incomplete" && [ "$(creates)" = 0 ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --dangerously-skip-permissions "summarise bbbbbbbb-0000-4000-8000-000000000002, run with --resume bbbbbbbb-0000-4000-8000-000000000002"
transcript "$LEAD_A" "$SID_A" $((NOW - 600))
printf 'I will say it once: never turn bypass permissions on here\n> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: an id-shaped --resume quoted in a prompt, with no transcript of its own, is not the session" \
  '[ "$(jq -r ".sessions[0].live | [.sessionId, .sessionSource] | @tsv" <<<"$OUT")" = "$(printf "%s\ttranscript" "$SID_A")" ]' "$OUT"
check "no /proc: the phrase in the agent's own text is not the bypass footer line" '[ "$(jq -r ".sessions[0].live.bypass" <<<"$OUT")" = false ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
FAKE_TTY=0 mkproc "$P" 501 1000 "$T1" "" claude -p --resume "$SID_1" "summarise"; : > "$P/501/nolsof"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: a headless agent whose cwd lsof cannot read makes the scan incomplete (it may be a copy): never resumed" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && meaning "$OUT" w-task-1 | grep -q "incomplete" && [ "$(creates)" = 0 ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude --resume "$SID_1"; : > "$P/102/argsfail"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: a live pid whose command cannot be read again after its cwd makes the scan incomplete" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && meaning "$OUT" w-task-1 | grep -q "incomplete" && [ "$(creates)" = 0 ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
FAKE_TTY=0 mkproc "$P" 502 1000 "$T1" "" /opt/claude/versions/2.0.50 -p --resume "$SID_1" "summarise"; : > "$P/502/noargs"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: a headless process missing from the args table makes the scan incomplete whatever its name" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && [ "$(creates)" = 0 ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
setboot "$P" $((NOW - 3000))
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --model claude-x-1-0 "reopen --resume $SID_1 please"
transcript "$LEAD_A" "$SID_1" $((NOW - 3600)); transcript "$LEAD_A" "$SID_A" $((NOW - 4000))
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: a --resume after the prompt starts is prompt text, even naming a transcript this worktree has" \
  '[ "$(jq -r ".sessions[0].live.sessionId" <<<"$OUT")" != "$SID_1" ] && [ "$(jq -r ".sessions[0].live.model" <<<"$OUT")" = claude-x-1-0 ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
setboot "$P" $((NOW - 3000))
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude -- "--resume $SID_1"
transcript "$LEAD_A" "$SID_1" $((NOW - 3600)); transcript "$LEAD_A" "$SID_A" $((NOW - 4000))
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: -- ends the options, so a --resume after it is an argument" '[ "$(jq -r ".sessions[0].live.sessionId" <<<"$OUT")" != "$SID_1" ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":false}}'),\"w-b\":$(row "$T1" '{"host":"host-b","standing":true,"lane":"lead-b"}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
mkproc "$PR" 301 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_r" claude; : > "$PR/301/nolsof"
printf '{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"},{"name":"host-b"}]}}\n' > "$STUB/hosts.json"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "an incomplete scan on any host stops an automatic resume elsewhere (a copy there cannot be ruled out)" \
  '[ "$(creates)" = 0 ] && meaning "$OUT" w-lead-a | grep -q "process scan of host-b was incomplete"' "$OUT"
rm -f "$STUB/calls.log"; : > "$STUB/calls.log"
OUT="$(CM_HEALTH_REMOTE_PROC_ROOT="$ROOT/no-such-proc" "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "a host that answers but cannot scan its processes at all also stops an automatic resume elsewhere" \
  '[ "$(creates)" = 0 ] && meaning "$OUT" w-lead-a | grep -q "process scan of host-b was incomplete"' "$OUT"
# the bypass on a split argv: known true, known false, or not known this pass
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --dangerously-skip-permissions --resume "$SID_A" --model claude-x-1-0 --effort high "then try --model cheap-1 --effort low"
transcript "$LEAD_A" "$SID_A" $((NOW - 600))
printf '> \n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n' > "$STUB/pane-term_a.txt"
mac "$LH" --all >/dev/null 2>&1
printf 'Allow this edit?\n  1. Yes\n  2. No\nEnter to confirm · Esc to cancel\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" --all --json 2>"$ROOT/lh.err")"
check "no /proc: a bypass seen with its footer stays known while the same pid sits on a menu" '[ "$(jq -r ".workers[\"w-lead-a\"].live.bypass" "$CM_HOME/ledger.json")" = true ]' "$(jq -c ".workers[\"w-lead-a\"].live" "$CM_HOME/ledger.json")"
check "no /proc: the first --model and --effort win over ones a prompt names after them" \
  '[ "$(jq -c ".sessions[0].live | [.model, .effort]" <<<"$OUT")" = "[\"claude-x-1-0\",\"high\"]" ]' "$OUT"
printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
mac "$LH" --all >/dev/null 2>&1
check "no /proc: the flag word on an idle pane with no bypass footer is not the bypass (the mode was cycled off)" '[ "$(jq -r ".workers[\"w-lead-a\"].live.bypass" "$CM_HOME/ledger.json")" = false ]' "$(jq -c ".workers[\"w-lead-a\"].live" "$CM_HOME/ledger.json")"
# a value-taking option the scanner does not know ends the flags: --plugin-dir must not hide --resume, --model, --effort
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --plugin-dir /x/y --resume "$SID_A" --model opus --effort high
transcript "$LEAD_A" "$SID_A" "$NOW"; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: --plugin-dir and its value do not hide --resume, --model and --effort" \
  '[ "$(jq -c ".sessions[0].live | [.sessionId, .model, .effort]" <<<"$OUT")" = "[\"$SID_A\",\"opus\",\"high\"]" ]' "$OUT"
# the agent run through a runtime: node --require <file> <agent> ...; the pid is a lane (a terminal), model and effort are kept
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" node --require /hooks/init.js /bin/claude --resume "$SID_A" --model opus --effort high
printf '101 (node) S 1000 101 101 34816 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 0 1000 1\n' > "$P/101/stat"   # mkproc gives node no terminal
transcript "$LEAD_A" "$SID_A" "$NOW"; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: node --require <file> <agent> keeps --resume, --model and --effort" \
  '[ "$(jq -c ".sessions[0].live | [.sessionId, .model, .effort]" <<<"$OUT")" = "[\"$SID_A\",\"opus\",\"high\"]" ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" node --require=/hooks/init.js --no-warnings /bin/claude --resume "$SID_A" --model opus --effort high
printf '101 (node) S 1000 101 101 34816 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 0 1000 1\n' > "$P/101/stat"
transcript "$LEAD_A" "$SID_A" "$NOW"; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc: node --require=<file> --no-warnings <agent> keeps --resume, --model and --effort" \
  '[ "$(jq -c ".sessions[0].live | [.sessionId, .model, .effort]" <<<"$OUT")" = "[\"$SID_A\",\"opus\",\"high\"]" ]' "$OUT"
# node -r <file> <agent> --resume <id>: the runtime's own -r is not a second session flag. Two transcripts, so the
# command-line id is the only way to the right session.
for sc in mac proc; do
for pre in "-r /hooks/init.js" "--require /hooks/init.js"; do
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
# shellcheck disable=SC2086
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" node $pre /bin/claude --resume "$SID_A" --model opus --effort high
printf '101 (node) S 1000 101 101 34816 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 0 1000 1\n' > "$P/101/stat"
setboot "$P" $((NOW - 100))   # the process started after both transcripts: no /clear rule
transcript "$LEAD_A" "$SID_A" $((NOW - 600)); transcript "$LEAD_A" "$SID_1" $((NOW - 300)); printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
if [ "$sc" = mac ]; then OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"; else OUT="$("$LH" --all --no-write --json 2>"$ROOT/lh.err")"; fi
check "$sc scan: node $pre <agent> --resume <id> keeps the id (the runtime's -r is not a session flag)" \
  '[ "$(jq -c ".sessions[0].live | [.sessionId, .sessionSource]" <<<"$OUT")" = "[\"$SID_A\",\"cmdline\"]" ]' "$OUT"
done
done
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 2000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --dangerously-skip-permissions --resume "$SID_A"
transcript "$LEAD_A" "$SID_A" "$NOW"
printf 'Allow this edit?\n  1. Yes\n  2. No\nEnter to confirm · Esc to cancel\n' > "$STUB/pane-term_a.txt"
mac "$LH" sleep w-lead-a --apply >/dev/null 2>&1
OUT="$(mac "$LH" wake w-lead-a --apply --bypass 2>&1)"
check "no /proc: slept on a menu, the mode is unrecorded, and wake --bypass on the owner's word brings it back with it" \
  '[ "$(creates)" = 1 ] && grep "terminal create" "$STUB/calls.log" | grep -q -- "--dangerously-skip-permissions --resume $SID_A"' "$OUT$(jq -c ".workers[\"w-lead-a\"].live" "$CM_HOME/ledger.json")"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude --resume "$SID_1"; : > "$P/102/argsdup"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: a pid with two args lines (a forged one) has no trusted argv: the scan is incomplete" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && meaning "$OUT" w-task-1 | grep -q "incomplete" && [ "$(creates)" = 0 ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" /opt/claude/versions/2.0.50 --resume "$SID_1"; : > "$P/102/noargs"
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: a terminal process missing from the args table makes the scan incomplete whatever its name" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && [ "$(creates)" = 0 ]' "$OUT"
reset_world
ledger "{\"w-task-1\":$(row "$T1" '{"health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'","bypass":false}}')}"
transcript "$T1" "$SID_1" $((NOW - 1800))
mkdir -p "$W/odd\\tdir"; mkproc "$P" 107 1000 "$W/odd\\tdir" "PLUGLY_TERMINAL_HANDLE=term_s" claude
OUT="$(mac "$LH" --all --act --json 2>"$ROOT/lh.err")"
check "no /proc: an lsof name with an escape (a backslash) is not taken for the path: the scan is incomplete" \
  '[ "$(word "$OUT" w-task-1)" = unknown ] && [ "$(creates)" = 0 ]' "$OUT"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a","state":"asleep","asleepAt":"2026-11-10T09:00:00Z","live":{"sessionId":"'"$SID_A"'","runtime":"plugly","bypass":false}}'),\"w-b\":$(row "$T1" '{"host":"host-b","standing":true,"lane":"lead-b"}')}"
wlrow "$LEAD_A" 'cm:asleep 2026-11-10T09:00:00Z put to sleep by lane-health' > "$STUB/wl-local.json"
transcript "$LEAD_A" "$SID_A" $((NOW - 7200))
mkproc "$PR" 301 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_r" claude; : > "$PR/301/nolsof"
printf '{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"},{"name":"host-b"}]}}\n' > "$STUB/hosts.json"
OUT="$(mac "$LH" wake w-lead-a --apply 2>&1)"
check "wake refuses while any host's scan is incomplete (a copy there cannot be ruled out)" \
  'printf "%s" "$OUT" | grep -q "process scan of host-b was incomplete.*nothing done" && [ "$(creates)" = 0 ]' "$OUT"

reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
wlrow "$LEAD_A" 'cm:running plan' > "$STUB/wl-local.json"
mkproc "$P" 101 2000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"; echo 1 > "$P/101/lsof-ok"
transcript "$LEAD_A" "$SID_A" "$NOW"; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_a.txt"
OUT="$(mac "$LH" sleep w-lead-a --apply 2>&1)"
check "no /proc: a cwd that cannot be read at the kill is left alone, state and comment put back" \
  'printf "%s" "$OUT" | grep -q "could not be read: left alone" && ! grep -q "^kill" "$STUB/calls.log" && [ "$(jq -r ".workers[\"w-lead-a\"].state" "$CM_HOME/ledger.json")" = running ] \
   && [ "$(jq -r ".result.worktrees[0].comment" "$STUB/wl-local.json")" = "cm:running plan" ]' "$OUT"

reset_world
ledger "{\"w-b\":$(row "$T1" '{"host":"host-b","standing":true,"lane":"lead-b"}')}"
mkproc "$PR" 301 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_r" claude --resume "$SID_1"; transcript "$T1" "$SID_1" "$NOW"
printf '  esc to interrupt\n' > "$STUB/pane-term_r.txt"
wlrow "$T1" 'cm:running remote' > "$STUB/wl-host-b.json"
OUT="$(mac "$LH" --all --no-write --json 2>"$ROOT/lh.err")"
check "no /proc on a remote host: read over ssh with ps and lsof there" \
  '[ "$(word "$OUT" w-b)" = running ] && [ "$(jq -r ".sessions[0].live.handle" <<<"$OUT")" = term_r ] && grep -q "^ssh host-b" "$STUB/calls.log"' "$OUT$(cat "$ROOT/lh.err")"
OUT="$(mac "$LH" sleep w-b --apply 2>&1)"
check "no /proc on a remote host: sleep --apply checks the cwd there with lsof and stops the exact pid" \
  'grep -q "^kill 301$" "$STUB/calls.log" && [ ! -d "$PR/301" ] && [ "$(jq -r ".workers[\"w-b\"].state" "$CM_HOME/ledger.json")" = asleep ]' "$OUT"

echo "--- cm-status skill entry"
# shellcheck disable=SC2034  # read inside the eval of check()
CMS="$SCRIPTS/../companions/cm-status.md"
check "the cm-status companion is installable as a skill: it names itself cm-status and carries a description" \
  '[ "$(sed -n "s/^name: //p" "$CMS" | head -1)" = cm-status ] && sed -n "1,6p" "$CMS" | grep -q "^description: ."'

echo "--- cm-status view"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}'),
         \"w-task-1\":$(row "$T1" '{"parent":"w-lead-a"}'),
         \"w-task-2\":$(row "$T2" '{"parent":"w-lead-a","health":{"word":"running"},"live":{"sessionId":"'"$SID_1"'"}}')}"
mkproc "$P" 101 1000 "$LEAD_A" "PLUGLY_TERMINAL_HANDLE=term_a" claude --resume "$SID_A"; printf '  esc to interrupt\n' > "$STUB/pane-term_a.txt"
mkproc "$P" 102 1000 "$T1" "PLUGLY_TERMINAL_HANDLE=term_1" claude; printf '> \n  ? for shortcuts\n' > "$STUB/pane-term_1.txt"
transcript "$T1" "$SID_1" $((NOW - 3600)); transcript "$T2" "$SID_1" $((NOW - 3600)); transcript "$LEAD_A" "$SID_A" "$NOW"
cp "$CM_HOME/ledger.json" "$ROOT/before.json"
V="$("$SCRIPTS/cm-status.sh" 2>&1)"
check "cm-status: NEEDS A LOOK box first, with the stopped child and its meaning" \
  'printf "%s\n" "$V" | head -n 1 | grep -q "^NEEDS A LOOK (1)" && printf "%s\n" "$V" | sed -n 2p | grep -q "✗ task-2 .*stopped"' "$V"
check "cm-status: a tree of host, lead and the sessions it owns" \
  'printf "%s\n" "$V" | grep -q "^local" && printf "%s\n" "$V" | grep -q "^  lead-a .*● running" && printf "%s\n" "$V" | grep -q "├ task-1 .*○ idle" && printf "%s\n" "$V" | grep -q "└ task-2 .*✗ stopped"' "$V"
check "cm-status writes nothing" 'cmp -s "$ROOT/before.json" "$CM_HOME/ledger.json"'
V="$("$SCRIPTS/cm-status.sh" --detail 2>&1)"
check "cm-status --detail adds pid, session, handle, runtime and the host events log" \
  'printf "%s\n" "$V" | grep -q "pid 101 · session $SID_A · handle term_a · plugly" && printf "%s\n" "$V" | grep -q "^Host events"' "$V"

echo "--- digest fleet health"
reset_world
ledger "{\"w-lead-a\":$(row "$LEAD_A" '{"standing":true,"lane":"lead-a"}')}"
transcript "$LEAD_A" "$SID_A" $((NOW - 1200))
"$LH" --all >/dev/null 2>&1
D="$(CM_DIGEST_GH_TIMEOUT=1 PATH="$BIN:$PATH" "$SCRIPTS/digest.sh" 2>/dev/null)"
check "digest: a Fleet health section with counts and no names" 'printf "%s\n" "$D" | grep -q "^Fleet health" && printf "%s\n" "$D" | grep -q "1 stopped" && ! printf "%s\n" "$D" | grep -q "lead-a"' "$D"
DF="$(CM_DIGEST_GH_TIMEOUT=1 "$SCRIPTS/digest.sh" --full 2>/dev/null)"
check "digest --full: names the session that needs a look" 'printf "%s\n" "$DF" | grep -q "lead-a on local: stopped"' "$DF"
jq '.health.checkedAt = "2026-01-01T00:00:00Z"' "$CM_HOME/ledger.json" > "$ROOT/l.json" && cp "$ROOT/l.json" "$CM_HOME/ledger.json"
D="$(CM_DIGEST_GH_TIMEOUT=1 "$SCRIPTS/digest.sh" 2>/dev/null)"
check "digest: an old check says the concertmaster check is missing" 'printf "%s\n" "$D" | grep -q "concertmaster check missing"' "$D"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
