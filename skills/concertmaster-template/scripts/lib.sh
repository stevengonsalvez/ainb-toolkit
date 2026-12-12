#!/usr/bin/env bash
# shellcheck shell=bash
# Shared helpers for concertmaster scripts. Sourced, never executed.
# Portable: bash 3.2 (macOS default) and Linux. No GNU-only flags.
#
# Config: one YAML file, found in this order:
#   $CM_CONFIG, <skill>/config.yaml (next to scripts/), $CM_HOME/config.yaml
# (CM_HOME here is the env value or ~/.concertmaster; config state_dir then
# moves it for everything else).
# It is read once per source with yq (mikefarah v4, or any yq that prints JSON
# with -o=json) into JSON, then queried with jq. An env var always beats the
# file, so tests and one-off runs can override any single value.
# No config and no env: every project value is empty and the org filter
# matches nothing, so teardown and discover fail closed.

_cm_home_env="${CM_HOME:-}"
CM_HOME="${CM_HOME:-$HOME/.concertmaster}"

_cm_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cm_warn() { printf 'concertmaster: %s\n' "$*" >&2; }

# cm_proc_root: where /proc is. CM_PROC_ROOT replaces it with CM_TEST=1 only (tests).
cm_proc_root() {
  if [ "${CM_TEST:-}" = 1 ] && [ -n "${CM_PROC_ROOT:-}" ]; then printf '%s' "$CM_PROC_ROOT"; else printf '/proc'; fi
}

# cm_claude_pids <proc-root> [pgrep options]: pids of real claude agents, one per line. `pgrep -x claude`
# matches the process NAME (comm) only, and Claude Code's Bash tool runs its embedded grep and find helpers
# by re-executing the claude binary with argv[0] = ugrep or bfs: comm is still claude, the helper lives 2 to
# 3 seconds in the cwd of whichever lane ran the grep, and it made a false "DUPLICATE live agents" row
# (seen on a live host). A pid counts only when comm is claude (pgrep) AND the basename of the first
# element of its NUL-separated cmdline is claude (a path with spaces is one element; a process title such
# as "claude --resume" counts by its first word). A pid that exited since pgrep is dropped; an empty cmdline
# (zombie) is dropped; a cmdline that cannot be read keeps the pid (it cannot be told apart, and "a claude
# may be alive" is the safe side for every caller). With no /proc (macOS) the pgrep list is returned as is.
# Extra arguments go to pgrep (-u UID). Returns 0 (also for no match), 127 with no pgrep, else pgrep's
# status above 1, so a caller can fail closed.
cm_claude_pids() {
  local root=$1 pids rc p a0
  shift
  command -v pgrep >/dev/null 2>&1 || return 127
  pids=$(pgrep "$@" -x claude 2>/dev/null); rc=$?
  [ "$rc" -le 1 ] || return "$rc"
  if [ ! -d "$root" ]; then
    for p in $pids; do printf '%s\n' "$p"; done
    return 0
  fi
  for p in $pids; do
    [ -d "$root/$p" ] || continue
    if [ ! -r "$root/$p/cmdline" ]; then printf '%s\n' "$p"; continue; fi
    a0=""
    { IFS= read -r -d '' a0 < "$root/$p/cmdline"; } 2>/dev/null || true
    [ -n "$a0" ] || continue
    case "$a0" in   # claude, a path ending in /claude (spaces allowed), or a process title that starts that way
      claude|*/claude|claude\ *|*/claude\ *) printf '%s\n' "$p" ;;
    esac
  done
  return 0
}

# cm_config_file: print the config path in use, or return 1.
cm_config_file() {
  local f
  for f in "${CM_CONFIG:-}" "$_cm_lib_dir/../config.yaml" "$CM_HOME/config.yaml"; do
    if [ -n "$f" ] && [ -r "$f" ]; then printf '%s\n' "$f"; return 0; fi
  done
  return 1
}

CM_CONFIG_FILE="$(cm_config_file || true)"
CM_CFG_JSON='{}'
CM_CFG_BROKEN=0
if [ -n "$CM_CONFIG_FILE" ]; then
  if command -v yq >/dev/null 2>&1; then
    if ! CM_CFG_JSON="$(yq -o=json -I=0 '.' "$CM_CONFIG_FILE" 2>/dev/null)"; then
      cm_warn "yq failed on config $CM_CONFIG_FILE; using defaults"
      CM_CFG_JSON='{}'; CM_CFG_BROKEN=1
    fi
    printf '%s' "$CM_CFG_JSON" | jq -e 'type == "object"' >/dev/null 2>&1 || {
      cm_warn "config $CM_CONFIG_FILE did not parse as a YAML map; using defaults"
      CM_CFG_JSON='{}'; CM_CFG_BROKEN=1
    }
  else
    cm_warn "yq not found: config $CM_CONFIG_FILE ignored, using env and defaults"
    CM_CFG_BROKEN=1
  fi
fi

# cm_cfg <jq path> [default]: a scalar from the config, else the default.
# Lists come back space-joined. Example: cm_cfg .github.org
cm_cfg() {
  local v
  v="$(printf '%s' "$CM_CFG_JSON" | jq -r "($1) // empty | if type == \"array\" then join(\" \") elif type == \"object\" then tojson else tostring end" 2>/dev/null || true)"
  printf '%s' "${v:-${2:-}}"
}

# cm_cfg_json <jq path> [default-json]: a value as compact JSON.
cm_cfg_json() {
  local v
  v="$(printf '%s' "$CM_CFG_JSON" | jq -c "($1) // empty" 2>/dev/null || true)"
  printf '%s' "${v:-${2:-null}}"
}

# cm_resolve_self_host <name>: the host-list name of the box a configured self_host names. The box running a script is
# always `local` in the CLI's host list and in cm_fleet_worktrees; a fleet name (claude-hetzner) means `local` when this
# machine answers as that name: `hostname -s`, hosts.per_host.<name>.hostname or a health.host_aliases name. Any other
# name (a remote host, or an unset one) is printed unchanged.
cm_resolve_self_host() {
  local h="${1:-}" hn
  if [ -z "$h" ] || [ "$h" = local ]; then printf '%s' "$h"; return 0; fi
  hn="$(hostname -s 2>/dev/null || hostname 2>/dev/null)"; hn="$(printf '%s' "${hn%%.*}" | tr '[:upper:]' '[:lower:]')"
  if [ -n "$hn" ] && printf '%s' "$CM_CFG_JSON" | jq -e --arg h "$h" --arg n "$hn" '
       ([$h, (.hosts.per_host[$h].hostname // empty | tostring)] + ((.health.host_aliases[$h] // []) | if type == "array" then . else [] end))
       | map(tostring | ascii_downcase | split(".")[0]) | index($n) != null' >/dev/null 2>&1; then
    printf 'local'
  else
    printf '%s' "$h"
  fi
}

# cm_plugly_repo [default]: project repo name (CM_PLUGLY_REPO, else worktrees.plugly_repo).
cm_plugly_repo() {
  local v="${CM_PLUGLY_REPO:-}"
  [ -n "$v" ] || v="$(cm_cfg .worktrees.plugly_repo)"
  printf '%s' "${v:-${1:-}}"
}

# state_dir (config) moves CM_HOME unless CM_HOME came from the environment.
if [ -z "$_cm_home_env" ]; then
  _cm_sd="$(cm_cfg .state_dir)"
  # shellcheck disable=SC2088
  case "$_cm_sd" in "~/"*) _cm_sd="$HOME/${_cm_sd#\~/}" ;; esac
  [ -n "$_cm_sd" ] && CM_HOME="$_cm_sd"
fi

# Project values. Env wins over config.
CM_ORG="${CM_ORG:-$(cm_cfg .github.org)}"
CM_REPO="${CM_REPO:-$(cm_cfg .github.main_repo)}"
CM_PROJECT="${CM_PROJECT:-$(cm_cfg .project.name project)}"
# This project's id (config project.id), stamped on the ledger as `project` and checked by
# cm_ledger_guard. Unset: no ledger is judged foreign (legacy configs keep working).
CM_PROJECT_ID="${CM_PROJECT_ID:-$(cm_cfg .project.id)}"
CM_OWNER_NAME="${CM_OWNER_NAME:-$(cm_cfg .project.owner.name owner)}"
CM_OWNER_ID="${CM_OWNER_ID:-$(cm_cfg .project.owner.id owner)}"
CM_TZ="${CM_TZ:-$(cm_cfg .schedule.timezone UTC)}"
CM_TZ_LABEL="${CM_TZ_LABEL:-$(cm_cfg .schedule.timezone_label "$CM_TZ")}"
# Space-separated shell globs of org repo names that are never in scope.
CM_EXCLUDE_REPOS="${CM_EXCLUDE_REPOS-$(cm_cfg .github.exclude_repo_patterns)}"
# Space-separated shell globs. When set, ONLY matching repos are in scope
# (needed when the owner is a personal account that holds unrelated repos).
# An env CM_ONLY_REPOS only narrows the config list (the intersection); it never adds a repo. With no
# config list (a test run, CM_TEST=1) the env list is used as it is.
_cm_cfg_only="$(cm_cfg .github.only_repos)"
if [ -n "${CM_ONLY_REPOS:-}" ] && [ -n "$_cm_cfg_only" ]; then
  _cm_env_only="$CM_ONLY_REPOS"; CM_ONLY_REPOS=""
  set -f
  for _r in $_cm_env_only; do
    for _c in $_cm_cfg_only; do
      if [ "$(printf %s "$_r" | tr "[:upper:]" "[:lower:]")" = "$(printf %s "$_c" | tr "[:upper:]" "[:lower:]")" ]; then CM_ONLY_REPOS="${CM_ONLY_REPOS:+$CM_ONLY_REPOS }$_c"; break; fi
    done
  done
  set +f
  # an env list that shares nothing with the config matches nothing (never the whole config list)
  [ -n "$CM_ONLY_REPOS" ] || CM_ONLY_REPOS="/no-repo/"
  unset _r _c _cm_env_only
else
  CM_ONLY_REPOS="${CM_ONLY_REPOS:-$_cm_cfg_only}"
fi
# Fail closed: a config must name its allowlist; without one every repo under the account would be in
# scope. Only a test run (CM_TEST=1) may use a config without it. Checked (and warned about, once) when
# a repo is matched, so scripts that never match a repo stay quiet.
CM_SCOPE_UNSET=0
# No config file at all is no allowlist either (an env CM_ONLY_REPOS alone does not count).
if [ "${CM_TEST:-}" != 1 ] && { [ -z "$CM_CONFIG_FILE" ] || [ -z "$(cm_cfg .github.only_repos)" ]; }; then CM_SCOPE_UNSET=1; fi
# cm_scope_ok: false (with one warning) when the config cannot say which repos are in scope.
cm_scope_ok() {
  [ "$CM_CFG_BROKEN" -eq 0 ] || return 1
  if [ "$CM_SCOPE_UNSET" -eq 1 ]; then
    [ -n "${_cm_scope_warned:-}" ] || { cm_warn "config ${CM_CONFIG_FILE:-(none found)} sets no github.only_repos: nothing is in scope"; _cm_scope_warned=1; }
    return 1
  fi
}
# Extended regex matched against worktree paths (abrupt.sh, waiting.sh).
CM_PATH_MATCH="${CM_PATH_MATCH:-$(cm_cfg .worktrees.path_match)}"
# Space-separated, lowercase agent types that must not run on this project's work
# (config agents.forbidden). Empty = the forbidden-agent census is off.
CM_FORBIDDEN_AGENTS="${CM_FORBIDDEN_AGENTS-$(cm_cfg .agents.forbidden | tr '[:upper:]' '[:lower:]')}"
# The concertmaster's own worktree name: never torn down.
CM_SELF_WORKTREE="${CM_SELF_WORKTREE:-$(cm_cfg .worktrees.self_name concertmaster)}"

# Untracked paths that never make a worktree dirty (census.ignore_untracked): tool scratch that
# every lane writes. Space-separated globs. A leading "/" anchors at the repo root ("/dir/" is a
# prefix, "/a/*.x" matches one level, a "*" never crosses a "/"); otherwise a pattern ending in "/"
# is a directory prefix anywhere, one holding "/" matches the whole path (or its tail), and any
# other matches the file name. Env wins over config; an explicit empty list ignores nothing; an
# absent key takes the default.
# Default: tool scratch (.beads/*.jsonl, which also covers .auto-import-issues.jsonl; .agents/scratch/,
# .plugly/, .wrangler/, *.log) and the bd runtime files a running bd writes: .beads/dolt.gate.lock,
# .beads/embeddeddolt.gate.lock, the .beads/embeddeddolt/ store, .beads/backup.lock, .beads/backup/ and
# the root-level .beads.gate.lock. All are root-anchored: a src/.beads/... lookalike stays real dirt.
# The runtime set matches teardown.sh BD_RUNTIME_PATH_RE and its remote allow-list (keep them in step).
# The *.jsonl entry is census-only: teardown.sh still treats an untracked bd export as precious and
# refuses without --salvage.
CM_IGNORE_UNTRACKED_DEFAULT='/.beads/*.jsonl /.beads/dolt.gate.lock /.beads/embeddeddolt/ /.beads/embeddeddolt.gate.lock /.beads/backup.lock /.beads/backup/ /.beads.gate.lock /.agents/scratch/ /.plugly/ /.wrangler/ *.log'
if [ -z "${CM_IGNORE_UNTRACKED+x}" ]; then
  _cm_ign="$(cm_cfg_json .census.ignore_untracked)"
  if [ -z "$_cm_ign" ] || [ "$_cm_ign" = null ]; then
    CM_IGNORE_UNTRACKED="$CM_IGNORE_UNTRACKED_DEFAULT"
  else
    CM_IGNORE_UNTRACKED="$(printf '%s' "$_cm_ign" | jq -r 'if type == "array" then map(select((type == "string") and (length > 0) and (test("[[:space:]]") | not))) | join(" ") else "" end' 2>/dev/null || true)"
  fi
fi

# Which CLI drives the fleet: config key `cli` (`plugly`, the default). CM_CLI_KIND in the
# environment beats the file, so a test or a one-off run can switch it. Any other value fails closed
# in cm_cli and cm_cli_host (a message on stderr, status 2, nothing printed).
CM_CLI_KIND="${CM_CLI_KIND:-$(cm_cfg .cli plugly)}"

# cm_cli: print the command that runs the configured CLI ($PLUGLY_CLI_COMMAND, else plugly).
# Callers run it once: PLUGLY="$(cm_cli)" || exit 2.
cm_cli() {
  case "$CM_CLI_KIND" in
    plugly)
      if [ -n "${PLUGLY_CLI_COMMAND:-}" ]; then printf '%s\n' "$PLUGLY_CLI_COMMAND"; else printf '%s\n' plugly; fi ;;
    *)
      cm_warn "unknown cli '$CM_CLI_KIND' (config key cli, or CM_CLI_KIND): use plugly"
      return 2 ;;
  esac
}

# cm_cli_host <host>: the host selector words for a CLI call, on one line (nothing for the local
# host). <host> is "local" for this machine, else the environment name.
#   plugly: local -> nothing;   other -> --environment <name>
# plugly's `host list` advertises `--host local` for this machine, but plugly 1.0.0 rejects --host on every
# command the scripts use ("Unknown flag --host for command: worktree list"; the bare call addresses the local
# runtime). Should a later plugly accept it, change the plugly arm here and cli-argv.sh/cli-schema.sh follow.
# Do not quote the result into one argument; use cm_cli_host_into to get an array.
cm_cli_host() {
  local h="${1-}"
  [ -n "$h" ] || { cm_warn "cm_cli_host: an empty host (use local for this machine)"; return 2; }
  case "$CM_CLI_KIND" in
    plugly) [ "$h" = local ] || printf -- '--environment %s\n' "$h" ;;
    *)      cm_warn "unknown cli '$CM_CLI_KIND' (config key cli, or CM_CLI_KIND): use plugly"; return 2 ;;
  esac
}

# cm_cli_host_into <array-name> <host>: cm_cli_host as an array (empty for the local host), for
# "${arr[@]}" at the call. bash 3.2 has no namerefs, so the array is filled by name with eval. The host name stays
# ONE element, whatever characters it holds (an environment name may hold a space).
cm_cli_host_into() {
  local _cm_h="${2-}"
  case "$1" in ''|[0-9]*|_cm_*|*[!A-Za-z0-9_]*) cm_warn "cm_cli_host_into: bad array name '$1'"; return 2 ;; esac
  eval "$1=()"   # a refused host leaves an empty array, never the previous host's selector
  cm_cli_host "$_cm_h" >/dev/null || return $?
  if [ "$_cm_h" = local ]; then eval "$1=()"; else eval "$1=(--environment \"\$_cm_h\")"; fi
}

