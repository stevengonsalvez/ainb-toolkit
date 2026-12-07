#!/usr/bin/env bash
# sync-status.sh: tick step: is the newest row of the upstream sync log good? One line, always.
#
#   scripts/sync-status.sh              # read the log
#   scripts/sync-status.sh --cached     # no GitHub call: repeat the last verdict (the tick uses it during a rate backoff)
#
# Reads the log through `gh api` (no local checkout, so any host can run it) from config tick.sync_status:
#   repo <owner/name>, log <path in the repo>, ref <branch>, fix_pr_search <gh search text, optional>.
# Exit 0: the newest row has status "good". Exit 3: it has any other status, or the log cannot be read
# or parsed (an unreadable log is never read as good). Exit 2: tick.sync_status is not configured.
# The line starts `SYNC good` or `SYNC BLOCKED`. Every live verdict is kept in $CM_HOME/sync-status.last with its repo, log and ref (a
# cached verdict for another source is `SYNC BLOCKED (source changed ...)`, exit 3); --cached
# prints it again marked `(unverified, rate backoff)`: a blocker stays blocked (exit 3) until a live read sees a good
# row, and no earlier verdict is blocked too (fails closed). A cached good older than 2 h, or a live read that did not
# finish, is blocked. Both GitHub calls are bounded by CM_SYNC_GH_TIMEOUT seconds (default 30).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
case "${1:-}" in -h|--help) sed -n '2,15p' "$0"; exit 0 ;; esac
REPO="$(cm_cfg .tick.sync_status.repo)"; LOG="$(cm_cfg .tick.sync_status.log)"
REF="$(cm_cfg .tick.sync_status.ref main)"; SEARCH="$(cm_cfg .tick.sync_status.fix_pr_search)"
SRC="$REPO $LOG $REF"   # a cached verdict belongs to this source only
LAST="$CM_HOME/sync-status.last"
# save <GOOD|BLOCKED> <line>: keep the verdict and the time of this live read for --cached. When it cannot be kept the
# old record is removed: an older GOOD must never outlive a newer verdict (--cached then says no earlier verdict, blocked)
save() {
  if printf '%s\n%s\n%s\n%s\n' "$1" "$2" "$(date +%s)" "$SRC" > "$LAST.new.$$" 2>/dev/null && mv -f -- "$LAST.new.$$" "$LAST" 2>/dev/null; then return 0; fi
  rm -f -- "$LAST.new.$$" "$LAST"
}
# finish <GOOD|BLOCKED> <line> <exit code>: print the verdict line, keep it, exit
finish() { echo "$2"; save "$1" "$2"; exit "$3"; }
if [ "${1:-}" = --cached ]; then
  v="$(sed -n 1p "$LAST" 2>/dev/null)"; l="$(sed -n 2p "$LAST" 2>/dev/null)"; t="$(sed -n 3p "$LAST" 2>/dev/null)"; src="$(sed -n 4p "$LAST" 2>/dev/null)"
  # a verdict read from another repo, log or ref (or a record without one) says nothing about this source
  if [ -n "$v" ] && [ "$src" != "$SRC" ]; then echo "SYNC BLOCKED (source changed, unverified, rate backoff): the cached verdict was for '${src:-unknown}', now '$SRC'"; exit 3; fi
  case "$v" in
    GOOD)
      # a good older than 2 h (or with no read time) proves nothing now
      case "$t" in ''|*[!0-9]*) t=0 ;; esac
      if [ $(( $(date +%s) - t )) -gt 7200 ]; then echo "SYNC BLOCKED stale (cached good older than 2h): ${l#SYNC good }"; exit 3; fi
      echo "SYNC good (unverified, rate backoff) last live read: ${l#SYNC good }"; exit 0 ;;
    BLOCKED) echo "SYNC BLOCKED (unverified, rate backoff): ${l#SYNC BLOCKED }"; exit 3 ;;
    *) echo "SYNC BLOCKED (unverified, rate backoff): no earlier verdict on record"; exit 3 ;;
  esac
fi
command -v jq >/dev/null 2>&1 || { cm_warn "missing dependency: jq"; exit 2; }
command -v gh >/dev/null 2>&1 || { cm_warn "missing dependency: gh"; exit 2; }
if [ -z "$REPO" ] || [ -z "$LOG" ]; then cm_warn "tick.sync_status.repo and .log are not set in the config"; exit 2; fi

GHT="${CM_SYNC_GH_TIMEOUT:-30}"
# a live read that never finishes (killed, hung) leaves a blocked record, not the old verdict
save BLOCKED "SYNC BLOCKED unverified: a live read of $LOG on $REPO@$REF started and did not finish"
rows="$(cm_timeout "$GHT" gh api -H 'Accept: application/vnd.github.raw' "repos/$REPO/contents/$LOG?ref=$REF" 2>/dev/null </dev/null)" \
  || finish BLOCKED "SYNC BLOCKED unreadable: cannot read $LOG on $REPO@$REF (gh api failed); treated as not good" 3
# jq -R over the lines: each non-blank line must be exactly ONE JSON object (fromjson refuses two glued objects, a
# torn line or a non-object) or the whole log is unparseable and blocks. The verdict is decided
# in jq, from the exact status "good" (never from word splitting); the display fields follow, tab separated.
info="$(printf '%s\n' "$rows" | jq -rRn '
  def when: (.at // .ts // .finishedAt // "?");
  def age: (try ((now - (when | sub("\\.[0-9]+"; "") | fromdateiso8601)) / 3600 | floor | tostring) catch "?");
  def f: tostring | if . == "" then "?" else . end;
  [inputs | select(test("\\S")) | fromjson | if type == "object" then . else error("row is not an object") end]
  | if length == 0 then ["BLOCKED", "none", "?", "?", "?"] else
    (last) as $n | ([.[] | select(.status == "good")] | last) as $g
    | [(if $n.status == "good" then "GOOD" else "BLOCKED" end), ($n.status // "none" | f), ($n | when | f), ($n | age),
       (if $g then ($g | when | f) else "never" end)] end | @tsv' 2>/dev/null)" \
  || finish BLOCKED "SYNC BLOCKED unparseable: $LOG on $REPO@$REF is not one JSON row per line; treated as not good" 3
IFS=$'\t' read -r verdict st at age lastgood <<<"$info"
prs="none"
# the verdict is kept before the optional PR lookup: a hang there cannot lose it
if [ "$verdict" = GOOD ]; then save GOOD "SYNC good newest=$st at=$at age=${age}h lastgood=$lastgood fixPRs=unknown"
else save BLOCKED "SYNC BLOCKED newest=$st at=$at age=${age}h lastgood=$lastgood fixPRs=unknown: must be a row in every tick table until good"; fi
if [ -n "$SEARCH" ]; then
  prs="$(cm_timeout "$GHT" gh pr list --repo "$REPO" --state open --search "$SEARCH" --json number --jq '[.[] | "#\(.number)"] | join(",")' 2>/dev/null </dev/null)" || prs="unknown"
  prs="${prs:-none}"
fi
line="newest=$st at=$at age=${age}h lastgood=$lastgood fixPRs=$prs"
if [ "$verdict" = GOOD ]; then finish GOOD "SYNC good $line" 0; fi
finish BLOCKED "SYNC BLOCKED $line: must be a row in every tick table until good" 3
