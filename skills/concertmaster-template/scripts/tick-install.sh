#!/usr/bin/env bash
# tick-install.sh: put the scheduled tick (scripts/tick-runner.sh) in this user's crontab, once.
#
#   scripts/tick-install.sh --dry-run     # print the crontab it would write; write nothing
#   scripts/tick-install.sh               # write it, only when it differs from the crontab now
#
# The entry is one line ending in a marker comment, `# concertmaster-<project.id>-tick`. A crontab line is ours
# only when it ENDS in exactly that marker (after a space or at line start), so another project's marker that
# merely contains it is never touched. Our line is replaced in its place (an older copy migrates; a second marked line is dropped), every other line is kept
# as is, so a second run changes nothing and says `unchanged`. Never touches a systemd unit. It always prints
# our line and a summary first (never the rest of the crontab: it may hold secrets). The line carries the resolved CM_HOME and CM_CONFIG, so cron loads this project's
# config and state, and every value shell-quoted (printf %q). Schedule: config tick.every_min (default 20, a
# divisor of 60). PATH: CM_TICK_PATH, else the PATH of the shell that runs this. Output: $CM_HOME/tick-cron.log.
# The line starts `umask 077;` and also carries, when set in this shell before the config is read, CM_PROJECT_ID CM_LEDGER CM_SELF_PATH
# CM_SELF_HOST CM_SELF_WORKTREE CM_CLI_KIND CM_ORG CM_REPO PLUGLY_CLI_COMMAND PLUGLY_USER_DATA_PATH (the non-secret profile path: the CLI uses the default profile without it). (log and step files private). A value containing `%`, a control character or a
# non-ASCII byte is refused (cron turns a % into a newline, dash cannot parse printf %q's $'..'). A real write
# creates CM_HOME first (the log lives there), also when the line is unchanged; --dry-run creates nothing.
# CM_HOME, CM_CONFIG, CM_LEDGER, CM_SELF_PATH and PLUGLY_USER_DATA_PATH must be absolute paths (cron starts in another directory), and CM_LEDGER must be CM_HOME/ledger.json (the tick reads no other); a new
# CM_HOME is made mode 700.
# Before it replaces anything it runs `tick-runner.sh --preflight` as cron will start it (the cron PATH, CM_HOME,
# CM_CONFIG, the carried variables): every tool and the config the runner needs; it writes nothing; else exit 2. The rewrite is built in a
# temp file and refused (exit 1, crontab untouched) when a stage fails or a line that is not ours would change.
# An empty or relative entry in the cron PATH is refused (exit 2), and so is a relative fleet CLI path (the runner's preflight).
# CM_ONLY_REPOS set in this shell is refused (exit 2): it is session-scoped, a cron line must not inherit it.
# Exit 0 unchanged or written; 1 crontab unreadable or write failed; 2 usage or bad config or value.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# the overrides set in this shell go into the cron line; read them before lib.sh fills the same names from the config
CARRY=(CM_PROJECT_ID CM_LEDGER CM_SELF_PATH CM_SELF_HOST CM_SELF_WORKTREE CM_CLI_KIND CM_ORG CM_REPO PLUGLY_CLI_COMMAND PLUGLY_USER_DATA_PATH)
PRE=(); for k in "${CARRY[@]}"; do [ -z "${!k:-}" ] || PRE+=("$k=${!k}"); done
ONLY_SET="${CM_ONLY_REPOS:-}"   # not carried: lib.sh may rewrite it
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
DRY=0
[ "$#" -le 1 ] || { echo "tick-install.sh: too many arguments ($#)" >&2; echo "usage: scripts/tick-install.sh [--dry-run | -h | --help]" >&2; exit 2; }
case "${1:-}" in
  --dry-run) DRY=1 ;;
  -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
  '') ;;
  *) cm_warn "unknown arg: $1"; exit 2 ;;