# cm_wt_dedupe: filter a `worktree list` or `worktree ps` JSON reply on stdin to stdout, keeping ONE row per worktree.
# Why: the fleet CLI can return duplicate rows for one worktree, one of them with `comment` null. A reader that
# takes `[0]` or `first` of a per-worktree match then reads a live worker as MISSING / unowned, so a reader of those
# replies runs this filter on the reply before it looks at a row. The rule, in one place:
#   - rows are the same worktree when they share `path` (else `worktreeId`; a row with neither is never merged);
#   - among duplicates the first row with a non-empty `comment` (not null, not "") wins, the first row when none has one;
#   - the survivor keeps the place of the first duplicate (order is stable), and keeps its other fields, but the fields that
#     say what is RUNNING are merged over every duplicate of that worktree (without it the survivor would drop the
#     other copy's live agent): `agents` concatenated without repeats, `liveTerminalCount` the largest, `childWorktreeIds`
#     the union. A field no duplicate has is not added. `cm_wt_dedupe --no-merge` keeps the pick-one behaviour, for a caller that reads
#     what is running from the raw rows itself;
#   - `result.totalCount`, when it counts rows (is at least the raw row count), drops by the rows removed, so the
#     "totalCount > rows" truncation test does not fire on a list that was whole (a count already below the
#     raw row count counted worktrees and is left alone).
# A valid JSON reply that has no `result.worktrees` array (an `ok:false` error object, say) passes through unchanged, so the
# caller's own checks say why it is unusable. A reply the filter cannot process (not JSON, empty, or the jq program fails)
# FAILS CLOSED: exit 1 and NOTHING on stdout, never the raw input, so a caller cannot read an
# unfiltered duplicate-row list as if it were clean. Every caller treats the failure as an unreadable reply.
# shellcheck disable=SC2016  # the jq program is single-quoted on purpose
CM_WT_DEDUPE_JQ='
  def wtkey($i): if type == "object" and (.path | type) == "string" and .path != "" then "p:" + .path
                 elif type == "object" and (.worktreeId | type) == "string" and .worktreeId != "" then "i:" + .worktreeId
                 else "n:" + ($i | tostring) end;
  def nocomment: ((try .comment catch null) // "") == "";
  def uniqs: reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end);
  def arr($f): if (.[$f] | type) == "array" then .[$f] else [] end;
  def has_f($rows; $f): any($rows[]; type == "object" and has($f));
  def busy: . == "working" or . == "permission" or . == "waiting";
  # two snapshots of the same pane (same paneKey and parentPaneKey) are one agent: the newer updatedAt wins
  def agentkey: if type == "object" and (.paneKey | type) == "string" then "k:" + .paneKey + "|" + ((.parentPaneKey // "") | tostring) else "o:" + tojson end;
  def uniqagents: (reduce .[] as $x ({keys: [], items: []};
      ($x | agentkey) as $k | (.keys | index($k)) as $i
      | if $i == null then .keys += [$k] | .items += [$x]
        elif ($x | type) == "object" and ((.items[$i].updatedAt // "") < ($x.updatedAt // "")) then .items[$i] = $x
        else . end)) | .items;
  def mergeruns($rows):
    if type != "object" then . else
      (if has_f($rows; "agents") then .agents = ([$rows[] | select(type == "object") | arr("agents")[]] | uniqagents) else . end)
      | (if has_f($rows; "childWorktreeIds") then .childWorktreeIds = ([$rows[] | select(type == "object") | arr("childWorktreeIds")[]] | uniqs) else . end)
      | ([$rows[] | select(type == "object") | .liveTerminalCount | numbers]) as $c
      | (if ($c | length) > 0 then .liveTerminalCount = ($c | max) else . end)
      # a busy copy makes the merged row busy, so the status agrees with the merged agents
      | ([$rows[] | select(type == "object") | .status | select(busy)] | first) as $b
      | (if $b != null then .status = $b else . end)
    end;
  if (.result | type) == "object" and (.result.worktrees | type) == "array" then
    .result.worktrees as $w | ($w | length) as $n
    | (reduce range(0; $n) as $i ({order: [], by: {}, all: {}};
        $w[$i] as $r
        | ($r | wtkey($i)) as $k
        | if .by[$k] == null then .order += [$k] | .by[$k] = $r
          else .all[$k] = ((.all[$k] // [.by[$k]]) + [$r])
            | if (.by[$k] | nocomment) and ($r | nocomment | not) then .by[$k] = $r else . end end)) as $g
    | ($g.order | map(. as $k | $g.by[$k] as $s | if $merge and ($g.all[$k] != null) then ($s | mergeruns($g.all[$k])) else $s end)) as $rows
    | .result.worktrees = $rows
    | if (.result.totalCount | type) == "number" and .result.totalCount >= $n
      then .result.totalCount -= ($n - ($rows | length)) else . end
  else . end'
cm_wt_dedupe() {
  local in out merge=true
  [ "${1:-}" != --no-merge ] || merge=false
  in="$(cat)"
  if out="$(printf '%s' "$in" | jq -c --argjson merge "$merge" "$CM_WT_DEDUPE_JQ" 2>/dev/null)" && [ -n "$out" ]; then
    printf '%s\n' "$out"
  else
    cm_warn "cm_wt_dedupe: the reply could not be filtered (not JSON, empty, or the filter failed): not passing it on"
    return 1
  fi
}

# cm_ssh_target <host>: what to give `ssh` to reach a non-local host. ONE rule for every script that opens an ssh session
# to a fleet host (live-agent.sh, discover.sh). In order:
#   1. $CM_SSH_TARGET (one host's alias, given per run);
#   2. the ledger's hosts.<host>.sshTarget, an explicit ssh alias or address for a host whose ssh name differs from both its
#      Plugly name and its hostname;
#   3. the ledger's hosts.<host>.hostname, but ONLY when it is an address (holds a dot or a colon: an FQDN, an IPv4 or
#      IPv6 address). A dotless word is what `hostname -s` prints: the host's identity (the thing teardown.sh and
#      live-agent.sh compare the remote `hostname -s` with), not something DNS or ssh_config has to know, and on a real
#      fleet it did not resolve ("Could not resolve hostname <word>");
#   4. the host name itself, as an ssh alias (a Plugly environment name that ssh_config knows).
# The caller refuses a result that starts with a dash or holds whitespace (never an ssh option or a word list).
# cm_cli_only_hosts: the hosts marked `hosts.per_host.<h>.cli_only: true` (reachable by the fleet CLI, never by ssh), one
# per line. Env CM_CLI_ONLY_HOSTS (space separated) wins. A script that would ssh to one skips it and says so, never fails on it.
cm_cli_only_hosts() {
  if [ -n "${CM_CLI_ONLY_HOSTS+x}" ]; then tr ' ' '\n' <<<"$CM_CLI_ONLY_HOSTS" | grep -v '^$' || true; return 0; fi
  cm_cfg_json '.hosts.per_host | objects | to_entries | map(select(.value | type == "object" and .cli_only == true) | .key)' '[]' \
    | jq -r '.[]' 2>/dev/null || true
}

cm_ssh_target() {
  local h="${1-}" t="" L
  if [ -n "${CM_SSH_TARGET:-}" ]; then printf '%s\n' "$CM_SSH_TARGET"; return 0; fi
  L="$(cm_ledger_path)"
  if [ -n "$h" ] && [ -s "$L" ] && cm_ledger_guard "$L" 2>/dev/null; then
    t="$(jq -r --arg h "$h" '.hosts[$h].sshTarget // empty | tostring' "$L" 2>/dev/null)"
    if [ -n "$t" ]; then printf '%s\n' "$t"; return 0; fi
    t="$(jq -r --arg h "$h" '.hosts[$h].hostname // empty | tostring' "$L" 2>/dev/null)"
  fi
  case "$t" in *[.:]*) printf '%s\n' "$t" ;; *) printf '%s\n' "$h" ;; esac
}

# cm_resume_lock_held: resume.sh (or lane-health.sh --act, which takes the same lock while it resumes or sleeps a session)
# holds $CM_HOME/resume.lock right now (a live process that looks like a resume or lane-health run, or a lock
# younger than a minute that has no pid yet).
cm_resume_lock_held() {
  local rl="$CM_HOME/resume.lock" rp
  [ -d "$rl" ] || return 1
  rp="$(cat "$rl/pid" 2>/dev/null || true)"
  if [ -z "$rp" ]; then [ -n "$(find "$rl" -maxdepth 0 -mmin -1 2>/dev/null)" ]; return; fi
  kill -0 "$rp" 2>/dev/null || return 1
  if ps -p "$rp" -o args= >/dev/null 2>&1; then ps -p "$rp" -o args= 2>/dev/null | grep -qE 'resume[.-]|lane-health'; return; fi
  return 0   # ps cannot answer: assume held
}

# cm_timeout <seconds> <cmd...>: timeout(1), gtimeout(1), or a perl alarm.
cm_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$secs" "$@"
  else
    perl -e 'alarm shift; exec @ARGV or exit 127' "$secs" "$@"
  fi
}

cm_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# cm_merge_line_check <merge.command> <merge.env_prefix>: the one check of the merge line, shared by
# scripts/merge.sh (before any gate) and scripts/config-check.sh, so the two never drift. An allowlist: prints the first
# reason the line fails and returns 1, or returns 0 when it is safe to run by bash -c with the pin appended.
#   merge.command: `gh pr merge {pr}`, then only --merge --squash --rebase -m -s -r --delete-branch -d --auto, with the repo
#     exactly once as `-R {org}/{repo}` or `--repo {org}/{repo}`. Any other word is refused: --admin always (no config
#     key or env var turns it on; a merge that needs to pass branch protection stops and asks the owner), a wrapper or NAME= before gh, another flag (--body, -t, -b: one could take {pr} or the pin as
#     its value), --match-head-commit (merge.sh appends the pin), a second {pr}, and every word holding $ ~ * ? [ ] { } a
#     quote, a backslash, a backtick, ; | & ( ) < > or #. A CR or a newline anywhere is refused.
#   merge.env_prefix: NAME=value words, NAME one of GH_HOST GH_TOKEN GH_ENTERPRISE_TOKEN, the value only
#     A-Z a-z 0-9 . _ : / @ % + , = - (nothing the shell expands). It applies to the merge command and the PR read that
#     proves it, never to the evidence, review or ci steps.
cm_merge_line_check() {
  local cmd="${1:-}" pre="${2:-}" w i nrepo=0
  local -a W=() P=()
  case "$cmd$pre" in *$'\n'*|*$'\r'*) echo "merge.command or merge.env_prefix holds a CR or a newline"; return 1 ;; esac
  read -r -a W <<<"$cmd"; read -r -a P <<<"$pre"
  if [ "${W[0]:-}" != gh ] || [ "${W[1]:-}" != pr ] || [ "${W[2]:-}" != merge ] || [ "${W[3]:-}" != "{pr}" ]; then
    echo "merge.command must start: gh pr merge {pr}"; return 1
  fi
  for ((i = 4; i < ${#W[@]}; i++)); do
    w="${W[i]}"
    case "$w" in
      --merge|--squash|--rebase|-m|-s|-r|--delete-branch|-d|--auto) ;;
      --admin) echo "merge.command holds --admin: the template never merges past branch protection; a merge that needs it stops and asks the owner"; return 1 ;;
      -R|--repo)
        [ "${W[i+1]:-}" = "{org}/{repo}" ] || { echo "merge.command names the repo only as $w {org}/{repo}"; return 1; }
        nrepo=$((nrepo + 1)); i=$((i + 1)) ;;
      *--match-head-commit*) echo "merge.command carries --match-head-commit: remove it, merge.sh appends the pin itself"; return 1 ;;
      *) echo "merge.command holds a word outside its allowlist: $(_cm_merge_word "$w")"; return 1 ;;
    esac
  done
  [ "$nrepo" = 1 ] || { echo "merge.command names the repo exactly once, as -R {org}/{repo}"; return 1; }
  for w in ${P[@]+"${P[@]}"}; do
    [[ "$w" =~ ^(GH_HOST|GH_TOKEN|GH_ENTERPRISE_TOKEN)=[A-Za-z0-9._:/@%+,=-]*$ ]] && continue
    case "$w" in *--match-head-commit*) echo "merge.env_prefix carries --match-head-commit"; return 1 ;; esac
    echo "merge.env_prefix holds only GH_HOST, GH_TOKEN or GH_ENTERPRISE_TOKEN words with a plain value (found: $(_cm_merge_word "${w%%=*}"))"; return 1
  done
}
# _cm_merge_word <word>: a refused word, shown only when it reads as a flag or a placeholder (a token is never echoed)
_cm_merge_word() {
  if [[ "$1" =~ ^[-{A-Za-z_][-A-Za-z0-9_{}/.=]{0,39}$ && ! "$1" =~ ^(gh[pousr]_|github_pat_) ]]; then printf '%s' "$1"; else printf '(a word not shown)'; fi
}

# Standing-lane names. ONE definition, used by teardown.sh (lead and concertmaster mode) and followups.sh
# (adoption), so a name one of them treats as a lane is never treated as a single-task child by another.
# A name is a standing lane when it is a configured lane (lanes[].name), a configured ownership lead
# (ownership.leads keys), or lane-shaped: it contains "-sweeper", ends in or continues after "-lead", or starts
# with "epic-" or "epic:". Documented single-task names stay ordinary workers: sweep-<pr>, research-<slug>,
# ops-<slug>. CM_LANE_SHAPE_RE is an ERE that jq (test) and grep -E both read.
CM_LANE_SHAPE_RE='-sweeper|-lead($|-)|^epic[-:]'

# cm_lane_names: configured lane names and ownership lead names, lowercased, one per line.
cm_lane_names() {
  { cm_cfg '.lanes[].name' 2>/dev/null; echo; printf '%s' "$CM_CFG_JSON" | jq -r '(.ownership.leads // {}) | keys[]' 2>/dev/null || true; } \
    | tr '[:upper:]' '[:lower:]' | sed '/^$/d'
}

# cm_lane_reason <name>: prints why the name is a standing lane (configured lane, ownership lead, lane-shaped
# name) and returns 0; returns 1 for any other name.
cm_lane_reason() {
  local l
  l="$(cm_lower "$1")"
  [ -n "$l" ] || return 1
  if cm_cfg '.lanes[].name' 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr ' ' '\n' | grep -Fxq -- "$l"; then
    echo "configured lane"; return 0
  fi
  if printf '%s' "$CM_CFG_JSON" | jq -r '(.ownership.leads // {}) | keys[]' 2>/dev/null | tr '[:upper:]' '[:lower:]' | grep -Fxq -- "$l"; then
    echo "ownership lead"; return 0
  fi
  if printf '%s\n' "$l" | grep -Eq -- "$CM_LANE_SHAPE_RE"; then echo "lane-shaped name"; return 0; fi
  return 1
}

# cm_lane_shaped <name>: true when the name is a standing lane by any of those rules.
cm_lane_shaped() { cm_lane_reason "$1" >/dev/null; }


# cm_repo_excluded <name>: true when the repo name matches an exclude glob,
# or misses the only_repos allowlist when one is set.
cm_repo_excluded() {
  local name pat
  cm_scope_ok || return 0
  name="$(cm_lower "$1")"
  set -f
  if [ -n "$CM_ONLY_REPOS" ]; then
    # Exact names only: an allowlist entry is never a glob (an env CM_ONLY_REPOS='*' widens nothing).
    for pat in $CM_ONLY_REPOS; do
      [ "$name" = "$(cm_lower "$pat")" ] && break
      pat=""
    done
    [ -n "$pat" ] || { set +f; return 0; }
  fi
  for pat in $CM_EXCLUDE_REPOS; do
    # shellcheck disable=SC2254
    case "$name" in $(cm_lower "$pat")) set +f; return 0 ;; esac
  done
  set +f
  return 1
}

