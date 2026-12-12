#!/usr/bin/env bash
# config-check.sh: the config doctor. Fails when the active config is missing a
# required key, holds a value of the wrong shape (bad enum, bad time, a token
# where a path belongs) or contains anything that looks like a secret.
#
#   scripts/config-check.sh                  # the active config (lib.sh cm_config_file)
#   scripts/config-check.sh --config <file>  # a specific file, e.g. config.example.yaml
#
# Exit 0 when every check passes, 1 on any failure, 2 on a usage error.
# Read-only. The active config is the one lib.sh picks: CM_CONFIG, else config.yaml
# next to SKILL.md, else $CM_HOME/config.yaml (config.example.yaml is never read
# unless named with --config).
# Required: schema, project.name, project.owner.name and id, github.org, main_repo and
# only_repos (names, no globs), worktrees.plugly_repo and self_name, hosts.home, backup.host, merge.command without
# --match-head-commit (scripts/merge.sh appends it) and, like merge.env_prefix, without the characters merge.sh refuses,
# merge.gates.ci_gate (a command or none), merge.gates.ready_value a string when set, and {head} in
# merge.gates.evidence and merge.gates.review_verdict. Optional keys are
# checked only when set: the shape of the schedule, merge, messaging, lanes,
# telemetry, ci, unlinked_prs, tick and health blocks. Run it after every config edit.
# shellcheck disable=SC2016  # the single-quoted filters are jq programs, not shell
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

CFG=""
case "${1:-}" in
  --config) CFG="${2:-}"; [ -n "$CFG" ] || { cm_warn "--config needs a file"; exit 2; } ;;
  -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
  '') ;;
  *) cm_warn "unknown arg: $1"; exit 2 ;;
esac
[ -n "$CFG" ] || [ -z "${CM_CONFIG:-}" ] || [ -r "$CM_CONFIG" ] || { cm_warn "CM_CONFIG=$CM_CONFIG is not readable"; exit 1; }
[ -n "$CFG" ] || CFG="$(cm_config_file)" || { cm_warn "no config.yaml found (CM_CONFIG, next to SKILL.md, or \$CM_HOME)"; exit 1; }
[ -r "$CFG" ] || { cm_warn "cannot read $CFG"; exit 1; }
command -v jq >/dev/null 2>&1 || { cm_warn "missing dependency: jq"; exit 1; }
command -v yq >/dev/null 2>&1 || { cm_warn "missing dependency: yq (mikefarah v4)"; exit 1; }
JSON="$(yq -o=json -I=0 '.' "$CFG" 2>/dev/null)" || { cm_warn "$CFG is not valid YAML"; exit 1; }
printf '%s' "$JSON" | jq -e 'type == "object"' >/dev/null 2>&1 || { cm_warn "$CFG is not a YAML mapping"; exit 1; }

FAILS=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { FAILS=$((FAILS + 1)); printf 'FAIL %s\n' "$1"; }

# req <label> <jq filter that must be true>
req() {
  if printf '%s' "$JSON" | jq -e -L "$HERE" "include \"tick-steps\"; $2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi
}
# opt <label> <jq path> <jq predicate on the value>: passes when the key is absent or null
opt() {
  req "$1" "($2) as \$v | \$v == null or (\$v | $3)"
}
nonempty_str='(type == "string" and length > 0)'
hhmm='(type == "array" and all(.[]; type == "string" and test("^([01][0-9]|2[0-3]):[0-5][0-9]$")))'

printf 'config: %s\n' "$CFG"
req "schema is concertmaster.config/v1"        '.schema == "concertmaster.config/v1"'
if printf '%s' "$JSON" | jq -e '(.cli // "plugly") == "plugly"' >/dev/null 2>&1; then
  ok "cli is plugly (or unset)"
else
  bad "cli is plugly (or unset)"
fi
req "project.name"                              ".project.name | $nonempty_str"
req "project.owner.name"                        ".project.owner.name | $nonempty_str"
req "project.owner.id"                          ".project.owner.id | $nonempty_str"
req "github.org"                                ".github.org | $nonempty_str"
req "github.main_repo"                          ".github.main_repo | $nonempty_str"
if printf '%s' "$JSON" | jq -e ".worktrees.plugly_repo | $nonempty_str" >/dev/null 2>&1; then
  ok "worktrees.plugly_repo"