esac
[ -z "$ONLY_SET" ] || { cm_warn "refused: CM_ONLY_REPOS is set ('$ONLY_SET'); the override is session-scoped and would not be carried into the cron line: unset it or install from a clean environment"; exit 2; }
command -v crontab >/dev/null 2>&1 || { cm_warn "crontab not found"; exit 2; }
# an explicit CM_CONFIG that cannot be read is an error: lib.sh would quietly use the config next to the skill instead
[ -z "${CM_CONFIG:-}" ] || { [ -f "$CM_CONFIG" ] && [ -r "$CM_CONFIG" ]; } || { cm_warn "CM_CONFIG is not a readable file: '$CM_CONFIG' (refusing to fall back to another config)"; exit 2; }
PID="${CM_PROJECT_ID:-}"
case "$PID" in ''|*[!a-z0-9-]*) cm_warn "project.id must be set and use a-z0-9- only (it keys the marker): '$PID'"; exit 2 ;; esac
# the raw value: cm_cfg would read `false` as unset and install the default, though config-check refuses it
EVERY="$(printf '%s' "$CM_CFG_JSON" | jq -c '.tick.every_min | if . == null then 20 else . end' 2>/dev/null)"
case "$EVERY" in 1|2|3|4|5|6|10|12|15|20|30) ;; *) cm_warn "tick.every_min must be one of 1 2 3 4 5 6 10 12 15 20 30: '$EVERY'"; exit 2 ;; esac
case "$CM_HOME" in /*) ;; *) cm_warn "CM_HOME must be an absolute path (cron runs from another directory): '$CM_HOME'"; exit 2 ;; esac
case "${CM_CONFIG:-/}" in /*) ;; *) cm_warn "CM_CONFIG must be an absolute path (cron runs from another directory): '$CM_CONFIG'"; exit 2 ;; esac
[ -n "$CM_CONFIG_FILE" ] || { cm_warn "no config file resolved: the cron line would run without this project's config"; exit 2; }
CFG="$(cd "$(dirname "$CM_CONFIG_FILE")" && pwd)/$(basename "$CM_CONFIG_FILE")"
RUNNER="$HERE/tick-runner.sh"; TPATH="${CM_TICK_PATH:-$PATH}"; LOGF="$CM_HOME/tick-cron.log"
EXTRA=""; vals=("$RUNNER" "$TPATH" "$CM_HOME" "$CFG" "$LOGF")
for kv in ${PRE[@]+"${PRE[@]}"}; do
  case "${kv%%=*}" in
    CM_LEDGER|CM_SELF_PATH|PLUGLY_USER_DATA_PATH) case "${kv#*=}" in /*) ;; *) cm_warn "${kv%%=*} must be an absolute path (cron runs from another directory): '${kv#*=}'"; exit 2 ;; esac ;;
  esac
  vals+=("${kv#*=}"); EXTRA="$EXTRA ${kv%%=*}=$(printf %q "${kv#*=}")"; done
cm_ledger_conflict && { cm_warn "CM_LEDGER ('${CM_LEDGER:-unset}') is a different file than \$CM_HOME/ledger.json, or the ledger is a symlink: every tick would stop at ledger-guard. Unset CM_LEDGER, or point CM_HOME at its directory, and keep neither a symlink"; exit 2; }
for v in "${vals[@]}"; do
  case "$v" in *%*|*[[:cntrl:]]*) cm_warn "refused: a % or control character or non-ASCII byte in '$v' would break the cron line"; exit 2 ;; esac
  # printf %q writes a non-ASCII byte as $'..', which cron's /bin/sh (dash) cannot parse
  if printf '%s' "$v" | LC_ALL=C grep -q '[^ -~]'; then cm_warn "refused: a % or control character or non-ASCII byte in '$v' would break the cron line"; exit 2; fi
done
# an empty or relative PATH entry means "the directory cron starts in": a tool found there today is not found tomorrow
rest="$TPATH:"
while [ -n "$rest" ]; do
  e="${rest%%:*}"; rest="${rest#*:}"
  case "$e" in /*) ;; *) cm_warn "refused: the cron PATH ($TPATH) has an empty or relative entry ('$e'); use absolute directories only (set CM_TICK_PATH)"; exit 2 ;; esac
done
# Preflight, writes nothing: the entry that works today is only replaced when the runner passes its own --preflight
# (tools, ps session id, valid tick.steps) as cron will start it: env -i with HOME, that PATH, CM_HOME, CM_CONFIG and the carried variables.
pf="$(env -i HOME="$HOME" PATH="$TPATH" CM_HOME="$CM_HOME" CM_CONFIG="$CFG" ${PRE[@]+"${PRE[@]}"} "$RUNNER" --preflight 2>&1)" \
  || { cm_warn "refused: the runner cannot run on the cron PATH ($TPATH): $pf (set CM_TICK_PATH)"; exit 2; }
MARK="# concertmaster-$PID-tick"
LINE="*/$EVERY * * * * umask 077; PATH=$(printf %q "$TPATH") CM_HOME=$(printf %q "$CM_HOME") CM_CONFIG=$(printf %q "$CFG")$EXTRA $(printf %q "$RUNNER") >> $(printf %q "$LOGF") 2>&1 $MARK"