# cm_page_command_ok <command> [check-exec]: true when an owner pager command (config owner.page_command) has the one
# accepted shape: ONE executable plus plain arguments, run without a shell. The words split on white space; each word is
# `{text}`, `{to}` or plain characters (letters, digits and . _ / : = @ + , % -), or a plain word with a placeholder inside
# it (`--message={text}`). No operator can occur in such a word, so `a; b`, `a || true`, a pipe, a redirect, a quote, a
# substitution and an environment prefix are all refused (a masked pager failure was the reason). The first word is the
# executable, never a placeholder and never a shell, a launcher or an interpreter (sh, bash, rbash, zsh, env, xargs, eval,
# exec, sudo, nohup, timeout, python*, perl, ruby, node, php, lua, awk, pwsh, osascript and the like: `bash -c {text}` or
# `python3 -c {text}` would make the question text executable). With check-exec=1 it must also exist (an absolute path that is executable, or a name on PATH).
# Authentication lives outside the command: in the tool's own configuration or environment, never in this text.
cm_page_command_ok() {
  local c="$1" w first="" rest ok=0
  [ -n "$c" ] || return 1
  case "$c" in *[$'\n\r\t']*) return 1 ;; esac
  set -f
  for w in $c; do
    [ -n "$first" ] || first="$w"
    rest="${w//\{text\}/}"; rest="${rest//\{to\}/}"
    [[ $rest =~ ^[A-Za-z0-9._/:=@+,%-]*$ ]] || { set +f; return 1; }
    ok=1
  done
  set +f
  [ "$ok" = 1 ] || return 1
  case "$first" in *'{'*|*'}'*|*=*) return 1 ;; esac   # a placeholder or a VAR=value prefix is not an executable
  # a shell or a launcher as the executable would turn the question text into code (`bash -c {text}`, `env sh -c ...`)
  case "${first##*/}" in
    sh|bash|rbash|zsh|dash|ash|ksh|mksh|csh|tcsh|fish|busybox|env|xargs|eval|exec|command|builtin|sudo|doas|su|nohup|nice|ionice|time|timeout|setsid|stdbuf|script|expect) return 1 ;;
    python|python[0-9]*|pypy|pypy[0-9]*|perl|perl[0-9]*|ruby|ruby[0-9]*|node|nodejs|php|php[0-9]*|lua|lua[0-9]*|luajit|awk|gawk|mawk|nawk|pwsh|powershell|osascript) return 1 ;;   # an interpreter runs the ask text as code (`python3 -c {text}`, `awk {text}`)
  esac
  if [ "${2:-0}" = 1 ]; then
    case "$first" in /*) [ -x "$first" ] && [ -f "$first" ] || return 1 ;; *) command -v "$first" >/dev/null 2>&1 || return 1 ;; esac
  fi
  return 0
}

# cm_in_project_scope <cwd>: true when a session in <cwd> is inside this project's checkouts: the path matches
# worktrees.path_match (CM_PATH_MATCH), or its git origin is a repo of github.org (exclude patterns left out). Used by the
# hooks, so a hook installed globally changes nothing in another project.
cm_in_project_scope() {
  local cwd="${1:-}" url
  [ -n "$cwd" ] || return 1
  if [ -n "${CM_PATH_MATCH:-}" ]; then
    shopt -s nocasematch
    if [[ "$cwd/" =~ $CM_PATH_MATCH ]]; then shopt -u nocasematch; return 0; fi
    shopt -u nocasematch
  fi
  if [ -d "$cwd" ] && command -v git >/dev/null 2>&1; then
    url="$(git -C "$cwd" remote get-url origin 2>/dev/null || true)"
    if [ -n "$url" ] && cm_org_slug "$url" >/dev/null 2>&1; then return 0; fi
  fi
  return 1
}

# cm_pr_head <repo> <number>: the 40 character head sha of a pull request of github.org, read with gh. Prints it; prints nothing and
# returns 1 when it cannot be read (no gh, an error, a reply that is not a 40 character hex). Never a value the caller supplies: the
# ready gate binds its receipt to this, so a receipt cannot be reused for another head.
cm_pr_head() {
  local h
  [ -n "${CM_ORG:-}" ] && [[ ${1:-} =~ ^[A-Za-z0-9._-]+$ ]] && [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || return 1
  command -v gh >/dev/null 2>&1 || return 1
  local rc
  h="$(cm_timeout "${CM_GH_TIMEOUT:-10}" gh api "repos/$CM_ORG/$1/pulls/$2" --jq '.head.sha' 2>/dev/null)"; rc=$?
  [ "$rc" = 0 ] || return 1                 # a failed or timed-out call is refused, whatever it printed before it died
  h="$(printf '%s' "$h" | head -n 1)"
  [[ $h =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s' "$h"
}

# cm_org_slug <remote-url>: prints "owner/name" when the remote is a repo of
# the configured org ($CM_ORG) that no exclude glob matches, else prints
# nothing, returns 1. An empty $CM_ORG matches nothing, and neither does a
# config that exists but could not be read (fail closed: its allowlist is unknown).
cm_org_slug() {
  local url slug owner name
  [ -n "$CM_ORG" ] || return 1
  cm_scope_ok || return 1
  url="$(cm_lower "$1")"
  case "$url" in
    *github.com[:/]*) ;;
    *) return 1 ;;
  esac
  slug="${url#*github.com}"
  slug="${slug#[:/]}"
  slug="${slug%.git}"
  slug="${slug%/}"
  owner="${slug%%/*}"
  name="${slug#*/}"
  [ "$owner" = "$(cm_lower "$CM_ORG")" ] || return 1
  [ -n "$name" ] || return 1
  cm_repo_excluded "$name" && return 1
  printf '%s/%s\n' "$owner" "$name"
}

# cm_file_fresh <file> <minutes>: true when the file exists and is younger.
cm_file_fresh() {
  [ -s "$1" ] || return 1
  [ -n "$(find "$1" -mmin "-$2" 2>/dev/null)" ]
}

cm_now_ms() { printf '%s000\n' "$(date +%s)"; }
# cm_date_roundtrip <YYYY-MM-DD>: prints the date back only when it is a real calendar date
# (2026-02-30 prints 2026-03-02, garbage prints nothing). jq, not `date -d`, so it also runs on macOS.
cm_date_roundtrip() { jq -nr --arg d "$1" '$d | strptime("%Y-%m-%d") | mktime | strftime("%Y-%m-%d")' 2>/dev/null; }

# cm_status_dirt: stdin is `git status --porcelain --untracked-files=all`; prints "<real> <ignored>".
# A tracked change or an untracked source file is real dirt. An untracked path matching
# CM_IGNORE_UNTRACKED is ignored (counted, never dirty). Tracked changes are never ignored.
# Pattern forms: "/dir/" and "/a/*.x" are anchored at the repo root (a "*" never crosses a "/");
# "dir/" is a directory prefix anywhere; another pattern with "/" matches the path or its tail;
# a bare pattern matches the file name.
cm_status_dirt() {
  local line path pat rel hit pslash real=0 ign=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    hit=0
    case "$line" in
      '?? '*)
        path="${line#\?\? }"; path="${path#\"}"; path="${path%\"}"
        pslash="${path//[!\/]/}"   # the path's slashes only; the anchored one-level form compares counts
        set -f
        for pat in $CM_IGNORE_UNTRACKED; do
          # the unquoted $pat below is a glob on purpose
          # shellcheck disable=SC2254
          case "$pat" in
            /*/) case "$path" in "${pat#/}"*) hit=1 ;; esac ;;
            /*) rel="${pat#/}"   # anchored at the repo root; a "*" never crosses a "/"
                case "${rel//[!\/]/}" in "$pslash") case "$path" in $rel) hit=1 ;; esac ;; esac ;;
            */) case "$path" in "$pat"*|*/"$pat"*) hit=1 ;; esac ;;
            */*) case "$path" in $pat|*/$pat) hit=1 ;; esac ;;
            *) case "${path##*/}" in $pat) hit=1 ;; esac ;;
          esac
          [ "$hit" = 1 ] && break
        done
        set +f ;;
    esac
    if [ "$hit" = 1 ]; then ign=$((ign + 1)); else real=$((real + 1)); fi
  done
  printf '%s %s\n' "$real" "$ign"
}