else
  bad "worktrees.plugly_repo"
fi
req "worktrees.self_name"                       ".worktrees.self_name | $nonempty_str"
req "hosts.home"                                ".hosts.home | $nonempty_str"
req "github.only_repos is a non-empty list of strings" '.github.only_repos | type == "array" and length > 0 and all(.[]; type == "string" and length > 0)'
req "github.only_repos holds names, no glob characters" '(.github.only_repos // []) | all(.[]; type == "string" and (test("[*?\\[\\]]") | not))'
req "merge.command is set, without --match-head-commit (merge.sh appends it)" '(.merge.command // "") | type == "string" and (gsub("\\s"; "") | length > 0) and (contains("--match-head-commit") | not)'
req "merge.env_prefix does not carry --match-head-commit" '(.merge.env_prefix // "") | type == "string" and (contains("--match-head-commit") | not)'
req "merge.command names the repo only as -R {org}/{repo} and holds no -- word" '(.merge.command // "") | [splits("[ \t]+")] | map(select(length > 0)) as $w
  | ([range(0; $w | length) as $i | select($w[$i] == "-R" or $w[$i] == "--repo") | $w[$i + 1]]) as $r
  | ($r | length > 0 and all(. == "{org}/{repo}")) and ([$w[] | select(. == "--" or (startswith("-R") and . != "-R") or startswith("--repo="))] | length == 0)'
req "merge.command holds {pr} once (the first positional after merge), no -R inside a flag cluster, no \$ and no brace but the placeholders" '(.merge.command // "") | type == "string"
  and ([splits("[ \t]+")] | map(select(length > 0)) as $w
    | ([$w[] | select(. == "{pr}")] | length == 1)
      and ([range(0; $w | length) as $i | select($w[$i] == "merge") | $w[$i + 1:] as $a
            | [range(0; $a | length) as $j | select(($a[$j] | startswith("-") | not) and ($j == 0 or (($a[$j - 1] | IN("-R", "--repo")) | not))) | $a[$j]] | .[0]]
           | all(. == "{pr}"))
      and ([$w[] | select(test("^-[^-]*R") and . != "-R")] | length == 0))
  and (contains("$") | not)
  and (gsub("\\{(pr|org|repo|head)\\}"; "") | test("[{}]") | not)'