# crontab -l exits 1 with "no crontab for <user>" when there is none: that is an empty crontab, not a failure.
# stderr goes to its own file: a warning on a good read must not become crontab text.
ERRF="$(mktemp "${TMPDIR:-/tmp}/tick-install.XXXXXX")" || { cm_warn "cannot create a temp file"; exit 1; }
CURF=""; NEWF=""
trap 'rm -f -- "$ERRF" "$CURF" "$NEWF"' EXIT
cur="$(crontab -l 2>"$ERRF")" || { err="$(cat "$ERRF")"; case "$err" in *"no crontab"*) cur="" ;; *) cm_warn "cannot read the crontab: $err"; exit 1 ;; esac; }
# the first marked line is replaced where it stands (it may rely on env lines above it), later marked lines are dropped,
# the line is appended only when none matched. LINE goes through the environment: awk -v would eat the backslashes.
# The rewrite is built in temp files and checked before anything reaches `crontab -`: every stage must succeed, the
# result must hold our line once, and every line that is not ours must still be there, in order.
CURF="$(mktemp "${TMPDIR:-/tmp}/tick-install.XXXXXX")" && NEWF="$(mktemp "${TMPDIR:-/tmp}/tick-install.XXXXXX")" \
  || { cm_warn "cannot create a temp file"; exit 1; }
refuse() { cm_warn "refusing to write the crontab: $1 (nothing written)"; exit 1; }
printf '%s\n' "$cur" | sed '/./,$!d' > "$CURF" || refuse "cannot stage the current crontab"
LINE_ENV="$LINE" awk -v m="$MARK" '
  { t = $0; sub(/[ \t]+$/, "", t); n = length(t); k = length(m)
    if (n >= k && substr(t, n - k + 1) == m && (n == k || substr(t, n - k, 1) ~ /[ \t]/)) {
      if (!done) { print ENVIRON["LINE_ENV"]; done = 1 }
      next }
    print }
  END { if (!done) print ENVIRON["LINE_ENV"] }' "$CURF" | sed '/./,$!d' > "$NEWF" || refuse "the rewrite failed"   # no leading blank line when the crontab was empty
[ -s "$NEWF" ] || refuse "the rewrite is empty"
[ "$(grep -cxF -- "$LINE" "$NEWF")" = 1 ] || refuse "the rewrite does not hold our line exactly once"
MRE="(^|[[:blank:]])${MARK}[[:blank:]]*\$"
kept_old="$(grep -vE -- "$MRE" "$CURF"; [ $? -le 1 ])" || refuse "cannot compare the rewrite with the current crontab"
kept_new="$(grep -vE -- "$MRE" "$NEWF"; [ $? -le 1 ])" || refuse "cannot compare the rewrite with the current crontab"
[ "$kept_old" = "$kept_new" ] || refuse "the rewrite would change a line that is not ours"
new="$(cat "$NEWF")"
# The crontab may hold secrets (tokens, DSNs): print only our own line and what was done to the file, never the rest.
summary="$(awk -v m="$MARK" '
  { t = $0; sub(/[ \t]+$/, "", t); n = length(t); k = length(m)
    if (n >= k && substr(t, n - k + 1) == m && (n == k || substr(t, n - k, 1) ~ /[ \t]/)) { c++; if (!f) f = NR } }
  END { if (!c) print "appended"
        else { s = "replaced at line " f; if (c > 1) s = s ", dropped " (c - 1) " duplicate" (c > 2 ? "s" : ""); print s } }' "$CURF")" || refuse "cannot summarise the change"
printf '%s\ntick-install: %s\n' "$LINE" "$summary"
if [ "$DRY" = 1 ]; then
  if [ "$new" = "$cur" ]; then echo "tick-install: unchanged"; else echo "tick-install: dry run, would write the crontab above"; fi
  exit 0
fi
(umask 077; mkdir -p -- "$CM_HOME") || { cm_warn "cannot create $CM_HOME (the cron log goes there)"; exit 1; }
if [ "$new" = "$cur" ]; then echo "tick-install: unchanged"; exit 0; fi
crontab - < "$NEWF" || { cm_warn "crontab write failed"; exit 1; }
echo "tick-install: written"