# cm_transcript_mtime <worktree path>: newest Claude transcript mtime (epoch seconds) for the
# worktree, or "unknown" when the project dir or any transcript is missing (a lane we cannot see
# is never treated as idle). Claude keys the dir by the path with every non-alphanumeric as "-".
# Shared by boot-sweep.sh and runtime-check.sh. CM_CLAUDE_PROJECTS overrides ~/.claude/projects.
cm_transcript_mtime() {
  local dir f newest=0 m found=0
  dir="${CM_CLAUDE_PROJECTS:-$HOME/.claude/projects}/$(printf '%s' "$1" | sed 's#[^A-Za-z0-9]#-#g')"
  [ -d "$dir" ] || { echo unknown; return; }
  for f in "$dir"/*.jsonl; do
    [ -e "$f" ] || continue
    found=1
    m="$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)"
    [ "$m" -gt "$newest" ] && newest="$m"
  done
  if [ "$found" = 1 ]; then echo "$newest"; else echo unknown; fi
}

# Screen checks shared by boot-sweep.sh (same patterns resume.sh uses locally; judge only the
# bottom ~12 non-empty lines of a screen, never the replayed transcript above it).
# shellcheck disable=SC2034  # read by boot-sweep.sh
CM_MENU_RE='enter to select|enter to confirm|esc to cancel|arrow keys|tab/arrow'
# shellcheck disable=SC2034  # read by boot-sweep.sh
CM_CLAUDE_RE='claude code|\? for shortcuts|esc to interrupt|shift\+tab|bypass permissions|accept edits|auto-accept'

# The nudge that tells a restarted lane to re-arm the /loop its old terminal took with it. ONE definition:
# boot-sweep.sh (host restart, and its tick mode for a Plugly runtime restart) and cutover-host.sh (a lane moved
# to a new terminal) send these words; CM_BOOT_NUDGE and CM_TICK_NUDGE still override them in boot-sweep.sh.
# The briefs dir named in the text is this project's own state dir (CM_HOME, shown with ~ for the home dir: the lane may read it on another host).
_cm_briefs_dir="$CM_HOME/briefs"
case "$CM_HOME" in "$HOME"/*) _cm_briefs_dir="~${CM_HOME#"$HOME"}/briefs" ;; esac
# shellcheck disable=SC2034  # read by boot-sweep.sh and cutover-host.sh
CM_NUDGE_BOOT='The VM restarted. Any /loop or ScheduleWakeup timer you had died with it. Check git status and your worktree comment, re-arm your standing /loop now with the same prompt as before (your brief under '"$_cm_briefs_dir"' lists it if you lost it), and carry on.'
# shellcheck disable=SC2034
CM_NUDGE_TICK='Plugly restarted. Any /loop or ScheduleWakeup timer you had died with it. Check git status and your worktree comment, re-arm your standing /loop now with the same prompt as before (your brief under '"$_cm_briefs_dir"' lists it if you lost it), and carry on.'

# ---- ledger project guard ---------------------------------------------------------------------
# Two projects can share a host, each with its own state dir (~/.concertmaster, ~/.concertmaster-<other>).
# A CM_HOME or CM_LEDGER leaked from the other project's session made a lead here read the other
# project's ledger. cm_ledger_guard refuses a ledger that is not this project's.
#
# cm_project_state_dir: this project's default state dir (config state_dir, else ~/.concertmaster).
cm_project_state_dir() {
  local d
  d="$(cm_cfg .state_dir)"
  # shellcheck disable=SC2088
  case "$d" in "~/"*) d="$HOME/${d#\~/}" ;; esac
  printf '%s\n' "${d:-$HOME/.concertmaster}"
}

# _cm_realdir <dir>: the physical path of an existing directory, else the argument as given.
_cm_realdir() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"; }

# cm_ledger_guard [--create] [ledger path]: 0 when the ledger may be read or written by this project,
# 3 (with the reason on stderr) when it belongs to another project. Does nothing and returns 0 when
# the project id is unset (project.id / CM_PROJECT_ID) or the ledger does not exist yet (--create:
# the file is about to be made, so only its location is judged). Rules, first hit wins:
#   - the ledger has a `project` field: it must equal this project's id (case-insensitive);
#   - no field (a legacy ledger): the file must sit under this project's state dir
#     (cm_project_state_dir); then it is read with a warning and stamped by the next
#     cm_ledger_write. Outside that dir it is refused with how to proceed. A legacy ledger is
#     never rewritten by hand.
cm_ledger_guard() {
  local create=0 L have id def real dir
  if [ "${1:-}" = "--create" ]; then create=1; shift; fi
  L="${1:-$(cm_ledger_path)}"
  id="${CM_PROJECT_ID:-}"
  [ -n "$id" ] || return 0
  if [ ! -s "$L" ] && [ "$create" = 0 ]; then return 0; fi
  def="$(cm_project_state_dir)"
  if [ -s "$L" ]; then
    have="$(jq -r 'if type == "object" then (if .project == null then "" else (.project | tostring) end) else "" end' "$L" 2>/dev/null || true)"
    if [ -n "$have" ]; then
      if [ "$(cm_lower "$have")" = "$(cm_lower "$id")" ]; then return 0; fi
      cm_warn "REFUSED: ledger $L belongs to project '$have'; this session runs project '$id'. Nothing was read or written. CM_HOME=${CM_HOME:-unset} CM_LEDGER=${CM_LEDGER:-unset} probably leaked in from the other project: unset them (this project's state dir is $def)."
      return 3
    fi
  fi
  dir="$(_cm_realdir "$(dirname "$L")")"; real="$(_cm_realdir "$def")"
  case "$dir/" in
    "$real/"*)
      if [ -s "$L" ]; then cm_warn "ledger $L has no project field (legacy file): read as project '$id' because it sits in this project's state dir; the next cm_ledger_write stamps it. Not rewritten by hand."; fi
      return 0 ;;
  esac
  if [ -s "$L" ]; then
    cm_warn "REFUSED: ledger $L has no project field and sits outside this project's state dir $def (project '$id'), so it may belong to another project. Nothing was read or written. If it is this project's, copy it to $def/ledger.json (it is stamped on its next write); otherwise unset CM_HOME and CM_LEDGER."
  else
    cm_warn "REFUSED: a new ledger would be created at $L, outside this project's state dir $def (project '$id'). Nothing was written. Unset CM_HOME and CM_LEDGER, or use $def."
  fi
  return 3
}

# ---- ledger writes ----------------------------------------------------------------------------
# EVERY write to the ledger goes through cm_ledger_write (references/ledger.md). 25 Oct 2026, 22:33Z:
# a filter produced no output, the guard `jq -s 'length == 1' l.tmp >/dev/null` exited 0 although it
# printed false, and an empty file replaced ledger.json. The checks below use jq -e and read the
# exit code; the old file is copied to a backup ring first.

# cm_ledger_path: the ledger file. CM_LEDGER (a path) overrides $CM_HOME/ledger.json.
cm_ledger_path() { printf '%s\n' "${CM_LEDGER:-$CM_HOME/ledger.json}"; }

# cm_ledger_conflict: 0 when CM_LEDGER names another file than $CM_HOME/ledger.json, or when the ledger file itself is a
# symlink (a write renames a new file over it, which replaces the link), 1 otherwise. The scheduled tick steps read
# $CM_HOME/ledger.json only, so such a CM_LEDGER cannot be guarded for all of them. A symlinked directory is fine.
# readlink -f prints nothing when a parent directory is missing (a fresh install): the path text is compared then.
_cm_resolved() { readlink -f -- "$1" 2>/dev/null | grep . || printf '%s\n' "$1"; }
cm_ledger_conflict() {
  [ -L "$CM_HOME/ledger.json" ] && return 0
  [ -n "${CM_LEDGER:-}" ] || return 1
  [ -L "$CM_LEDGER" ] || [ "$(_cm_resolved "$CM_LEDGER")" != "$(_cm_resolved "$CM_HOME/ledger.json")" ]
}

# cm_ledger_bak_dir: the backup ring, next to the ledger ($CM_HOME/ledger.bak). CM_LEDGER_BAK overrides.
cm_ledger_bak_dir() { printf '%s\n' "${CM_LEDGER_BAK:-$(dirname "$(cm_ledger_path)")/ledger.bak}"; }

# cm_ledger_restore_hint: the one command that puts the newest backup back as the ledger.
cm_ledger_restore_hint() {
  # shellcheck disable=SC2016  # the $(...) is printed for the operator to run, not expanded here
  printf 'cp "$(ls -1 "%s"/[0-9]*T*Z*.json | LC_ALL=C sort | tail -1)" "%s"\n' "$(cm_ledger_bak_dir)" "$(cm_ledger_path)"
}

# _cm_ledger_bak_files: the ring's backups, oldest first. Only timestamp-named files count, so a
# file copied in by hand is never pruned and never picked as "newest".
_cm_ledger_bak_files() {
  local f
  for f in "$(cm_ledger_bak_dir)"/[0-9]*T*Z*.json; do
    if [ -e "$f" ]; then printf '%s\n' "$f"; fi
  done | LC_ALL=C sort
}

# The lock owner is a token written to <ledger>.lock/pid and kept in $_CM_LEDGER_LOCK_TOKEN. A bare
# pid is not enough: $$ is the same in every subshell of a script, so two parallel subshells would
# both look like the holder. A subshell inherits the token, so on bash 4+ the holder's $BASHPID is
# kept too and re-entry is the SAME shell only. On bash 3.2 (no BASHPID) a subshell of the holder
# counts as the holder: never start background writers while holding the lock.
_CM_LEDGER_LOCK_TOKEN=""
_CM_LEDGER_LOCK_SHELL=""

# _cm_ledger_lock_held: true when this shell took the ledger lock and nobody has stolen it since.
_cm_ledger_lock_held() {
  [ -n "$_CM_LEDGER_LOCK_TOKEN" ] && [ "$_CM_LEDGER_LOCK_SHELL" = "${BASHPID:-$$}" ] \
    && [ "$(cat "$(cm_ledger_path).lock/pid" 2>/dev/null)" = "$_CM_LEDGER_LOCK_TOKEN" ]
}

# cm_ledger_lock: take <ledger>.lock, a mkdir lock holding our token. Re-entrant: a shell that
# already holds it returns 0 at once. A lock older than 2 minutes is stale: it is renamed away
# (mv, so only one waiter wins) and the take is retried. Returns 1 after ~5s busy, nothing taken.
# mkdir, not flock: the lock must exclude every ledger writer on Linux and macOS (bash 3.2, no
# flock), and every writer takes this same directory.
cm_ledger_lock() {
  local lock i=0 tok
  lock="$(cm_ledger_path).lock"
  if _cm_ledger_lock_held; then return 0; fi
  if [ ! -d "$(dirname "$lock")" ]; then cm_warn "ledger directory $(dirname "$lock") missing: nothing written"; return 1; fi
  until mkdir "$lock" 2>/dev/null; do
    if [ -n "$(find "$lock" -maxdepth 0 -mmin +2 2>/dev/null)" ] && mv "$lock" "$lock.stale.$$.$RANDOM" 2>/dev/null; then
      rm -rf -- "${lock:?}".stale.*; continue
    fi
    i=$((i + 1))
    if [ "$i" -gt 50 ]; then cm_warn "ledger lock $lock busy: nothing written"; return 1; fi
    sleep 0.1
  done
  tok="$$.$RANDOM$RANDOM.$(date +%s)"
  printf '%s\n' "$tok" > "$lock/pid"
  _CM_LEDGER_LOCK_TOKEN="$tok"
  _CM_LEDGER_LOCK_SHELL="${BASHPID:-$$}"
}

# cm_ledger_unlock: release the lock only when this shell still holds it (after a stale steal the
# old holder's exit must not remove the new holder's lock). Always returns 0, safe in an EXIT trap.
cm_ledger_unlock() {
  local lock
  lock="$(cm_ledger_path).lock"
  if _cm_ledger_lock_held; then
    rm -f -- "$lock/pid"; rmdir "$lock" 2>/dev/null || true
  fi
  _CM_LEDGER_LOCK_TOKEN=""; _CM_LEDGER_LOCK_SHELL=""
  return 0
}

# cm_ledger_write [--init] <jq-filter> [jq args...]
# Runs the filter against the current ledger and replaces the ledger with the result, or returns 1
# (2 on bad usage) with the ledger untouched and a reason on stderr. The write happens only when:
#   (a) the output is exactly one JSON object that has a "workers" key (jq -e, exit code read);
#   (b) the output is at least half the old file's bytes;
#   (c) the old ledger exists and is not empty.
# --init is the one way past (c), for a first boot: the filter runs with no input (jq -n, so it
# builds the whole document), and it refuses when a non-empty ledger exists, so it can never
# replace a live one. It also refuses when the backup ring holds copies (a lost ledger is restored,
# not re-created); CM_LEDGER_INIT_FORCE=1 overrides. Checks (a) still apply; (b) has nothing to compare with.
# Before replacing, the OLD file is copied to <ledger dir>/ledger.bak/<UTC timestamp>.json; the
# newest CM_LEDGER_BAK_KEEP (default 20) copies are kept. The new file is a temp file in the
# ledger's directory, moved over with mv (atomic). Holds the ledger lock (cm_ledger_lock) for the
# whole write, unless the caller already holds it.
# Safe under set -e and set -u: every step is tested explicitly, no step relies on set -e.
cm_ledger_write() {
  local init=0 L held=0 rc=0
  if [ "${1:-}" = "--init" ]; then init=1; shift; fi
  if [ $# -lt 1 ] || [ -z "$1" ]; then
    cm_warn "cm_ledger_write: usage: cm_ledger_write [--init] <jq-filter> [jq args...]"; return 2
  fi
  command -v jq >/dev/null 2>&1 || { cm_warn "ledger write refused: jq missing"; return 1; }
  L="$(cm_ledger_path)"
  if [ "$init" = 1 ]; then
    cm_ledger_guard --create "$L" || return 3
    mkdir -p -- "$(dirname "$L")" 2>/dev/null || { cm_warn "ledger write refused: cannot create $(dirname "$L")"; return 1; }
  else
    cm_ledger_guard "$L" || return 3
  fi
  if _cm_ledger_lock_held; then held=1; fi
  cm_ledger_lock || return 1
  _cm_ledger_write_locked "$init" "$@" || rc=$?
  if [ "$held" = 0 ]; then cm_ledger_unlock; fi
  return "$rc"
}

# _cm_ledger_write_locked <init 0|1> <filter> [jq args...]: the body of cm_ledger_write, lock held.
_cm_ledger_write_locked() {
  local init="$1" filter="$2" L ring keep tmp err reason mode old_size=0 new_size ts bak seq last dkeys
  shift 2
  L="$(cm_ledger_path)"
  ring="$(cm_ledger_bak_dir)"
  keep="${CM_LEDGER_BAK_KEEP:-20}"
  case "$keep" in ''|*[!0-9]*) keep=20 ;; esac
  if [ "$keep" -lt 1 ]; then keep=1; fi

  # A write killed mid-way leaves its temp file: sweep the ones too old to belong to a live write.
  find "$(dirname "$L")" -maxdepth 1 -name "$(basename "$L").tmp.*" -mmin +2 -exec rm -f -- {} + 2>/dev/null || true

  if [ -f "$L" ] && [ -s "$L" ]; then
    if [ "$init" = 1 ]; then
      cm_warn "ledger write refused: --init but $L already exists and is not empty: ledger untouched"; return 1
    fi
    old_size="$(wc -c < "$L" | tr -d ' ')"
    # A key written twice in the EXISTING ledger: jq keeps only the last of two equal keys, so any rewrite through the filter would store that last value ("state":"parked","state":"running" becomes
    # running) and the gate that held the readers on it (cm_workers_gate) would then pass on a ledger that says something the writer never meant. Refuse and leave the file as it is: the repair is one
    # edit by hand (scripts/jdupkeys names each path). A scan that cannot run is refused too. references/input-contract.md, "Whole-ledger hold".
    if ! dkeys="$(cm_input_dupkeys "$L" 2>/dev/null)"; then
      cm_warn "ledger write refused: the repeated-key scan could not read $L (not one JSON document, or no python3): ledger untouched"; return 1
    fi
    if [ -n "$dkeys" ]; then
      cm_warn "ledger write refused: $L writes an object key twice (first at $(printf '%s\n' "$dkeys" | head -n 3 | tr '\n' ' ')): a rewrite would keep only the last value and store it as the data. Fix the file by hand, scripts/jdupkeys <ledger> names each path: ledger untouched"; return 1
    fi
  elif [ -n "$(_cm_ledger_bak_files)" ] && [ "${CM_LEDGER_INIT_FORCE:-}" != 1 ]; then
    # A lost ledger with backups is a restore, not a first boot: --init would start a new history
    # and 20 writes later prune every good copy.
    cm_warn "ledger write refused: $L is missing or empty but $ring holds backups: this is a restore, not a first boot. Restore the newest backup with: $(cm_ledger_restore_hint) (CM_LEDGER_INIT_FORCE=1 overrides, only on the owner's word)"
    return 1
  elif [ "$init" = 0 ]; then
    cm_warn "ledger write refused: $L is missing or empty: nothing written. Pass --init on a first boot"
    return 1
  fi

  tmp="$(mktemp "$L.tmp.XXXXXX")" || { cm_warn "ledger write refused: cannot create a temp file next to $L: ledger untouched"; return 1; }
  if [ "$init" = 1 ]; then
    if ! err="$(jq -n ${@+"$@"} "$filter" 2>&1 >"$tmp")"; then
      rm -f -- "$tmp"; cm_warn "ledger write refused: jq failed (${err%%$'\n'*}): ledger untouched"; return 1
    fi
  else
    if ! err="$(jq ${@+"$@"} "$filter" "$L" 2>&1 >"$tmp")"; then
      rm -f -- "$tmp"; cm_warn "ledger write refused: jq failed (${err%%$'\n'*}): ledger untouched"; return 1
    fi
  fi

  # Stamp the ledger with this project's id when it has none (first boot, or a legacy file under this
  # project's state dir). A project field the filter set itself is left alone.
  if [ -n "${CM_PROJECT_ID:-}" ] && jq -e -s 'length == 1 and (.[0] | type == "object")' "$tmp" >/dev/null 2>&1; then
    if jq --arg p "$CM_PROJECT_ID" '.project //= $p' "$tmp" > "$tmp.stamp" 2>/dev/null; then mv -f -- "$tmp.stamp" "$tmp"; else rm -f -- "$tmp.stamp"; fi
  fi

  # (a) one object with a workers object (consumers read .workers as an object). jq -e exits non-zero on false; the exit code is tested here.
  if ! jq -e -s 'length == 1 and (.[0] | type == "object" and has("workers") and (.workers | type) == "object")' "$tmp" >/dev/null 2>&1; then
    if ! reason="$(jq -r -s 'if length == 0 then "the filter produced no output"
                             elif length > 1 then "the filter produced \(length) JSON documents, not one"
                             elif (.[0] | type) != "object" then "the output is a \(.[0] | type), not an object"
                             elif (.[0] | has("workers") | not) then "the output has no workers key"
                             elif (.[0].workers | type) != "object" then "workers is a \(.[0].workers | type), not an object"
                             else "the output failed validation" end' "$tmp" 2>/dev/null)"; then
      reason="the output is not valid JSON"
    fi
    rm -f -- "$tmp"; cm_warn "ledger write refused: $reason: ledger untouched"; return 1
  fi

  # (b) not under half the old size. Only an existing ledger has a size to compare with. CM_LEDGER_SHRINK_OK=1 (a writer
  # that only rewrites text fields and drops no worker, comment-fold.sh) skips it: long comments replaced by short ones shrink the file.
  new_size="$(wc -c < "$tmp" | tr -d ' ')"
  if [ "$old_size" -gt 0 ] && [ "${CM_LEDGER_SHRINK_OK:-}" != 1 ] && [ $((new_size * 2)) -lt "$old_size" ]; then
    rm -f -- "$tmp"
    cm_warn "ledger write refused: the new ledger is $new_size bytes, under half of the current $old_size: ledger untouched"; return 1
  fi

  # Keep the old mode (the temp file is 0600), back up the old file, prune the ring, then swap.
  if [ "$old_size" -gt 0 ]; then
    mode="$(stat -L -c %a "$L" 2>/dev/null || stat -L -f %Lp "$L" 2>/dev/null || echo 600)"
    chmod "$mode" "$tmp" 2>/dev/null || true
    ts="$(date -u +%Y%m%dT%H%M%SZ)"
    bak="$ring/$ts.json"
    # Same second: <ts>_002.json, <ts>_003.json ... sort after <ts>.json, so name order is write order.
    # One more than the newest name of this second, not the first free name: pruning can free the
    # oldest name of the second, and reusing it would make the newest copy sort as the oldest.
    last="$(_cm_ledger_bak_files | grep -F "$ring/$ts" | tail -1 || true)"
    if [ -e "$last" ]; then
      seq="${last##*_}"
      if [ "$last" = "$ring/$ts.json" ]; then seq=1; else seq="${seq%.json}"; fi
      bak="$ring/${ts}_$(printf '%03d' $((10#$seq + 1))).json"
    fi
    if ! { mkdir -p -- "$ring" && chmod 700 "$ring" && cp -- "$L" "$bak.part" && cmp -s -- "$L" "$bak.part" && mv -f -- "$bak.part" "$bak"; }; then
      rm -f -- "$tmp" "$bak.part"
      cm_warn "ledger write refused: cannot back up $L to $ring: ledger untouched"; return 1
    fi
    _cm_ledger_bak_files | LC_ALL=C sort -r | {
      n=0
      while IFS= read -r f; do
        n=$((n + 1))
        if [ "$n" -gt "$keep" ]; then rm -f -- "$f"; fi
      done
    }
  fi
  if ! _cm_ledger_lock_held; then
    rm -f -- "$tmp"; cm_warn "ledger write refused: the ledger lock was taken over mid-write: ledger untouched"; return 1
  fi
  if ! mv -f -- "$tmp" "$L"; then
    rm -f -- "$tmp"; cm_warn "ledger write refused: cannot move the new ledger into place at $L: ledger untouched"; return 1
  fi
  return 0
}

# ---- worker states ----------------------------------------------------------------------------
# ONE enum for workers.<id>.state (references/ledger.md, the `workers.<id>.state` rows). A new
# state is added HERE and in that table: the dead-record predicate below and the typed input
# boundary (cm_input_cfg) are built from these lists.
# shellcheck disable=SC2034  # read by the scripts that source this file
CM_STATES_LIVE="queued spawning running idle stuck blocked-on-owner parked asleep done retired teardown"
# shellcheck disable=SC2034
CM_STATES_DEAD="gone repurposed"
# shellcheck disable=SC2034
CM_STATES_ALL="$CM_STATES_LIVE $CM_STATES_DEAD"
# Live rows with no agent session to resume (the same list resume.sh and roster.sh leave out).
# shellcheck disable=SC2034
CM_STATES_NORESUME="queued spawning parked done retired teardown asleep"
# Legacy spellings found in old ledgers, <legacy>=<state>. Read as the mapped state by cm_state_dead.
# shellcheck disable=SC2034
CM_STATES_LEGACY="torn-down=gone"
# The states of the OTHER ledger sections a reader checks for a near miss (stall.sh, digest.sh), one list each, here and nowhere else. They are
# the documented enums (references/ledger.md); the ask list MUST equal iv_ask_states in input-view.jq (test/input-gate.sh checks it), because a
# list narrower than the documented one marks a documented state unreadable and stops a whole judgment (the closed and in-progress asks).
# shellcheck disable=SC2034
CM_ASK_STATES="open answered in-progress decided closed"
# shellcheck disable=SC2034
CM_FOLLOWUP_STATES="open done"
# shellcheck disable=SC2034
CM_QUEUE_STATES="queued granted done dropped"
# shellcheck disable=SC2034
CM_WINDOW_STATES="pending rails-check staging validating prod done skipped stopped"

# _cm_jq_words <words> <separator>: the words as jq string literals joined by the separator ("gone", "repurposed").
_cm_jq_words() {
  local w out="" sep=""
  for w in $1; do out="$out$sep\"$w\""; sep="$2"; done
  printf '%s' "$out"
}

# _cm_jq_legacy_map: CM_STATES_LEGACY as a jq object literal, {"torn-down": "gone"}.
_cm_jq_legacy_map() {
  local p out="" sep=""
  for p in $CM_STATES_LEGACY; do out="$out$sep\"${p%%=*}\": \"${p#*=}\""; sep=", "; done
  printf '{%s}' "$out"
}

# ---- dead ledger records ----------------------------------------------------------------------
# A finished record (state gone or repurposed, or the old spelling torn-down) is dead: it holds no
# terminal handle and is ignored when a worktree path is matched. CM_JQ_STATE_DEFS puts the jq
# definitions in front of a jq program:
#   jq "$CM_JQ_STATE_DEFS"' .workers[] | select((.state // "running") | cm_state_dead | not)'
#   cm_state_norm   a legacy spelling becomes its state, anything else is unchanged
#   cm_state_dead   true for gone, repurposed and a legacy spelling of one (torn-down)
#   cm_state_asleep     true for a lead put to sleep: kept, never resumed, nudged or respawned
#   cm_state_resumable  true when the row may have an agent session to resume (roster.sh): not dead, not a no-resume state, not unknown
#   cm_states_known     every state of the enum above and every legacy spelling, as a list (a near miss of one by case or spacing is not one)
#   cm_ask_states / cm_followup_states / cm_queue_states / cm_window_states  the documented states of asks, followUps, queue.items and deployWindows (lists, from CM_ASK_STATES etc.)
#   cm_state_eff        the state, or "running" when it is null or absent (the legacy default). false, 0 and "" stay as they are:
#                       `.state // "running"` would turn false into running, and an asleep lane with a damaged state could be revived
#   cm_state_unknown    true for a PRESENT state that is not an exact known state string (a near miss "Asleep" or "asleep ", false, 7, an
#                       object); null or absent is the legacy running, not unknown. An unknown state is never resumable, never nudged,
#                       never run: a reader that acts on a lane skips it and says so. States are matched EXACTLY, on purpose
#                       (kinds are trimmed and lowercased, states are not): a near miss must be fixed in the ledger, not guessed
#   cm_standing_bad     true when standing is present and not a boolean ("true", 1, an object): unreadable, never read as false
#   cm_standing_any     true for standing true AND for an unreadable standing: where standing PROTECTS (exempts a lane from cleanup,
#                       counts it as a lead) it reads as standing; where it permits an action (nudge, sleep) use cm_standing_bad to refuse
#   cm_nonblank         true for a string with a non-space character ("", "  ", false, 7, null are not)
#   cm_host_may_be($h)  true when a row's host could be $h: not a non-blank string (unreadable), or equal to $h ignoring case and
#                       edge spaces. A row of unreadable host is read as possibly on this host (it protects), never dropped
#   cm_fu_esc           a follow-up row is escalated: issue is a number or non-blank text, or issueUrl is non-blank text. Blank text,
#                       true, an object, a list are not an escalation (jq `//` and `!= ""` read some of them as one)
# shellcheck disable=SC2034  # read by lane-handles.sh
CM_JQ_STATE_DEFS="def cm_state_norm: if type == \"string\" then ($(_cm_jq_legacy_map)[.] // .) else . end; def cm_state_dead: cm_state_norm as \$s | (\$s | type) == \"string\" and (\$s | IN($(_cm_jq_words "$CM_STATES_DEAD" ", "))); "
CM_JQ_STATE_DEFS="$CM_JQ_STATE_DEFS"'def cm_state_asleep: cm_state_norm == "asleep"; '
CM_JQ_STATE_DEFS="$CM_JQ_STATE_DEFS""def cm_ask_states: [$(_cm_jq_words "$CM_ASK_STATES" ", ")]; def cm_followup_states: [$(_cm_jq_words "$CM_FOLLOWUP_STATES" ", ")]; def cm_queue_states: [$(_cm_jq_words "$CM_QUEUE_STATES" ", ")]; def cm_window_states: [$(_cm_jq_words "$CM_WINDOW_STATES" ", ")]; "
CM_JQ_STATE_DEFS="$CM_JQ_STATE_DEFS""def cm_states_known: [$(_cm_jq_words "$CM_STATES_ALL $(for _p in $CM_STATES_LEGACY; do printf '%s ' "${_p%%=*}"; done)" ", ")]; "
CM_JQ_STATE_DEFS="$CM_JQ_STATE_DEFS"'def cm_state_eff: if . == null then "running" else . end; def cm_state_unknown: cm_state_eff | cm_state_norm | . as $u | (($u | type) != "string") or ((cm_states_known | index([$u])) == null); '
CM_JQ_STATE_DEFS="$CM_JQ_STATE_DEFS""def cm_state_resumable: if cm_state_unknown then false else (cm_state_eff | cm_state_norm | . as \$s | (\$s | type) == \"string\" and ((\$s | IN($(_cm_jq_words "$CM_STATES_DEAD" ", "))) or (\$s | IN($(_cm_jq_words "$CM_STATES_NORESUME" ", ")))) | not) end; "
CM_JQ_STATE_DEFS="$CM_JQ_STATE_DEFS"'def cm_standing_bad: . != null and type != "boolean"; def cm_standing_any: . == true or cm_standing_bad; def cm_nonblank: type == "string" and test("\\S"); def cm_host_may_be($h): (.host | type) != "string" or ((.host | cm_nonblank) | not) or ((.host | sub("^\\s+"; "") | sub("\\s+$"; "") | ascii_downcase) == ($h | ascii_downcase)); def cm_fu_esc: ((.issue | type) == "number") or ((.issue | cm_nonblank)) or ((.issueUrl | cm_nonblank)); '

# CM_JQ_NAME_DEFS: the closed TYPE TABLE of a worker row and the one predicate for a name, as jq definitions (references/input-contract.md, rule 12). Put it in front
# of a jq program, after CM_JQ_STATE_DEFS when the program needs both:
#   cm_row_types / cm_live_types / cm_health_types  every field a script reads from a worker row, from its `live` object and from its `health` object, with the ONE JSON
#                     type it may have: string, boolean, object, array, count (a whole number, 0 or more), time (text or a number), text (any string, blank or multi-line
#                     allowed). Absent or null is allowed (rows omit most of them). Any other type is UNKNOWN: `jq -r` prints an array as its text, a joining reader
#                     joins it, the string "true" is not true.
#   cm_row_typed_ok   true for a worker row (and its live and health objects) every present field of which has the type the table says
#   cm_name_ok        true for a string with no control character (NUL, TAB, VT, ESC, NEL ...) and no line or paragraph separator (U+2028, U+2029). Such a character is what a
#                     shell variable, a command substitution (it drops NUL and a trailing newline), a line-per-row list or `read` loses, trims or splits on, so two names
#                     that differ only by one would be read as the same row or host. It is the same test as `iv_oneline` in scripts/input-view.jq.
#   cm_strip          the string with every such character removed (what a reader that drops them would see)
#   cm_val_ok         true for a value that is not a string, or is a plain one
#   cm_row_names_ok   true for a worker row none of whose string fields (the table, live and health included) holds one
#   cm_row_fields_ok  cm_row_names_ok and cm_row_typed_ok: the one gate a program passes before it acts on a row
#   cm_wild           true for a worker row with a host, path, worktree, worktreePath or worktreeId that is present and not text: it could be the row at ANY host and path
#   cm_wild_rows      the keys of the non-dead rows that are wild: a program that acts on a process or a path it cannot match to a row holds while there is one
# shellcheck disable=SC2016  # a jq program
CM_JQ_NAME_DEFS='def cm_row_types: {host: "string", path: "string", worktree: "string", worktreePath: "string", worktreeId: "string", lane: "string", terminal: "string", parent: "string", state: "string", sessionId: "string", agent: "string", model: "string", effort: "string", beadsEpic: "string", kind: "string", asleepAt: "string", asleepFrom: "string", lastStopCause: "string", lastStopAt: "string", terminalRefreshedAt: "string", terminalChurnAt: "string", standing: "boolean", adopted: "boolean", shouldRun: "boolean", resumeAttempts: "count", nudges: "count", loopIntervalMin: "count", health: "object", stopHistory: "array", lastNudgeAt: "string", updatedAt: "string", displayName: "string", lastComment: "text", blockedQuestion: "text", task: "text", current: "text"}; def cm_live_types: {sessionId: "string", agent: "string", runtime: "string", model: "string", effort: "string", handle: "string", host: "string", sessionSource: "string", pid: "count", bypass: "boolean", lastTranscriptAt: "time", checkedAt: "time"}; def cm_health_types: {word: "string", paneState: "string", stopFromHealthy: "boolean", healthySince: "time", lastResumeAt: "time", paneSince: "time", checkedAt: "time", meaning: "text"}; def cm_type_is($t): if $t == "count" then (type == "number" and . >= 0 and . == floor) elif $t == "time" then (type == "string" or type == "number") elif $t == "text" then type == "string" else type == $t end; def cm_typed_in($t): . as $o | ($t | to_entries | all(. as $e | ($o[$e.key] == null) or ($o[$e.key] | cm_type_is($e.value)))); def cm_row_typed_ok: . as $r | ($r | type) == "object" and cm_typed_in(cm_row_types) and ($r.live == null or (($r.live | type) == "object" and ($r.live | cm_typed_in(cm_live_types)))) and ($r.health == null or (($r.health | type) == "object" and ($r.health | cm_typed_in(cm_health_types)))); def cm_name_ok: type == "string" and (test("\\p{Cc}|\\p{Zl}|\\p{Zp}") | not);'
CM_JQ_NAME_DEFS="$CM_JQ_NAME_DEFS"' def cm_strip: gsub("\\p{Cc}|\\p{Zl}|\\p{Zp}"; ""); def cm_val_ok: (type != "string") or cm_name_ok;'
CM_JQ_NAME_DEFS="$CM_JQ_NAME_DEFS"' def cm_row_names_ok: type == "object" and (. as $r | ([ cm_row_types | to_entries[] | select(.value == "string") | $r[.key] ] + [ ($r.live | objects) as $l | cm_live_types | to_entries[] | select(.value == "string") | $l[.key] ] + [ ($r.health | objects) as $hh | cm_health_types | to_entries[] | select(.value == "string") | $hh[.key] ]) | all(cm_val_ok)); def cm_row_fields_ok: cm_row_names_ok and cm_row_typed_ok;'
CM_JQ_NAME_DEFS="$CM_JQ_NAME_DEFS"' def cm_wild: type == "object" and ([.host, .path, .worktree, .worktreePath, .worktreeId] | any(. != null and type != "string")); def cm_wild_rows: [ (.workers // {}) | if type == "object" then to_entries[] else empty end | select(.value | type == "object") | select((.value.state // "running") | cm_state_dead | not) | select(.value | cm_wild) | .key ];'

# CM_JQ_CLASS_PHRASE: `class_phrase`, true for a drive.delegated_classes fragment that may stand for one class phrase:
# it compiles, matches no empty text, and has no wildcard (an unescaped dot, \w \W \S \D \N \X \O \H \R), no negated
# class, no repeat (+, *, {n,m}) outside a bracket class, and no two bracket classes in a row (optional or not, across
# a group paren: [a-z ]?[a-z ]? or ([a-z])([a-z])). A class chain or a repeat could absorb free words ("store [a-z ]+"
# would take "ship the store foo bar build to production"); one listed character between literal text
# (go[ .-]?live, over[ -]?the[ -]?air) stays allowed. config-check.sh
# refuses such a fragment, ask-deny.sh drops it at runtime.
# shellcheck disable=SC2034,SC2016  # a jq program, read by config-check.sh and ask-deny.sh
CM_JQ_CLASS_PHRASE='def class_phrase: type == "string" and length > 0
  and (. as $re | try ("" | test($re) | not) catch false)
  and (gsub("\\\\\\\\"; "") as $s
       | ($s | test("\\\\[wWSDNXOHR]") | not)
       and ($s | gsub("\\\\."; "e") | (test("\\[\\^") | not)
            and (gsub("\\[[^\\]]*\\]"; "\u0001") | (test("[.+*{]") | not) and (test("\u0001[?()]*\u0001") | not)))); '

# cm_workers_gate [ledger file] [scope]: may a reader that ACTS on a lane trust the ledger's worker rows at all? A document that is not
# what the reader expects must be held, never read as "no rows". Returns 0 and prints nothing when
#   - there is no ledger file at all (nothing to hold on), or
#   - the file is exactly ONE JSON object whose `workers` is absent, null or an object (false, [], "x", 7, true are NOT an object: jq `// {}` reads false as
#     absent and `to_entries` on a list or text fails or yields rows of the wrong shape), and no object key is written twice anywhere under `workers`
#     (jq keeps only the LAST of two equal keys, so `"standing":false,...,"standing":true` reads as true: references/input-contract.md says a repeat makes the row unreadable).
# The optional scope `asks` widens the repeated-key test to `asks` as well, for a reader that acts on an ask row (ask-timeout, stall): the same last-key-wins read turns
# `"kind":"merge","kind":"design"` into a design ask and `"state":"open","state":"answered"` into an answered one.
# A file that is zero bytes is NOT "no ledger": it is a ledger that cannot be read, so it is held (rc 3), the same as null or a truncated file. Only a path that does not exist is "no ledger".
# Returns 3 and prints ONE line saying why otherwise (an unparseable or truncated or empty file, a file with more than one JSON document, a document that is not an object, a workers that is not a map,
# a repeated key under workers, a scan that could not run). Known limit: a repeated key anywhere under `workers` (or `asks`) holds the reader for EVERY row, not only the damaged one
# (references/input-contract.md, "Whole-ledger hold").
cm_workers_gate() {
  local L="${1:-}" scope="${2:-}" dups out n
  [ -n "$L" ] || L="$(cm_ledger_path)"
  [ -e "$L" ] || return 0
  [ -r "$L" ] || { printf 'the ledger file cannot be read\n'; return 3; }
  if ! dups="$(cm_input_dupkeys "$L" 2>/dev/null)"; then
    n="$(jq -s 'length' "$L" 2>/dev/null)" || n=""
    case "$n" in
      0) printf 'the ledger is empty (zero bytes or only white space)\n' ;;
      ''|1) printf 'the ledger is not one readable JSON document (truncated, not JSON, or the repeated-key scan could not run)\n' ;;
      *) printf 'the ledger holds more than one JSON document\n' ;;
    esac
    return 3
  fi
  if ! out="$(jq -r -s --arg dups "$dups" --arg scope "$scope" 'if length != 1 then "the ledger is not one JSON document"
      elif (.[0] | type) != "object" then "the ledger is not a JSON object"
      elif (.[0].workers != null and (.[0].workers | type) != "object") then "the ledger workers is not an object (a map of worker rows)"
      elif ($dups | split("\n") | map(select(. != "") | fromjson) | any(.[0] == "workers")) then "a worker row writes the same key twice (a repeated key makes the row unreadable)"
      elif ($scope == "asks" and ($dups | split("\n") | map(select(. != "") | fromjson) | any(.[0] == "asks"))) then "an ask row writes the same key twice (a repeated key makes the row unreadable)"
      else "" end' "$L" 2>/dev/null)"; then printf 'the ledger could not be parsed\n'; return 3; fi
  [ -z "$out" ] && return 0
  printf '%s\n' "$out"; return 3
}

# ---- worker terminal handle setter ------------------------------------------------------------
# cm_worker_set_handle <worker-id> <handle>
# cm_worker_set_handle --by-path <host> <path> <handle>
# Refreshes workers.<id>.terminal (and terminalRefreshedAt) when the live agent process shows the
# ledger handle is stale (scripts/live-agent.sh, run by scripts/lane-handles.sh). The second
# form finds the worker by host and normalised path INSIDE the ledger lock: exactly one worker must
# match. Refuses (ledger untouched, reason on stderr) a handle that
# is not a plain token and a worker id the ledger does not hold. Also refuses a handle another worker
# already holds (an agent started from someone else's terminal inherits THAT terminal's handle).
# It changes nothing else, state included. Returns 0 written, 1 refused, 2 bad usage, 4 handle held by
# another worker, 5 no single worker for that host and path.
CM_JQ_NORMP='def normp: gsub("/\\.(?=/|$)"; "") | gsub("//+"; "/") | sub("(?<=.)/+$"; "");'
cm_worker_set_handle() {
  local id="" host="" path="" h="" held=0 rc=0 mode=id
  if [ "${1:-}" = "--by-path" ]; then
    mode=path
    if [ $# -ne 4 ] || [ -z "${2:-}" ] || [ -z "${3:-}" ] || [ -z "${4:-}" ]; then
      cm_warn "cm_worker_set_handle: usage: cm_worker_set_handle --by-path <host> <path> <handle>"; return 2
    fi
    host="$2"; path="$3"; h="$4"
  else
    id="${1:-}"; h="${2:-}"
    if [ $# -ne 2 ] || [ -z "$id" ] || [ -z "$h" ]; then
      cm_warn "cm_worker_set_handle: usage: cm_worker_set_handle <worker-id> <handle>"; return 2
    fi
  fi
  case "$h" in -*|*[!A-Za-z0-9._:-]*) cm_warn "cm_worker_set_handle: refused: \"$h\" is not a terminal handle"; return 1 ;; esac
  if _cm_ledger_lock_held; then held=1; fi
  cm_ledger_lock || return 1
  _cm_worker_set_handle_locked "$mode" "$id" "$host" "$path" "$h" || rc=$?
  if [ "$held" = 0 ]; then cm_ledger_unlock; fi
  return "$rc"
}

# _cm_worker_set_handle_locked <id|path> <worker-id> <host> <path> <handle>: the body of
# cm_worker_set_handle, lock held. Lookup and the held-by-another check happen here, under the lock.
_cm_worker_set_handle_locked() {
  local mode="$1" id="$2" host="$3" path="$4" h="$5" L other
  L="$(cm_ledger_path)"
  if [ "$mode" = path ]; then
    id="$(jq -r --arg h "$host" --arg p "$path" "$CM_JQ_NORMP"'
      [ (.workers // {}) | to_entries[] | select(.value | type == "object")
        | select((.value.host // "") == $h)
        | select(((.value.path // .value.worktree // .value.worktreePath // "") | normp) == ($p | normp))
        | .key ] | if length == 1 then .[0] else empty end' "$L" 2>/dev/null)"
    if [ -z "$id" ]; then cm_warn "cm_worker_set_handle: no single worker at $path on $host in $L"; return 5; fi
  fi
  if ! jq -e --arg id "$id" '(.workers | type) == "object" and (.workers[$id] | type) == "object"' "$L" >/dev/null 2>&1; then
    cm_warn "cm_worker_set_handle: refused: no worker \"$id\" in $L"; return 1
  fi
  # A ledger we cannot read for this question fails closed: no write.
  if ! other="$(jq -r --arg id "$id" --arg h "$h" "$CM_JQ_STATE_DEFS"'[ .workers | to_entries[] | select(.key != $id and (.value | type == "object") and .value.terminal == $h)
      | select((.value.state // "running") | cm_state_dead | not) | .key ] | .[0] // empty' "$L" 2>/dev/null)"; then
    cm_warn "cm_worker_set_handle: refused: cannot check which worker holds \"$h\""; return 1
  fi
  if [ -n "$other" ]; then cm_warn "cm_worker_set_handle: refused: worker \"$other\" already holds handle \"$h\""; return 4; fi
  # shellcheck disable=SC2016  # a jq program: $id, $h, $now are jq variables bound by --arg
  cm_ledger_write '.workers[$id].terminal = $h | .workers[$id].terminalRefreshedAt = $now | .workers[$id].updatedAt = $now | .updatedAt = $now' \
    --arg id "$id" --arg h "$h" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# cm_lane_for_path <host> <path>: the worker id of the one non-dead ledger worker at that host and path, else
# nothing (return 1). Same path normalisation as cm_worker_set_handle.
cm_lane_for_path() {
  local host="${1:-}" path="${2:-}" L out
  [ -n "$host" ] && [ -n "$path" ] || return 1
  L="$(cm_ledger_path)"
  out="$(jq -r --arg h "$host" --arg p "$path" "$CM_JQ_STATE_DEFS $CM_JQ_NORMP"'
    [ (.workers // {}) | to_entries[] | select(.value | type == "object")
      | select((.value.state // "running") | cm_state_dead | not)
      | select((.value.host // "local") == $h)
      | select(((.value.path // .value.worktree // .value.worktreePath // "") | normp) == ($p | normp))
      | .key ] | unique | if length == 1 then .[0] else empty end' "$L" 2>/dev/null)"
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# ---- per-lane handle file ---------------------------------------------------------------------
# $CM_HOME/lanes/<lane>/handle: ONE line, tab separated: terminal handle, host, agent, pid, written-at
# (UTC, ISO 8601). Written by scripts/lane-handles.sh from the LIVE agent process
# (scripts/live-agent.sh reads PLUGLY_TERMINAL_HANDLE from /proc/<pid>/environ), never from the ledger.
# A handle of "-" means "no usable live agent as of written-at" (none found, two agents, or an
# inherited handle another lane holds): a send must not happen. The file is not secret and never holds
# a token. Why it exists: a ledger terminal handle goes stale after a restart or a moved terminal, and a
# send that trusted it reached the wrong terminal or started a second agent in a live lane.
#
# <lane> in these names is the ledger WORKER ID (the key in workers, e.g. w-lane-a), a plain token. Not the
# worker's `lane` field: a lane is a group (the standing sweeper plus its spawned children, epic:* rows),
# a worker id is one agent, so it is the thing a handle belongs to.
CM_LANE_HANDLES_SH="$_cm_lib_dir/lane-handles.sh"
if [ -n "${CM_LANE_HANDLES:-}" ]; then
  if [ "${CM_TEST:-}" = 1 ]; then CM_LANE_HANDLES_SH="$CM_LANE_HANDLES"; else cm_warn "CM_LANE_HANDLES ignored (it needs CM_TEST=1)"; fi
fi

# cm_lane_dir <lane>: the lane's directory; refuses anything that is not a plain token.
cm_lane_dir() {
  case "${1:-}" in ''|.*|*[!A-Za-z0-9._-]*) cm_warn "lane handle: \"${1:-}\" is not a lane name"; return 1 ;; esac
  # a symlinked lane directory would send the handle file (and its temp files) wherever the link points
  if [ -L "$CM_HOME/lanes" ] || [ -L "$CM_HOME/lanes/$1" ]; then cm_warn "lane handle: $CM_HOME/lanes/$1 is reached through a symlink: refused"; return 1; fi
  printf '%s/lanes/%s\n' "$CM_HOME" "$1"
}

# cm_lane_handle_max_age: seconds a handle file may be old and still be trusted for a send
# (handles.max_age_s, default 900: a few tick windows).
cm_lane_handle_max_age() {
  local v
  v="$(cm_cfg .handles.max_age_s 900)"
  case "$v" in ''|*[!0-9]*) v=900 ;; *) v=$((10#$v)) ;; esac
  [ "$v" -gt 0 ] || v=900
  printf '%s\n' "$v"
}

# cm_lane_handle_write <lane> <handle|-> <host> <agent> <pid|-> [observed-at]: atomic (temp file in the lane
# dir, then mv). Concurrent writers each write a whole line from their own temp file, so the file is never
# torn. observed-at (UTC ISO 8601, default now) is when the agent was OBSERVED, not when the file was
# written: a slow multi-host run must not make a file look fresher than the look it holds. A file already
# newer than observed-at is left alone (a concurrent run saw the agent later): return 3, NOT a failure,
# and the caller must not act on the older observation (no ledger update).
# A FAILED write fails closed: the old file is removed, and when that is not possible (an unwritable lane
# dir) a marker lanes/.failed/<lane> makes the reader distrust the old file until a write succeeds. The
# previous handle is known to be out of date, so it is never served for up to handles.max_age_s.
cm_lane_handle_write() {
  local lane="${1:-}" dir rc
  dir="$(cm_lane_dir "$lane")" || return 1
  _cm_lane_handle_write "$@"; rc=$?
  if [ "$rc" = 0 ]; then
    if [ ! -L "$CM_HOME/lanes/.failed" ]; then rm -f -- "${CM_HOME:?}/lanes/.failed/$lane" 2>/dev/null; fi
    return 0
  fi
  [ "$rc" = 3 ] && return 3   # superseded: the file is a newer observation, nothing failed
  [ "$rc" = 4 ] && return 4   # lock busy: another writer is mid-write, so the file is theirs to land: not touched
  rm -f -- "${dir:?}/handle" 2>/dev/null
  if ! { [ ! -L "$CM_HOME/lanes/.failed" ] && [ ! -L "$CM_HOME/lanes/.failed/$lane" ] && (umask 077; mkdir -p "$CM_HOME/lanes/.failed" && : > "$CM_HOME/lanes/.failed/$lane") 2>/dev/null; } && [ -e "$dir/handle" ]; then
    cm_warn "lane handle: $lane write failed and the old file could be neither removed nor marked: it may be served until it ages out"
  fi
  return 1
}

_cm_lane_handle_write() {
  local lane="${1:-}" h="${2:-}" host="${3:-}" agent="${4:-}" pid="${5:--}" at="${6:-}" dir
  dir="$(cm_lane_dir "$lane")" || return 1
  # "-" alone is the dead mark; any other handle is a plain token that does not start with "-" (it would be read as an option by `--terminal "$h"` users)
  case "$h" in -) ;; ''|-*|*[!A-Za-z0-9._:-]*) cm_warn "lane handle: refused: \"$h\" is not a terminal handle"; return 1 ;; esac
  case "$pid" in -|*[!0-9]*) [ "$pid" = - ] || pid=- ;; esac
  case "$at" in '') at="$(date -u +%Y-%m-%dT%H:%M:%SZ)" ;; [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) ;; *) cm_warn "lane handle: refused: \"$at\" is not a UTC time"; return 1 ;; esac
  host="$(printf '%s' "${host:-local}" | tr -c 'A-Za-z0-9._-' '_')"
  agent="$(printf '%s' "${agent:--}" | tr -c 'A-Za-z0-9._-' '_')"; [ -n "$agent" ] || agent=-
  (umask 077; mkdir -p "$dir") 2>/dev/null || { cm_warn "lane handle: cannot create $dir"; return 1; }
  # The newer-observation check and the mv are one step under a per-lane lock (mkdir is atomic): without it two
  # writers can both read the old file and the older observation's mv can land last. A lock older than a
  # minute is a dead writer's and is taken over by an atomic rename (one waiter wins; a claim that turns out
  # fresh is put back). Every pass that sees the lock counts as a try, so a lock that cannot be moved never
  # spins; passes that miss it (released mid-check) are bounded separately, 2 in a row. Not obtained in about 3 s
  # of contention (60 tries; up to 9 s if every try is also preceded by two misses): exit 4, nothing written and
  # the existing file left as it is (the holder is about to replace it).
  local lk="$dir/.lock" tries=0 misses=0 rc=0
  until mkdir "$lk" 2>/dev/null; do
    # mkdir failing with no lock there is not contention (a directory that cannot be written): a real failure.
    # But a holder can release between the failed mkdir and this test, and another writer can take the lock
    # again before the retry: one more mkdir decides each time, and only 3 misses in a row with the lock still
    # absent are a failure. Without the retry the loser of a race returns 1, and the fail-closed path then
    # removes the winner's file.
    if [ ! -e "$lk" ] && [ ! -L "$lk" ]; then
      if mkdir "$lk" 2>/dev/null; then break; fi
      misses=$((misses + 1))
      if [ "$misses" -ge 3 ]; then cm_warn "lane handle: cannot lock $dir"; return 1; fi
      sleep 0.05; continue
    fi
    misses=0
    if [ -n "$(find "$lk" -maxdepth 0 -mmin +1 2>/dev/null)" ] && mv -- "$lk" "$lk.old.$$" 2>/dev/null; then
      if [ -n "$(find "${lk:?}.old.$$" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then rm -rf -- "${lk:?}.old.$$"
      elif [ ! -e "$lk" ] && [ ! -L "$lk" ] && mv -- "${lk:?}.old.$$" "$lk" 2>/dev/null; then :   # put back, never nested inside a newer lock
      else rm -rf -- "${lk:?}.old.$$"; fi
    fi
    tries=$((tries + 1)); if [ "$tries" -ge 60 ]; then cm_warn "lane handle: $lane is locked by another writer: not written"; return 4; fi
    sleep 0.05
  done
  _cm_lane_handle_commit "$lane" "$dir" "$h" "$host" "$agent" "$pid" "$at" || rc=$?
  rmdir "$lk" 2>/dev/null
  return "$rc"
}

# _cm_lane_handle_commit <lane> <dir> <handle> <host> <agent> <pid> <at>: the part of the write that runs under the lock
_cm_lane_handle_commit() {
  local lane="$1" dir="$2" h="$3" host="$4" agent="$5" pid="$6" at="$7" tmp oldat oldts
  if [ -s "$dir/handle" ]; then
    IFS=$'\t' read -r _ _ _ _ oldat < "$dir/handle" || true
    # only a well-formed time that is not a clock-skewed future one decides; ISO 8601 UTC strings of one shape sort as time
    oldts="$(jq -rn --arg t "$oldat" '$t | fromdateiso8601' 2>/dev/null)"
    case "$oldts" in ''|*[!0-9]*) ;; *) if [ "$oldts" -le "$(( $(date +%s) + 60 ))" ] && [[ "$oldat" > "$at" ]]; then return 3; fi ;; esac
  fi
  tmp="$(umask 077; mktemp "$dir/.handle.XXXXXX")" || { cm_warn "lane handle: cannot write in $dir"; return 1; }
  if ! { printf '%s\t%s\t%s\t%s\t%s\n' "$h" "$host" "$agent" "$pid" "$at" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$dir/handle"; }; then
    rm -f -- "${tmp:?}"; cm_warn "lane handle: write failed for $lane"; return 1
  fi
}

# cm_environ_handle <environ-file>: the terminal handle a process was started with, from its NUL separated
# environ (/proc/<pid>/environ). The ONE rule for it: used by _cm_lane_agent_alive below, copied byte for byte
# into live-agent.sh (that script is streamed to a remote bash that has no lib.sh; test/live-agent.sh checks
# the two copies are identical) and mirrored by handle_of in teardown.sh's process scan (shell text run on the
# host, so it keeps its own copy of the same rule).
#   - the whole environ is read first; the FIRST value of PLUGLY_TERMINAL_HANDLE counts, even when empty
#   - the handle is PLUGLY_TERMINAL_HANDLE when non-empty (empty when absent); always return 0.
# Sets CM_EH_HANDLE to the chosen value, raw (the caller keeps a plain token only). The
# caller tests the file is readable first.
cm_environ_handle() {
  local kv hp="" sp=0
  CM_EH_HANDLE=""
  while IFS= read -r -d '' kv || [ -n "$kv" ]; do
    case "$kv" in
      PLUGLY_TERMINAL_HANDLE=*) if [ "$sp" = 0 ]; then sp=1; hp="${kv#PLUGLY_TERMINAL_HANDLE=}"; fi ;;
    esac
  done < "$1"
  CM_EH_HANDLE="$hp"
  return 0
}

# _cm_lane_agent_alive <pid> <handle>: the agent the file was written from is still the process holding that
# terminal: /proc/<pid> exists and its environ handle (cm_environ_handle) is <handle>. No /proc on this host
# (macOS): cannot tell, 0 (lane-handles.sh's own live check exits 3 there too). A process entry that
# cannot be read fails closed. Returns 0 alive, 1 the pid is gone, 2 it carries another terminal (or none), 3
# cannot tell, failing closed: its environ is unreadable (another uid, hidepid). What it proves: the process EXISTS and was STARTED with
# that terminal in its environment, not that Plugly has not moved it since. CM_PROC_ROOT is honoured with
# CM_TEST=1 only, as in live-agent.sh. Files with a pid only come from live-agent.sh output, which needs
# /proc, so a host without it never holds a pid to check.
_cm_lane_agent_alive() {
  local root=/proc
  if [ "${CM_TEST:-}" = 1 ] && [ -n "${CM_PROC_ROOT:-}" ]; then root="$CM_PROC_ROOT"; fi
  [ -d "$root" ] || return 0
  [ -d "$root/$1" ] || return 1
  [ -r "$root/$1/environ" ] || return 3
  cm_environ_handle "$root/$1/environ"
  if [ -n "$CM_EH_HANDLE" ] && [ "$CM_EH_HANDLE" = "$2" ]; then return 0; fi
  return 2
}

# _cm_lane_handle_read <lane>: sets LH_STATE (fresh | stale | bad | missing), LH_HANDLE, LH_AT, LH_AGE.
_cm_lane_handle_read() {
  local f h host agent pid at ts now max
  LH_STATE=missing; LH_HANDLE=""; LH_AT=""; LH_AGE=""; LH_WHY=""
  f="$(cm_lane_dir "$1")/handle" || { LH_STATE=bad; return; }
  # a failed write marked this lane: whatever file is still there is known to be out of date
  if [ -L "$CM_HOME/lanes/.failed" ]; then LH_STATE=bad; LH_WHY="lanes/.failed is a symlink: refused"; return; fi
  if [ -e "$CM_HOME/lanes/.failed/$1" ]; then LH_STATE=bad; return; fi
  [ -e "$f" ] || return 0
  [ -s "$f" ] || { LH_STATE=bad; return; }   # an empty file is not "never checked"
  IFS=$'\t' read -r h host agent pid at < "$f" || true
  case "$h" in -) ;; ''|-*|*[!A-Za-z0-9._:-]*) LH_STATE=bad; return ;; esac
  ts="$(jq -rn --arg t "$at" '$t | fromdateiso8601' 2>/dev/null)"
  case "$ts" in ''|*[!0-9]*) LH_STATE=bad; return ;; esac
  now="$(date +%s)"; max="$(cm_lane_handle_max_age)"
  LH_HANDLE="$h"; LH_AT="$at"; LH_AGE=$((now - ts))
  # a file dated in the future (clock skew) is not trusted either
  if [ "$LH_AGE" -ge -60 ] && [ "$LH_AGE" -le "$max" ]; then LH_STATE=fresh; else LH_STATE=stale; fi
  # A fresh file for a LOCAL agent whose process is gone, or no longer holds that terminal, is stale: the
  # agent exited or moved inside the window, and a send would land in the shell left in the terminal.
  if [ "$LH_STATE" = fresh ] && [ "$h" != - ] && [ "${host:-local}" = local ]; then
    case "$pid" in ''|-|*[!0-9]*) ;; *)
      _cm_lane_agent_alive "$pid" "$h"; case "$?" in
        0) ;;
        1) LH_STATE=stale; LH_WHY="agent pid $pid is gone" ;;
        2) LH_STATE=stale; LH_WHY="agent pid $pid does not carry terminal $h" ;;
        *) LH_STATE=stale; LH_WHY="agent pid $pid cannot be inspected (environ unreadable)" ;;
      esac ;;
    esac
  fi
}

# cm_lane_handle <lane>: prints the terminal handle to send to. A terminal send to a lane that has a lane file
# should read this, never the ledger. A caller that cannot (fleet-state.sh push_freeze messages the -sweeper
# lanes, which have no lane file) reads a live `terminal list` and sends only when the worktree has exactly
# one Claude terminal (the same two-agents rule).
#   file fresh, handle set      print it, 0. "Fresh" for a local agent also means its pid still exists and
#                               still holds that terminal (/proc/<pid>/environ); otherwise it is stale.
#   file fresh, handle "-"      no live agent (or not one agent): nothing printed, 1
#   file stale, bad (unparsable, empty, a failed write on record) or MISSING
#                               the live check is re-run for this lane first (lane-handles.sh --worker);
#                               still not fresh after that (nothing written: the check could not run, the
#                               lane is not in the ledger): nothing printed, 3. Never a handle from the
#                               ledger, never a stale or unverified one.
#   bad usage                   2
cm_lane_handle() {
  local lane="${1:-}" n
  [ -n "$lane" ] || { cm_warn "cm_lane_handle: usage: cm_lane_handle <lane>"; return 2; }
  case "$lane" in .*|*[!A-Za-z0-9._-]*) cm_warn "lane handle: \"$lane\" is not a lane name"; return 2 ;; esac
  cm_lane_dir "$lane" >/dev/null || return 3   # a symlinked lanes/ or lanes/<id>: not verifiable, no send
  _cm_lane_handle_read "$lane"
  if [ "$LH_STATE" != fresh ]; then
    cm_warn "lane handle: $lane file is $LH_STATE${LH_AGE:+ ($LH_AGE s old)}${LH_WHY:+, $LH_WHY}: re-checking the live agent"
    if [ ! -x "$CM_LANE_HANDLES_SH" ]; then cm_warn "lane handle: $CM_LANE_HANDLES_SH is missing or not executable: no re-check possible"; fi
    "$CM_LANE_HANDLES_SH" --worker "$lane" --quiet </dev/null >/dev/null 2>&1 || true
    _cm_lane_handle_read "$lane"
    if [ "$LH_STATE" != fresh ]; then
      cm_warn "lane handle: $lane has no fresh handle after the re-check ($LH_STATE): no send"; return 3
    fi
  fi
  case "$LH_STATE" in
    fresh)
      if [ "$LH_HANDLE" = - ]; then cm_warn "lane handle: $lane has no usable live agent as of $LH_AT: no send"; return 1; fi
      printf '%s\n' "$LH_HANDLE"; return 0 ;;
  esac
  n="${LH_STATE:-?}"; cm_warn "lane handle: $lane: unexpected state $n"; return 3
}

# A healthy Claude pane ends with one of these footers (boot-sweep.sh tick mode): the status line, the
# permissions line, the shortcuts hint, or a subagent/task row. A shell prompt (any style) or an error never does.
# shellcheck disable=SC2034  # read by boot-sweep.sh
CM_FOOTER_RE='⏵⏵|⏸|plan mode on|bypass permissions|accept edits on|auto-accept|\? for shortcuts|esc to interrupt|(·|•)[[:space:]]+eff(ort)?[[:space:]]+[a-z]+|ctx \[|^[[:space:]]*(◯|●|◐|◑|⎿|✻|✢|✳|✶|✽)[[:space:]]'
# One model/effort line of a Claude pane: the banner ("<Model> <ver> with <effort> effort") or the status line
# ("<model>-<ver> · eff <effort>"). spawn-verify.sh judges the bottom-most such line against the expected model.
# shellcheck disable=SC2034  # read by spawn-verify.sh
CM_ANY_MODEL_RE='[[:alpha:]]+[ -]?[0-9]+(\.[0-9]+)?[^[:alnum:]]{1,6}(with )?[a-z]*[ ]?(effort|eff )'

# cm_text_looks_secret: reads text on stdin, exit 0 when it looks like a credential, a brief or a private path.
# The ONE place a script that publishes free text (followups.sh escalate) asks "may this leave the host?". It is
# the union of (1) the shape list of scan-secrets.sh (RES there: RE_PK, RE_TP, RE_TPB with its BND left boundary,
# RE_SK, RE_JWT, RE_AWS, RE_URL, RE_PW, RE_BEARER), copied below with the length minimums lowered where a gate that
# refuses may be stricter than a counter, (2) the vendor prefixes programme-rollup.sh scrubs (glpat-, ghr_, xapp-,
# xoxa/xoxe), npm tokens and a plain "the password is ..." sentence, and (3) brief and private-path shapes. The text
# is checked as read AND with every non-ASCII byte removed, so a soft hyphen, a variation selector or a combining
# mark inside a key cannot split it. A heuristic, not a scanner: it refuses, it does not grade. Keep the shapes in
# step with scan-secrets.sh (test/followups-escalate.sh section 9 feeds one sample per shape).
_cm_ci() { printf '%s' "$1" | awk '{ o = ""; for (i = 1; i <= length($0); i++) { c = substr($0, i, 1); if (c ~ /[A-Za-z]/) o = o "[" tolower(c) toupper(c) "]"; else o = o c } print o }'; }
_cm_secret_init() {   # lazy: building the case-insensitive names costs forks, and every script sources this file
  [ -z "${CM_RE_SECRET_READY:-}" ] || return 0
  CM_RE_SECRET_BND='(^|\\[ntr]|%[0-9A-Fa-f]{2}|[^A-Za-z0-9_-])'
  CM_RE_SECRET_PWNAME="($(_cm_ci PASSWORD)|$(_cm_ci PASSWD)|$(_cm_ci PWD)|$(_cm_ci PASSPHRASE)|$(_cm_ci SECRET)|$(_cm_ci API)_?$(_cm_ci KEY)|$(_cm_ci ACCESS)_?$(_cm_ci TOKEN)|$(_cm_ci AUTH)_?$(_cm_ci TOKEN))"
  # the scan-secrets.sh shapes (case-sensitive; the *_ci ones spell their letters out)
  CM_RE_SECRET_SCAN=(
    '-----BEGIN [A-Z ]*PRIVATE KEY-----'
    '(sk-ant-|sk-proj-|whsec_|ghp_|gho_|ghs_|ghu_|ghr_|github_pat_|xox[abeprs]-|sbp_|sb_secret_)[A-Za-z0-9_-]{16,}'
    # the Stripe-style keys end in a word that snake_case text also ends in (task_test_data): a letter before
    # the prefix means it is the tail of a longer word, not a key. Any other character before it (=, a space, an underscore, a digit)
    # is not, and neither is a JSON or URL escape (a literal \n, \t, %3D: they end in a letter but are not part of a word).
    '(^|\\[ntr]|%[0-9A-Fa-f]{2}|[^A-Za-z])(sk_live_|sk_test_|rk_live_|rk_test_)[A-Za-z0-9_-]{16,}'
    "${CM_RE_SECRET_BND}(sk-svcacct-|sk-admin-|sk-or-|sk-None-|AIza)[A-Za-z0-9_-]{16,}"
    "${CM_RE_SECRET_BND}sk-[A-Za-z0-9]{48}"
    'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
    '(AKIA|ASIA)[A-Z0-9]{16}'
    "[A-Za-z][A-Za-z0-9+.-]*://[^/[:space:]:@\"']{0,64}:[^/[:space:]@\"']{1,}@"
    "${CM_RE_SECRET_PWNAME}[A-Za-z_]{0,12}[\\\\\"']{0,6}[[:space:]]*[:=][[:space:]]*[\\\\\"']{0,6}[^[:space:]\"',;)}\\\\]{10,}"
    "$(_cm_ci BEARER)[[:space:]]+[A-Za-z0-9._~+/=-]{24,}"
  )
  CM_RE_SECRET_READY=1
}
CM_RE_SECRET_CS='(AKIA|ASIA)[A-Z0-9]{12,}|npm_[A-Za-z0-9]{20,}'
CM_RE_SECRET_CI='(ghp|gho|ghs|ghu|ghr|github_pat)_[A-Za-z0-9_]{10,}|glpat-[A-Za-z0-9_-]{10,}|xapp-[A-Za-z0-9-]{8,}|xox[abeprs]-[A-Za-z0-9-]{8,}|(^|[^A-Za-z0-9-])sk-[A-Za-z0-9_-]{16,}|(^|\\[ntr]|%[0-9A-Fa-f]{2}|[^A-Za-z])[sr]k_(live|test)_[A-Za-z0-9]{8,}|whsec_[A-Za-z0-9]{8,}|sb_(secret|publishable)_[A-Za-z0-9_-]{8,}|sbp_[A-Za-z0-9]{12,}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.|AIza[0-9A-Za-z_-]{20,}|-----BEGIN|_authToken[[:space:]]*=[[:space:]]*[^[:space:]]{6,}|(password|passwd|passphrase|secret|token|api[_-]?key)[[:space:]]*[=:][[:space:]]*([A-Za-z0-9+/_.-]{3,}[0-9]|[A-Za-z0-9+/_.-]*[0-9][A-Za-z0-9+/_.-]{3,})|(password|passwd|passphrase|secret|api[_-]?key)[[:space:]]+(is|was|are|=)[[:space:]]+[^[:space:]]*[0-9][^[:space:]]*|(password|passwd|passphrase)[[:space:]]+(is|was)[[:space:]]+[^[:space:]]{8,}|\.secrets|(^|[^[:alnum:]_.])\.env([^[:alnum:]_]|$)|briefs?/|/home/[A-Za-z0-9._-]+/|/Users/[A-Za-z0-9._-]+/|/root/|~/|bearer [A-Za-z0-9._-]{12,}'
_cm_secret_hit() { # $1 = text; 0 when any shape matches (a newline is a line break for grep, so a key after one still counts)
  local re; _cm_secret_init
  for re in "${CM_RE_SECRET_SCAN[@]}"; do grep -Eq -e "$re" <<<"$1" && return 0; done
  grep -Eq -e "$CM_RE_SECRET_CS" <<<"$1" && return 0
  grep -Eqi -e "$CM_RE_SECRET_CI" <<<"$1"
}
cm_text_looks_secret() {
  local t a; t="$(cat)"
  _cm_secret_hit "$t" && return 0
  a="$(printf '%s' "$t" | LC_ALL=C tr -d '\200-\377')"
  [ "$a" = "$t" ] && return 1
  _cm_secret_hit "$a"
}

# ---- local Supabase stacks -----------------------------------------------------------------------
# The Supabase CLI keys a local stack by its project id (`project_id` in supabase/config.toml), and
# labels every container `com.supabase.cli.project=<id>`. Nothing ties a container to a worktree:
# the containers carry only that label and the compose project label, and
# their mounts are named volumes, so a stack outlives the worktree that started it. The checked-in id
# is shared by every worktree that does not override it, so an id alone never proves ownership.
#
# CM_SB_SCAN_SH: ONE fixed POSIX sh script, run on the target host with every worktree path as a
# positional argument (locally `sh -c "$CM_SB_SCAN_SH" sh <paths>`, over ssh `sh -s -- <paths>` with
# the script on stdin, teardown.sh through its rrun). Tab separated facts, then an end marker:
#   W <path> <project id>         the project_id in <path>/supabase/config.toml ("" when none)
#   D ok|nodocker|unreachable     whether docker could be read at all
#   CLI yes|no                    whether the supabase CLI is on PATH (only after D ok)
#   C <container id> <project id> a RUNNING container carrying the Supabase CLI label
#   M <container id> <source>     a bind mount of that container
#   END
# Over ssh the shell is non-interactive with a short PATH, so the usual docker and supabase install dirs are
# appended there (only when the shell is an ssh session). docker never reads this script's stdin (over ssh the script itself arrives there). A host with no docker, or a docker that does not answer, says so: callers never read that as "no
# stacks" (cm_sb_parse keeps it as docker=nodocker|unreachable). Read-only.
# shellcheck disable=SC2016,SC2034  # single quotes on purpose (the text runs on the target host); used by teardown.sh and discover.sh
CM_REMOTE_PATH_FIX='if [ -n "${SSH_CONNECTION:-}" ]; then PATH="$PATH:/usr/local/bin:/opt/homebrew/bin:$HOME/.local/bin:/snap/bin"; export PATH; fi'
# shellcheck disable=SC2016,SC2034
CM_SB_SCAN_SH="$CM_REMOTE_PATH_FIX"'
q=$(printf "\047")
for p in "$@"; do
  id=$(sed -n -e "s/^[[:space:]]*project_id[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" -e "s/^[[:space:]]*project_id[[:space:]]*=[[:space:]]*$q\([^$q]*\)$q.*/\1/p" "$p/supabase/config.toml" 2>/dev/null | head -n 1)
  printf "W\t%s\t%s\n" "$p" "$id"
done
if ! command -v docker >/dev/null 2>&1; then printf "D\tnodocker\nEND\n"; exit 0; fi
t=""; command -v timeout >/dev/null 2>&1 && t="timeout 20"
if ! rows=$($t docker ps --filter label=com.supabase.cli.project --format "{{.ID}} {{.Label \"com.supabase.cli.project\"}}" 2>/dev/null </dev/null); then
  printf "D\tunreachable\nEND\n"; exit 0
fi
printf "D\tok\n"
if command -v supabase >/dev/null 2>&1; then printf "CLI\tyes\n"; else printf "CLI\tno\n"; fi
printf "%s\n" "$rows" | while read -r cid pid; do
  [ -n "$cid" ] && printf "C\t%s\t%s\n" "$cid" "$pid"
done
ids=$(printf "%s\n" "$rows" | awk "NF { printf \"%s \", \$1 }")
if [ -n "$ids" ]; then
  # One inspect for every container (a host can hold many): "<12 char id> <bind mount source>".
  # shellcheck disable=SC2086
  $t docker inspect -f "{{\$id := printf \"%.12s\" .Id}}{{range .Mounts}}{{if eq .Type \"bind\"}}{{\$id}} {{.Source}}{{\"\\n\"}}{{end}}{{end}}" $ids 2>/dev/null </dev/null | while read -r cid src; do
    [ -z "$src" ] || printf "M\t%s\t%s\n" "$cid" "$src"
  done
fi
printf "END\n"'

# cm_sb_id_ok <id>: a Supabase project id is safe to pass on a command line (the CLI allows
# letters, digits, dot, dash and underscore). Anything else is ignored with a warning, never run.
cm_sb_id_ok() {
  case "$1" in ''|*[!A-Za-z0-9_.-]*|-*) return 1 ;; esac
  return 0
}