req "merge.env_prefix holds only NAME=value words, never GH_REPO" '(.merge.env_prefix // "") | type == "string" and ([splits("[ \t]+")] | map(select(length > 0)) | all(test("^[A-Za-z_][A-Za-z0-9_]*=[^ \t]*$") and (startswith("GH_REPO=") | not)))'
req "merge.command and merge.env_prefix hold none of # ; | & ( ) < > a quote, a backslash, a backtick or a newline" '[.merge.command, .merge.env_prefix] | all(.[]; . == null or (type == "string" and (test("[#;|&()<>\u0027\"\\\\`\n]") | not)))'
req "merge.gates.ready_value is a non-blank string when set" '.merge.gates.ready_value | . == null or (type == "string" and (gsub("\\s"; "") | length > 0))'
req "merge.gates.ci_gate is a command or none"  '(.merge.gates.ci_gate // "") | type == "string" and (gsub("\\s"; "") | length > 0)'
req "merge.gates.evidence takes {head}"         '(.merge.gates.evidence // "") | contains("{head}")'
req "merge.gates.review_verdict takes {head}"   '(.merge.gates.review_verdict // "") | contains("{head}")'
# billing_fallback.expires_at: a real calendar date (date prints it back unchanged), today or later
EXP_BAD=""
while IFS= read -r e; do
  if ! [[ "$e" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || [ "$(cm_date_roundtrip "$e")" != "$e" ] || [[ "$(date -u +%F)" > "$e" ]]; then
    EXP_BAD="$EXP_BAD ${e:-<missing>}"
  fi
done < <(printf '%s' "$JSON" | jq -r '[(.merge.per_repo // {})[] | objects | .billing_fallback | objects] | .[] | (.expires_at // "") | tostring')
if [ -z "$EXP_BAD" ]; then ok "merge.per_repo billing_fallback.expires_at is a YYYY-MM-DD date, not past"
else bad "merge.per_repo billing_fallback.expires_at is a YYYY-MM-DD date, not past (got:$EXP_BAD)"; fi
opt "merge.per_repo test_paths are maps with a compiling docs_only_regex" '.merge.per_repo' \
  '[.[] | objects | select(has("test_paths")) | .test_paths] | all(.[]; type == "object" and ((.docs_only_regex // "") as $re | ($re | type) == "string" and (try ("" | test($re) | true) catch false)))'
# never_start workflows must each be covered by a rail glob (pr-evidence.sh matches the same way)
NSW_BAD=""
while IFS= read -r w; do
  [ -n "$w" ] || continue
  hit=0
  while IFS= read -r g; do
    # shellcheck disable=SC2254
    case "$w" in $g) hit=1; break ;; esac
  done < <(printf '%s' "$JSON" | jq -r '.deploy.rails[]?.paths[]?')
  [ "$hit" = 1 ] || NSW_BAD="$NSW_BAD $w"
done < <(printf '%s' "$JSON" | jq -r '[(.merge.per_repo // {})[] | objects | (.billing_fallback | objects | .never_start_workflows // [])[]] | .[]')
if [ -z "$NSW_BAD" ]; then ok "merge.per_repo never_start_workflows are each a rail path"; else bad "merge.per_repo never_start_workflows are each a rail path (not railed:$NSW_BAD)"; fi
# The off-host copy is the only way back for a ledger whose host is lost: an empty peer means no copy at all.
if printf '%s' "$JSON" | jq -e ".backup.host | $nonempty_str" >/dev/null 2>&1; then ok "backup.host"
else bad "backup.host is empty or missing: set it to the ssh alias of another host (references/recovery.md § Off-host backup); without it the ledger dies with this host"; fi

opt "github.exclude_repo_patterns is a list of strings" '.github.exclude_repo_patterns' 'type == "array" and all(.[]; type == "string" and length > 0)'
opt "worktrees.never_touch is a list of strings"        '.worktrees.never_touch' 'type == "array" and all(.[]; type == "string" and length > 0)'
opt "worktrees.path_match compiles as a regex"          '.worktrees.path_match' 'type == "string" and (. as $re | try ("" | test($re) | true) catch false)'
opt "hosts.min_free_disk_gb is a number"                '.hosts.min_free_disk_gb' 'type == "number" and . >= 0'
opt "hosts.defaults.maxWorkers is a whole number, 1 or more" '.hosts.defaults.maxWorkers' 'type == "number" and . >= 1 and . == floor'
opt "hosts.per_host: every maxWorkers is a whole number, 1 or more" '.hosts.per_host' 'type == "object" and all(.[]; (.maxWorkers // 1) | type == "number" and . >= 1 and . == floor)'
opt "hosts.same_machine is a list of fleet name lists, 2 or more names each" '.hosts.same_machine' \
  'type == "array" and all(.[]; type == "array" and length >= 2 and all(.[]; type == "string" and test("^[A-Za-z0-9._-]+$")))'
opt "schedule.deploy_windows are HH:MM"                 '.schedule.deploy_windows' "$hhmm"
opt "schedule.digest_times are HH:MM"                   '.schedule.digest_times' "$hhmm"
opt "schedule.tick_delays_s are positive numbers"       '.schedule.tick_delays_s' 'type == "object" and all(.[]; type == "number" and . > 0)'
opt "merge.strategy is merge, squash or rebase"         '.merge.strategy' 'IN("merge", "squash", "rebase")'
opt "merge.command names the PR ({pr})"                 '.merge.command' 'type == "string" and contains("{pr}")'
opt "deploy.migrations_dir is a plain relative path"      '.deploy.migrations_dir' 'type == "string" and test("^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$") and (test("(^|/)\\.(/|$)") | not) and (contains("..") | not)'
opt "deploy.caps_workflows is a list of plain relative paths" '.deploy.caps_workflows' 'type == "array" and all(.[]; type == "string" and test("^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$") and (test("(^|/)\\.(/|$)") | not) and (contains("..") | not))'
opt "merge.migration_check.bases is a list of branch names" '.merge.migration_check.bases' 'type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$") and (contains("..") | not) and (endswith(".lock") | not))'
opt "messaging.owner_digest.adapter is wacli, slack, email or none" '.messaging.owner_digest.adapter' 'IN("wacli", "slack", "email", "none")'
req "messaging.owner_digest.send is set unless the adapter is none" \
  '(.messaging.owner_digest // null) as $d | $d == null or ($d.adapter // "none") == "none" or ($d.send | type == "string" and length > 0)'
opt "outward_messages values are autonomous or draft_first" '.outward_messages' 'type == "object" and all(.[]; IN("autonomous", "draft_first"))'
opt "lanes: each has a name, a boolean standing and a known agent" '.lanes' \
  'type == "array" and all(.[]; (.name | type == "string" and length > 0) and (.standing | type == "boolean") and ((.agent // "claude") | IN("claude", "codex", "agy")))'
opt "lanes: names are unique"                           '.lanes' '(map(.name) | length) == (map(.name) | unique | length)'
opt "lanes: an issue is a whole number, 1 or more"      '.lanes' 'all(.[]; (.issue // null) == null or (.issue | type == "number" and . >= 1 and . == floor))'
opt "github.record_repo is a repo name"                 '.github.record_repo' 'type == "string" and test("^[A-Za-z0-9._-]+$")'
req "no never_touch name is a lane name" \
  '((.worktrees.never_touch // []) | map(ascii_downcase)) as $nt
   | ([(.lanes // [])[] | .name | ascii_downcase] | map(select(. as $k | $nt | index($k))) | length) == 0'
opt "telemetry.base_url is https (or empty)"            '.telemetry.base_url' 'type == "string" and (. == "" or startswith("https://"))'
opt "telemetry.project_id matches ^p_[a-z0-9][a-z0-9-]{0,38}\$ (or empty)" '.telemetry.project_id' 'type == "string" and (. == "" or test("^p_[a-z0-9][a-z0-9-]{0,38}$"))'
opt "telemetry.tenant_id is not a placeholder"          '.telemetry.tenant_id' 'type == "string" and (test("[<>\"[:space:]]") | not)'
opt "telemetry.token_file is a path (~, / or \$), never a token" '.telemetry.token_file' 'type == "string" and test("^(~|/|\\$)[^ ]*$")'
opt "intake.chats: each chat has a jid"                 '.intake.chats' 'type == "object" and all(.[]; (.jid | type == "string" and length > 0))'
opt "away.timeout_minutes is a positive number"         '.away.timeout_minutes' 'type == "number" and . > 0'
opt "ci.queue.threshold and minutes are positive numbers" '.ci.queue' 'type == "object" and ((.threshold // 1) | type == "number" and . > 0) and ((.minutes // 1) | type == "number" and . > 0)'
opt "unlinked_prs.since is an ISO-8601 UTC time"        '.unlinked_prs.since' 'type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")'
opt "unlinked_prs.skip_authors is a list of strings"    '.unlinked_prs.skip_authors' 'type == "array" and all(.[]; type == "string" and length > 0)'
opt "unlinked_prs.include_drafts is a boolean"          '.unlinked_prs.include_drafts' 'type == "boolean"'
opt "unlinked_prs.timeout_s is a positive number"       '.unlinked_prs.timeout_s' 'type == "number" and . > 0'
opt "automations.names is a list of strings"            '.automations.names' 'type == "array" and all(.[]; type == "string" and length > 0)'
opt "automations.expected is a list of strings"         '.automations.expected' 'type == "array" and all(.[]; type == "string" and length > 0)'
opt "automations.forbidden_agents is a list of strings" '.automations.forbidden_agents' 'type == "array" and all(.[]; type == "string" and length > 0)'
opt "automations.duplicate_pattern compiles as a regex" '.automations.duplicate_pattern' 'type == "string" and (. as $re | try ("" | test($re) | true) catch false)'
opt "health minutes, seconds and hours are whole numbers" '.health' \
  'type == "object" and all(to_entries[] | select(.key | test("_(minutes|seconds|hours)$")); .value == null or (.value | type == "number" and . >= 0 and . == floor))'
opt "tick.every_min is one of the installer's values"   '.tick.every_min' 'IN(1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30)'
opt "tick.step_timeout_s is whole seconds, 1 or more"  '.tick.step_timeout_s' 'tick_timeout_ok'
opt "tick.sync_status has repo and log"                 '.tick.sync_status' 'type == "object" and (.repo | type == "string" and length > 0) and (.log | type == "string" and length > 0)'
opt "tick.steps: unique names, valid on_fail, timeout_s, needs, requires"  '.tick.steps' 'tick_steps_ok'
opt "health.cloud is gce or none"                       '.health.cloud' 'IN("gce", "none")'
opt "health.ignore_hosts is a list of host names"         '.health.ignore_hosts' 'type == "array" and all(.[]; type == "string" and test("^[A-Za-z0-9._-]+$"))'
opt "health.host_aliases maps a host name to a list of host names (a list of name lists belongs in hosts.same_machine)" '.health.host_aliases' \
  'type == "object" and all(to_entries[]; (.key | test("^[A-Za-z0-9._-]+$")) and (.value | type == "array" and all(.[]; type == "string" and test("^[A-Za-z0-9._-]+$"))))'
# One identity set across every host: its key, its per_host hostname, its health.host_aliases, and its ledger
# hosts.<h>.hostname (read first by lane-health.sh). The probe and the stop check before a sleep trust a host that answers
# as any of its names, so a name that belongs to two hosts would let one machine pass for the other, and a sleep could
# stop a session on the wrong host. Names are compared as the probe does: lowercase, cut at the first dot. A name equal to
# its OWN host's key or hostname is only redundant, so it passes. The ledger is read when it exists in $CM_HOME.
LEDGER_IDS='{}'
if [ -r "$(cm_ledger_path)" ] && jq -e '.hosts | type == "object"' "$(cm_ledger_path)" >/dev/null 2>&1; then
  LEDGER_IDS="$(jq -c '{hosts: (.hosts | map_values({hostname: (.hostname // null)}))}' "$(cm_ledger_path)" 2>/dev/null || echo '{}')"
  ok "host identity set includes the ledger hosts.<h>.hostname values"
else
  printf 'INFO host identity set: no ledger at %s, its hostnames are not compared\n' "$(cm_ledger_path)"
fi
# shellcheck disable=SC2016  # jq program
IDENT_JQ='def sn: ascii_downcase | split(".")[0];
   def arr: if type == "array" then .[] else empty end;
   (.hosts.per_host // {}) as $ph | (.health.host_aliases | objects // {}) as $al | ($led.hosts // {}) as $lh
   | (([$ph | keys[]] + [$al | keys[]] + [$lh | keys[]]) | unique) as $hs
   | [ $hs[] | . as $h
       | ([$h] + [(($ph[$h] // {}).hostname // empty) | strings] + [($al[$h] // null) | arr | strings] + [(($lh[$h] // {}).hostname // empty) | strings])
       | map(sn) | unique | map({n: ., h: $h})[] ]
   | group_by(.n) | map(select((map(.h) | unique | length) > 1) | .[0].n) | .[]'
COLL="$(printf '%s' "$JSON" | jq -r --argjson led "$LEDGER_IDS" "$IDENT_JQ" 2>/dev/null | tr '\n' ' ')"
if [ -z "${COLL// /}" ] && printf '%s' "$JSON" | jq -e --argjson led "$LEDGER_IDS" "[$IDENT_JQ] | length == 0" >/dev/null 2>&1; then
  ok "no host name (key, hostname, alias, ledger hostname) belongs to two hosts"
else
  bad "no host name (key, hostname, alias, ledger hostname) belongs to two hosts: ${COLL:-unreadable}"
fi
opt "health.daemon_units is a list of unit names"       '.health.daemon_units' 'type == "array" and all(.[]; type == "string" and test("^[A-Za-z0-9@._:-]+$"))'
opt "health.alerts.send is a command (or empty: inbox note only)" '.health.alerts.send' 'type == "string"'
opt "schedule.stall_rungs_min is 3 rising whole minutes (scripts/stall.sh)" '.schedule.stall_rungs_min' \
  'type == "array" and length == 3 and all(.[]; type == "number" and . > 0 and . == floor) and .[0] < .[1] and .[1] < .[2]'
# a fragment is a class phrase (lib.sh CM_JQ_CLASS_PHRASE): a wildcard, a negated class or a repeat voids "one class
# phrase and nothing else"
opt "drive.delegated_classes is a list of class phrases: regex fragments that compile, match no empty text, hold no wildcard, negated class or repeat (scripts/stall.sh)" '.drive.delegated_classes' \
  "$CM_JQ_CLASS_PHRASE"'type == "array" and all(.[]; class_phrase)'

# Secrets and house style, on the raw text. Pieces are split so this file never
# holds a literal token prefix itself.
PREFIX_RE="sb_""secret_|s""bp_[A-Za-z0-9]|sb_""publishable_|ey""J[A-Za-z0-9_-]{8,}|sk-""ant-|sk-""proj-|gh""p_[A-Za-z0-9]{8,}|github_""pat_|sk_""live_|rk_""live_|wh""sec_|AI""za[A-Za-z0-9_-]{8,}|AK""IA[A-Z0-9]{8,}|xo""x[bp]-|xkeys""ib-|-----BEGIN [A-Z ]*PRIVATE KEY"
# key: value pairs whose key names a secret; a value that is an env var name (A-Z0-9_) or
# a path (~, /, $) is a reference, not a secret.
KV_RE="(password|passwd|pass|api[_-]?key|secret|token|auth[_-]?token)[[:space:]]*[:=][[:space:]]*[\"']?[^\"'[:space:]#]{8,}"
LEAK=""
if LC_ALL=C grep -Eiq -- "$PREFIX_RE" "$CFG"; then LEAK=prefix; fi
# A reference is an env var name WITH an underscore (TELEMETRY_API_KEY: a base32 seed has none) or an
# absolute path under a well-known root (a base64 token that starts with / does not).
ENVNAME_RE='^[A-Z][A-Z0-9]*(_[A-Z0-9]+)+$'
PATH_RE='^(~/|\$[A-Z_]+/|/(home|etc|usr|var|opt|tmp|Users)/)[A-Za-z0-9._/-]*$'
while IFS= read -r line; do
  [ -n "$line" ] || continue
  val="${line#*[:=]}"; val="$(printf '%s' "$val" | sed -e "s/^[[:space:]]*//" -e "s/^[\"']//" -e "s/[\"'].*\$//")"
  if printf '%s' "$val" | LC_ALL=C grep -Eq -- "$ENVNAME_RE|$PATH_RE"; then continue; fi
  LEAK=keyvalue
done <<EOT
$(LC_ALL=C grep -Eio -- "$KV_RE" "$CFG")
EOT
if [ -n "$LEAK" ]; then bad "no secret-looking text in $(basename "$CFG") ($LEAK)"; else ok "no secret-looking text in $(basename "$CFG")"; fi
# owner asks (scripts/owner-ask.sh, scripts/hooks/no-menu-hook.sh): `page` is valid only with a pager command of the one accepted shape
OASK="$(printf '%s' "$JSON" | jq -r '.owner.asks // empty | strings')"; OPAGE="$(printf '%s' "$JSON" | jq -r '.owner.page_command // empty | strings')"
case "$OASK" in
  ""|menu) ok "owner.asks is ${OASK:-unset}: question menus stay allowed" ;;
  page)
    if [ -z "$OPAGE" ]; then bad "owner.asks is page but owner.page_command is empty: every menu would be denied and no ask could be paged (set a pager, or use asks: menu)"
    elif ! cm_page_command_ok "$OPAGE"; then bad "owner.page_command must be ONE executable plus plain arguments (no ; && || | < > quotes or substitutions), run without a shell"
    else ok "owner.asks is page with a pager command of the accepted shape"; fi ;;
  *) bad "owner.asks must be menu or page, got '$OASK'" ;;
esac
if [ "$OASK" != page ] && [ -n "$OPAGE" ]; then
  if cm_page_command_ok "$OPAGE"; then ok "owner.page_command has the accepted shape"; else bad "owner.page_command must be ONE executable plus plain arguments (no ; && || | < > quotes or substitutions), run without a shell"; fi
fi
# merge.review_round_cap was folded into review.max_rounds (#247): a copy that still sets it gets a warning, never a failure
if printf '%s' "$JSON" | jq -e '.merge.review_round_cap != null' >/dev/null 2>&1; then
  printf 'WARN merge.review_round_cap is no longer read: move its value to review.max_rounds\n'
fi
EMDASH="$(printf '\342\200\224')"
if grep -q -- "$EMDASH" "$CFG"; then bad "no em-dash in $(basename "$CFG")"; else ok "no em-dash in $(basename "$CFG")"; fi

printf 'config-check: %s failed\n' "$FAILS"
[ "$FAILS" -eq 0 ]
