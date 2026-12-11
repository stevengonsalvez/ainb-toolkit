#!/usr/bin/env bash
# lane-wake-check.sh: a standing lane that has work queued for it and has gone quiet past its loop is stalled, whatever its
# comment says (#247 P-T2). A runner step. A lane whose loop stopped (empty prompt, no wake armed) keeps an "idle, waiting"
# comment and a live process, so lane-health.sh calls it "idle: fine" and runtime-check.sh, which reads only local Claude
# transcripts, never sees a lane on another host or another agent vendor. This check reads the fleet CLI only (no ssh), on
# every host, for every agent vendor.
#
#   scripts/lane-wake-check.sh [--ledger <file>]
#
# Per standing lane in the ledger (workers.<id>.standing exactly true; never asleep, gone, repurposed or parked):
#   its agent terminals  `plugly terminal list --json` on the lane's host, matched by worktree path, any agentIdentity
#   quiet                now minus the newest lastOutputAt of those terminals
#   limit                2 x the lane's loop: workers.<id>.loopIntervalMin, else lanes[<lane>].loop_minutes, else
#                        schedule.lane_loop_minutes (30)
#   queued               ledger queue.items with state queued or granted for the lane, plus lanes.<lane>.queue entries
#                        (the same definition scripts/stall.sh uses)
# Output, one line each, nothing for a healthy fleet:
#   IDLE-WITH-WORK <id> <host> agent=<agent> quiet=<m>m limit=<m>m queued=<n>   no output past its loop and work waiting:
#                                                                               its wake is gone; nudge or resume it
#   NO-AGENT <id> <host> queued=<n>                                             work waiting and no agent terminal at all
#   QUIET-UNKNOWN <id> <host> queued=<n>                                        work waiting, no lastOutputAt to judge by
#   UNREAD <host>: <why>                                                        that host's terminals were not read: its
#                                                                               lanes are not judged (never "fine")
# A lane with nothing queued is never flagged here (idle is its normal state).
# Exit: 0 nothing flagged; 1 a lane flagged; 3 nothing flagged but a host was not read; 2 usage or an unreadable ledger.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PLUGLY="$(cm_cli)" || exit 2
LEDGER="${CM_LEDGER:-$CM_HOME/ledger.json}"
while [ $# -gt 0 ]; do
  case "$1" in
    --ledger) LEDGER="${2:-}"; shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) cm_warn "lane-wake-check.sh: unknown arg: $1"; exit 2 ;;
  esac
  shift
done
jq -e 'type == "object"' "$LEDGER" >/dev/null 2>&1 || { cm_warn "lane-wake-check.sh: cannot read the ledger $LEDGER"; exit 2; }
NOWMS="${CM_NOW_MS:-$(( $(date +%s) * 1000 ))}"
DEF_LOOP="$(cm_cfg .schedule.lane_loop_minutes 30)"; [[ "$DEF_LOOP" =~ ^[0-9]+$ ]] || DEF_LOOP=30
LANES_CFG="$(cm_cfg_json '.lanes | arrays' '[]')"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cm-lane-wake.XXXXXX")" || { cm_warn "lane-wake-check.sh: cannot create a temp dir"; exit 1; }
trap 'rm -rf -- "${TMP:?}"' EXIT

# the lanes to judge, one JSON object per line: {id, host, path, lane, loop, queued}
# shellcheck disable=SC2016  # jq program
jq -c --argjson cfg "$LANES_CFG" --argjson def "$DEF_LOOP" "$CM_JQ_STATE_DEFS"'
  def lc: tostring | ascii_downcase;
  . as $L
  | ([ ($L.queue.items // [])[]? | select(type == "object" and ((.state // "") | IN("queued", "granted"))) | (.lane // "") | lc ]) as $qi
  | ($L.workers // {}) | to_entries[]
  | .key as $id | .value as $w
  | select(($w | type) == "object" and $w.standing == true)
  | select(($w.state | cm_state_asleep | not) and ($w.state | cm_state_dead | not) and (($w.state | cm_state_norm) != "parked"))
  | (($w.lane // "") | tostring) as $lane
  | select($lane != "")
  | ([ $cfg[]? | select(type == "object" and ((.name // "") | tostring) == $lane) | .loop_minutes ] | first) as $cl
  | (if ($w.loopIntervalMin | type) == "number" and $w.loopIntervalMin > 0 then $w.loopIntervalMin
     elif ($cl | type) == "number" and $cl > 0 then $cl else $def end) as $loop
  | ([ $qi[] | select(. == ($lane | lc)) ] | length) as $nq
  | (($L.lanes // {})[$lane].queue // [] | if type == "array" then length else 0 end) as $nl
  | {id: $id, host: (($w.host // "local") | tostring), path: (($w.path // $w.worktreePath // "") | tostring),
     lane: $lane, loop: $loop, queued: ($nq + $nl)}' "$LEDGER" > "$TMP/lanes.ndjson" 2>/dev/null \
  || { cm_warn "lane-wake-check.sh: cannot read the ledger workers"; exit 2; }

flagged=0; unread=0; sel=()
while IFS= read -r host; do
  [ -n "$host" ] || continue
  cm_cli_host_into sel "$host"
  if ! cm_timeout "${CM_HOST_TIMEOUT:-30}" "$PLUGLY" terminal list ${sel[@]+"${sel[@]}"} --json </dev/null >"$TMP/t.json" 2>"$TMP/t.err" \
     || ! jq -e '.result.terminals | type == "array"' "$TMP/t.json" >/dev/null 2>&1; then
    echo "UNREAD $host: $(head -c 120 "$TMP/t.err" | tr '\n' ' ')"; unread=1; continue
  fi
  # shellcheck disable=SC2016  # jq program
  out="$(jq -r --slurpfile t "$TMP/t.json" --arg host "$host" --argjson now "$NOWMS" '
    select(.host == $host and .queued > 0)
    | . as $l
    | [ $t[0].result.terminals[] | select((.worktreePath // "") == $l.path and ((.agentIdentity // "") | tostring) != "") ] as $ts
    | if ($ts | length) == 0 then "NO-AGENT \($l.id) \($host) queued=\($l.queued)"
      else ([ $ts[] | .lastOutputAt | select(type == "number") ] | max) as $last
        | if $last == null then "QUIET-UNKNOWN \($l.id) \($host) queued=\($l.queued)"
          else ((($now - $last) / 60000) | floor) as $q
            | if $q > (2 * $l.loop) then
                "IDLE-WITH-WORK \($l.id) \($host) agent=\([ $ts[] | .agentIdentity ] | unique | join(",")) quiet=\($q)m limit=\(2 * $l.loop)m queued=\($l.queued)"
              else empty end end end' "$TMP/lanes.ndjson")" || { echo "UNREAD $host: terminal list not judged"; unread=1; continue; }
  [ -z "$out" ] || { printf '%s\n' "$out"; flagged=1; }
done < <(jq -r '.host' "$TMP/lanes.ndjson" | sort -u)
[ "$flagged" = 0 ] || exit 1
[ "$unread" = 0 ] || exit 3
exit 0