# cm_sb_parse: stdin = the CM_SB_SCAN_SH output; stdout = one JSON object
#   {complete, docker, worktrees:[{path, projectId}], stacks:[{projectId, containers, mounts:[...]}]}
# complete is false when the END marker is missing (cut off) or docker was not readable.
cm_sb_parse() {
  jq -Rsc '
    split("\n") | map(select(length > 0) | split("\t")) as $r
    | ([$r[] | select(.[0] == "D") | .[1]] | first // "missing") as $d
    | ($r | map(select(.[0] == "END")) | length > 0) as $end
    | {complete: ($end and $d == "ok"),
       ended: $end,
       docker: $d,
       supabaseCli: (([$r[] | select(.[0] == "CLI") | .[1]] | first // "no") == "yes"),
       worktrees: [$r[] | select(.[0] == "W") | {path: .[1], projectId: (.[2] // "")}],
       stacks: ([$r[] | select(.[0] == "C") | {cid: .[1], projectId: (.[2] // "")}] as $c
         | [$r[] | select(.[0] == "M") | {cid: .[1], source: (.[2] // "")}] as $m
         | $c | group_by(.projectId)
         | map({projectId: .[0].projectId, containers: length,
                mounts: ([ .[] as $x | $m[] | select(.cid == $x.cid) | .source ] | unique)}))}'
}

# cm_sb_collect <host> <kind> <ssh-target> <truncated:true|false> <worktree path>...: one census entry
#   {host, ok, error, docker, truncated, worktrees:[{path, projectId}], stacks:[{projectId, containers, mounts}]}
# for a reachable host: the scan runs here when <kind> is local, over `ssh <ssh-target>` (key auth only,
# bounded) otherwise. ok is false when the scan did not finish (ssh failed, timed out, cut off); docker says
# ok, nodocker or unreachable, and neither of the last two is ever read as "no stacks" (classify.jq
# turns them into a CHECK INCOMPLETE gap). <truncated> says the host's worktree list was cut off.
cm_sb_collect() {
  local h="$1" kind="$2" target="$3" trunc="$4" raw="" rc=0 args="" a parsed
  shift 4
  if [ "$kind" = local ]; then
    raw="$(cm_timeout 40 sh -c "$CM_SB_SCAN_SH" sh "$@" 2>/dev/null)" || rc=$?
  else
    case "$target" in -*|*[[:space:]]*|'')
      jq -cn --arg h "$h" --arg t "$target" '{host:$h, ok:false, error:("invalid ssh target " + ($t | tojson)), docker:"unknown", truncated:false, worktrees:[], stacks:[]}'
      return 0 ;; esac
    for a in "$@"; do args="$args '$(printf '%s' "$a" | sed "s/'/'\\\\''/g")'"; done
    raw="$(printf '%s\n' "$CM_SB_SCAN_SH" | cm_timeout 40 ssh -o BatchMode=yes -o ConnectTimeout=8 -- "$target" "sh -s --$args" 2>/dev/null)" || rc=$?
  fi
  parsed="$(printf '%s\n' "$raw" | cm_sb_parse 2>/dev/null)" || parsed=""
  [ -n "$parsed" ] || parsed='{"ended":false,"docker":"missing","worktrees":[],"stacks":[]}'
  printf '%s' "$parsed" | jq -c --arg h "$h" --argjson rc "$rc" --argjson tr "$trunc" '
    {host: $h, ok: (.ended and $rc == 0),
     error: (if .ended and $rc == 0 then null
             elif $rc == 124 or $rc == 142 then "stack scan timed out"
             else "stack scan did not finish (exit \($rc))" end),
     docker: .docker, truncated: $tr, worktrees: .worktrees, stacks: .stacks}'
}

# ---- typed input boundary: repeated keys and the ledger version (references/input-contract.md) ----------------------------------------
# The ledger, and every document or CLI reply a decision reads, is raw input. A key written twice in one object is invisible to jq (it keeps the last),
# so the document is scanned by scripts/jdupkeys (python3) on the same bytes that are parsed. Fails CLOSED: a scan that cannot run is an unreadable document.
_CM_INPUT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# cm_input_dupkeys [file]: one JSON path per line for every object key written twice in the same object, at ANY depth and whatever the values
# (scripts/jdupkeys scans the document itself: jq and `jq --stream` keep or lose one of two equal keys). Returns 0 when scanned
# (nothing printed = no repeat), non-zero when the scan failed (the caller treats the document as unreadable; 2 from jdupkeys itself): no python3, no such file, not exactly one JSON
# value, NaN, Infinity, a number that does not fit a double, a decimal that is not a whole number but rounds to one, or a lone surrogate escape.
cm_input_dupkeys() {
  local f="${1:-$(cm_ledger_path)}"
  command -v python3 >/dev/null 2>&1 || return 2
  python3 "$_CM_INPUT_DIR/jdupkeys" "$f"
}

# cm_ledger_schema_version [ledger]: the ledger's `schemaVersion`. Prints one word and returns:
#   a positive integer  0  the version (the key ABSENT or null is version 1: a legacy ledger, read with today's legacy defaults for ABSENT keys)
#   invalid             1  the key is present but is not a positive whole number (text, 0, a negative, a fraction, true, an object, a list):
#                          an invalid value is invalid in EVERY version, so a caller holds or refuses and never reads it as 1
#   unreadable          2  no such file, not JSON, not one object, a scan that fails, or a decimal that is not a whole number but rounds to one anywhere in the ledger
#                          (a schemaVersion written twice is `invalid`: jq would keep only the last)
# A reader of the boundary applies a legacy default for an ABSENT key only while this prints 1.
cm_ledger_schema_version() {
  local L="${1:-$(cm_ledger_path)}" out snap dups
  [ -r "$L" ] || { printf 'unreadable\n'; return 2; }
  # the bytes are read ONCE into a private snapshot and scanned, as the typed view does: a scan that fails, or a decimal that is not a whole number but
  # rounds to one, is an unreadable ledger; a schemaVersion written twice is invalid (jq would keep only the last)
  snap="$(mktemp "${TMPDIR:-/tmp}/cm-version.XXXXXX")" || { printf 'unreadable\n'; return 2; }
  if ! cat -- "$L" > "$snap" 2>/dev/null || ! dups="$(cm_input_dupkeys "$snap")"; then rm -f -- "$snap"; printf 'unreadable\n'; return 2; fi
  if ! out="$(jq -r -s --arg dups "$dups" 'if length != 1 or (.[0] | type) != "object" then "unreadable"
      elif ($dups | split("\n") | index("[\"schemaVersion\"]")) != null then "invalid"
      else .[0].schemaVersion as $v
        | if $v == null then "1"
          elif ($v | type) == "number" and $v >= 1 and $v == ($v | floor) and $v < 1000000 then ($v | floor | tostring)
          else "invalid" end end' "$snap" 2>/dev/null)"; then rm -f -- "$snap"; printf 'unreadable\n'; return 2; fi
  rm -f -- "$snap"
  printf '%s\n' "$out"
  case "$out" in unreadable) return 2 ;; invalid) return 1 ;; esac
  return 0
}

# ---- typed input boundary: the bash adapter (scripts/input-view.jq, references/input-contract.md) --------------------------------------
# raw ledger -> scripts/input-view.jq (typed view + decisions) -> these functions -> a program acts only on permit:true.
# Fails CLOSED: a jq crash, a missing module or helper, a scan that fails or an unreadable file is a refusal, never a permit.
# No program calls these yet: moving the programs onto the boundary is a later change.

# cm_input_cfg: the one cfg JSON the module reads ({states, dead, noresume, legacy, types}; types is the closed type table of the worker row, its live object and its health object), built from the CM_STATES_* lists and CM_JQ_NAME_DEFS above.
cm_input_cfg() {
  jq -nc --arg all "$CM_STATES_ALL" --arg dead "$CM_STATES_DEAD" --arg nr "$CM_STATES_NORESUME" --arg leg "$CM_STATES_LEGACY" "$CM_JQ_NAME_DEFS"'
    def w: split(" ") | map(select(. != ""));
    {states: ($all | w), dead: ($dead | w), noresume: ($nr | w),
     legacy: ($leg | w | map(split("=") | {key: .[0], value: .[1]}) | from_entries),
     types: {row: cm_row_types, live: cm_live_types, health: cm_health_types}}'
}

# cm_input_bundle [ledger]: reads the ledger ONCE into a private snapshot and builds, from those same bytes, {readable, doc, dups}. The parse and
# the duplicate-key scan never see two different reads. Any failure (read, scan, parse, not exactly one object) is readable:false, rc 1.
cm_input_bundle() {
  local f="${1:-$(cm_ledger_path)}" snap dups out
  snap="$(mktemp "${TMPDIR:-/tmp}/cm-input.XXXXXX")" || { printf '{"readable":false,"doc":null,"dups":[]}\n'; return 1; }
  if cat -- "$f" > "$snap" 2>/dev/null \
     && dups="$(cm_input_dupkeys "$snap")" \
     && dups="$(printf '%s' "$dups" | jq -sc '.' 2>/dev/null)" \
     && out="$(jq -c -s --argjson dups "$dups" 'if length == 1 and (.[0] | type) == "object" then {readable: true, doc: .[0], dups: $dups} else {readable: false, doc: null, dups: []} end' "$snap" 2>/dev/null)"; then
    rm -f -- "$snap"
    printf '%s\n' "$out"
    [ "$(printf '%s' "$out" | jq -r '.readable' 2>/dev/null)" = true ]
    return
  fi
  rm -f -- "$snap"
  printf '{"readable":false,"doc":null,"dups":[]}\n'; return 1
}

# cm_input_view_of <bundle-json>: the typed view (envelope cm.input/v1) of a bundle from cm_input_bundle, on stdout. rc 1 when the bundle is not readable.
cm_input_view_of() {
  local bundle="${1:-}" cfg
  cfg="$(cm_input_cfg)" || { printf '{"schema":"cm.input/v1","readable":false}\n'; return 1; }
  printf '%s' "$bundle" | jq -c -L "$_CM_INPUT_DIR" --argjson cfg "$cfg" \
    'include "input-view"; .dups as $d | (if .readable then .doc else null end) | iv_apply_dups(iv_view(.; $cfg); $d)' 2>/dev/null \
    || { printf '{"schema":"cm.input/v1","readable":false}\n'; return 1; }
  [ "$(printf '%s' "$bundle" | jq -r '.readable' 2>/dev/null)" = true ]
}

# cm_input_view [ledger]: the typed view of the ledger, read once (cm_input_bundle). Returns 0 when read, 1 when the file is unreadable, the scan
# failed or the file is not one JSON object (the view then has readable:false, so every decision on it refuses).
cm_input_view() {
  local f="${1:-$(cm_ledger_path)}" bundle
  bundle="$(cm_input_bundle "$f")" || { cm_input_view_of "$bundle"; return 1; }
  cm_input_view_of "$bundle"
}

# _cm_input_refusal <action> <target> <why>: a refusal decision as JSON; every value goes through jq --arg, so a hostile id cannot break it.
_cm_input_refusal() {
  jq -nc --arg a "${1:-}" --arg t "${2:-}" --arg w "${3:-}" '{action: $a, target: $t, permit: false, reasons: [$w], snapshot: null}' 2>/dev/null \
    || printf '{"permit":false,"reasons":["refused"],"snapshot":null}\n'
}

# _cm_input_args [args...]: the ONE argument parser of cm_input_decide and cm_input_revalidate. The flags --host H and --view-file F may stand in ANY position among the
# arguments; the one positional is the ledger. Refused, never guessed: a flag with no value (the last argument, or followed by another of our flags), an empty value, a
# flag given twice, an unknown option, an empty ledger, and a SECOND positional. Result in _CMI_HOST (default local), _CMI_VF, _CMI_LEDGER (empty = the default ledger).
# Returns 1 with the reason in _CMI_ERR.
_cm_input_args() {
  local sh=0 sv=0 sp=0 flag
  _CMI_HOST=local; _CMI_VF=""; _CMI_LEDGER=""; _CMI_ERR=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --host|--view-file)
        flag="$1"
        # the next argument is the value, unless it is another flag of ours: then this flag has none
        if [ $# -lt 2 ]; then _CMI_ERR="the option $flag needs a value"; return 1; fi
        case "$2" in --host|--view-file) _CMI_ERR="the option $flag needs a value"; return 1 ;; esac
        case "$flag" in
          --host) [ "$sh" = 0 ] || { _CMI_ERR="the option --host is given twice"; return 1; }; sh=1
                  case "$2" in ''|*[[:space:]]*) _CMI_ERR="the host this decision is for is empty or has a space"; return 1 ;; esac
                  _CMI_HOST="$2" ;;
          --view-file) [ "$sv" = 0 ] || { _CMI_ERR="the option --view-file is given twice"; return 1; }; sv=1
                  [ -n "$2" ] || { _CMI_ERR="the option --view-file needs a non-empty value"; return 1; }
                  _CMI_VF="$2" ;;
        esac
        shift 2 ;;
      -*) _CMI_ERR="unknown option $1"; return 1 ;;
      *)
        [ "$sp" = 0 ] || { _CMI_ERR="an extra argument: $1 (the ledger is already $_CMI_LEDGER)"; return 1; }; sp=1
        [ -n "$1" ] || { _CMI_ERR="the ledger path is empty"; return 1; }
        _CMI_LEDGER="$1"; shift ;;
    esac
  done
  return 0
}

# _cm_input_decide_jq <action> <target> <host> [view file...]: the decision for ONE view document, read from the files given or from stdin. The view documents are
# slurped and counted BEFORE iv_decide runs, so a second document, trailing garbage and empty input are jq failures that print nothing (jq -s parses the whole
# input before it emits), never a decision made from the first document. A view FILE is handed to jq as it is, never read through a command substitution: that drops
# NUL bytes, and text that jq rejects would become a valid view. The caller reads this function's exit status: a non-empty output is not proof it worked.
_cm_input_decide_jq() {
  local action="$1" target="$2" host="$3"
  shift 3
  jq -c -s -L "$_CM_INPUT_DIR" --arg a "$action" --arg t "$target" --arg h "$host" \
    'include "input-view"; (if length == 1 and (.[0] | type) == "object" then .[0] else error("not exactly one view document") end) | iv_decide($a; .; $t; {host: $h})' "$@" 2>/dev/null
}

# cm_input_decide <action> <target> [--host H] [--view-file F] [ledger]: the decision JSON {action,target,permit,reasons,snapshot} on stdout.
# action: sleep | nudge | resume | capacity_kill | teardown. Returns 0 when permit is true, 1 when refused. A failure to compute the decision prints a
# refusal and returns 2: the caller must not act on 2 either. Fail closed on EVERY failure: the exit status of the jq that decides is read (a non-empty
# output is not proof: jq prints the decision for the first document and then fails on a malformed tail), the view must be exactly ONE document (a second
# document, trailing garbage, an empty file and a NUL byte all refuse), and a view producer that failed (cm_input_view) never permits. The flags may stand
# anywhere; a flag with no value, an unknown flag and a second positional are refused (_cm_input_args, shared with cm_input_revalidate).
cm_input_decide() {
  local action="${1:-}" target="${2:-}" host vf f out view vrc=0 jrc
  [ $# -ge 2 ] || { _cm_input_refusal "$action" "$target" "usage: cm_input_decide <action> <target> [--host H] [--view-file F] [ledger]"; return 2; }
  shift 2
  _cm_input_args "$@" || { _cm_input_refusal "$action" "$target" "$_CMI_ERR"; return 2; }
  host="$_CMI_HOST"; vf="$_CMI_VF"; f="${_CMI_LEDGER:-$(cm_ledger_path)}"
  if [ -n "$vf" ]; then out="$(_cm_input_decide_jq "$action" "$target" "$host" "$vf")"; jrc=$?
  else
    # the view is read into a variable so the producer's own status is kept (a pipe would hide it)
    view="$(cm_input_view "$f")" || vrc=$?
    out="$(printf '%s\n' "$view" | _cm_input_decide_jq "$action" "$target" "$host")"; jrc=$?
  fi
  if [ "$jrc" != 0 ] || [ -z "$out" ]; then _cm_input_refusal "$action" "$target" "the decision could not be computed"; return 2; fi
  # the answer is one object with a boolean permit, or it is not a decision
  printf '%s' "$out" | jq -es 'length == 1 and (.[0] | type) == "object" and (.[0].permit | type) == "boolean"' >/dev/null 2>&1 \
    || { _cm_input_refusal "$action" "$target" "the decision could not be computed"; return 2; }
  # a failed view producer prints a view with readable:false, which iv_decide refuses with its reason (kept, rc 1); a permit from it is refused outright
  if [ "$vrc" != 0 ] && printf '%s' "$out" | jq -e '.permit == true' >/dev/null 2>&1; then _cm_input_refusal "$action" "$target" "the decision could not be computed: the view could not be read"; return 2; fi
  printf '%s\n' "$out"
  printf '%s' "$out" | jq -e '.permit == true' >/dev/null 2>&1
}

# cm_input_revalidate <decision-json> [--host H] [--view-file F] [ledger]: decide again NOW and compare. Returns 0 only when it is still permitted, is for the
# SAME action and the SAME target, and the snapshot is unchanged since <decision-json>. What is printed is always the truth: permit:true only on return 0; a
# changed snapshot prints permit:false with the reason. Use it right before acting, under whatever lock the action takes. The action and the target are read from
# the decision with `read -d ''`, which keeps every byte: a command substitution would drop a trailing newline and turn the target "T<newline>" into the row "T".
cm_input_revalidate() {
  local prior="${1:-}" a="" t=""
  shift || true
  # a NUL in the action or target cannot be held in a shell variable: such a decision is refused (the filter prints nothing for it)
  IFS= read -r -d '' a < <(printf '%s' "$prior" | jq -j '.action | strings | select(contains("\u0000") | not)' 2>/dev/null) || true
  IFS= read -r -d '' t < <(printf '%s' "$prior" | jq -j '.target | strings | select(contains("\u0000") | not)' 2>/dev/null) || true
  _cm_input_revalidate_for "$a" "$t" "$prior" "$@"
}
# _cm_input_revalidate_for <action> <target> <decision-json> [args as cm_input_decide]: the body of cm_input_revalidate with the action and target given as shell
# variables. The comparison is done in jq: the prior and the fresh decision must both be for exactly <action> and <target>, the prior must have permitted, and the
# snapshots must be equal.
_cm_input_revalidate_for() {
  local a="$1" t="$2" prior="$3" now rc
  shift 3
  [ -n "$a" ] && [ -n "$t" ] || { _cm_input_refusal "$a" "$t" "no prior decision to revalidate"; return 2; }
  # the prior decision is exactly one object; a valid first document followed by text that does not parse is not a decision
  printf '%s' "$prior" | jq -es 'length == 1 and (.[0] | type) == "object"' >/dev/null 2>&1 || { _cm_input_refusal "$a" "$t" "the prior decision is not exactly one readable document"; return 2; }
  now="$(cm_input_decide "$a" "$t" "$@")"; rc=$?
  if [ "$rc" != 0 ]; then printf '%s\n' "$now"; return 1; fi
  if jq -en --argjson a "$prior" --argjson b "$now" --arg act "$a" --arg tgt "$t" \
       '$a.permit == true and $a.snapshot == $b.snapshot and $a.action == $act and $a.target == $tgt and $b.action == $act and $b.target == $tgt' >/dev/null 2>&1; then
    printf '%s\n' "$now"; return 0
  fi
  printf '%s' "$now" | jq -c '.permit = false | .reasons += ["the ledger changed since the decision (snapshot differs)"]' 2>/dev/null \
    || _cm_input_refusal "$a" "$t" "the ledger changed since the decision"
  return 1
}

# cm_input_live <terminals|worktrees>: a live reply (Plugly / ssh, JSON on stdin) as ONE typed envelope on stdout, always: empty input, text that
# is not JSON, and every wrong shape give {complete:false, reason, ...} and rc 1; rc 0 only for a complete list. Callers read `.complete` and `.terminals` /
# `.worktrees` (agent: agent|shell|unknown per terminal); an incomplete list is never read as an empty one.
cm_input_live() {
  local kind="${1:-}" cfg out snap dups rc
  case "$kind" in terminals|worktrees) ;; *) printf '{"complete":false,"reason":"usage: cm_input_live <terminals|worktrees>"}\n'; return 1 ;; esac
  cfg="$(cm_input_cfg)" || { printf '{"complete":false,"reason":"cfg unreadable"}\n'; return 1; }
  # the reply is read ONCE into a private file; the repeated-key scan and the parse see the same bytes. A scan that fails (not JSON, empty, no python3)
  # is an unreadable reply, never a complete one.
  snap="$(mktemp "${TMPDIR:-/tmp}/cm-live.XXXXXX")" || { printf '{"complete":false,"reason":"no temp file"}\n'; return 1; }
  # the copy status counts: a copy that read part of the reply and then failed is not the reply (the bytes it got may scan and parse as a complete list)
  if cat > "$snap" 2>/dev/null; then rc=0; else rc=1; fi
  if [ "$rc" = 0 ]; then dups="$(cm_input_dupkeys "$snap")"; rc=$?; fi
  if [ "$rc" = 0 ]; then dups="$(printf '%s' "$dups" | jq -sc '.' 2>/dev/null)" || rc=2; fi
  if [ "$rc" != 0 ]; then rm -f -- "$snap"; printf '{"name":"%s","complete":false,"reason":"the reply could not be read or scanned for repeated keys","rows":[],"%s":[]}\n' "$kind" "$kind"; return 1; fi
  out="$(jq -c -R -s -L "$_CM_INPUT_DIR" --argjson cfg "$cfg" --argjson dups "$dups" --arg k "$kind" 'include "input-view";
      (try fromjson catch null) as $r | if $k == "terminals" then iv_live_terminals($r; $cfg; $dups) else iv_live_worktrees($r; $cfg; $dups) end' "$snap" 2>/dev/null)" || out=""
  rm -f -- "$snap"
  [ -n "$out" ] || { printf '{"complete":false,"reason":"the reply could not be read"}\n'; return 1; }
  printf '%s\n' "$out"
  [ "$(printf '%s' "$out" | jq -r '.complete' 2>/dev/null)" = true ]
}
