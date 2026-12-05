#!/usr/bin/env bash
# classify.sh: classify discover.sh output. Reads JSON on stdin.
#
#   scripts/discover.sh | scripts/classify.sh            # JSON
#   scripts/discover.sh | scripts/classify.sh --table    # human table
#   scripts/discover.sh | scripts/classify.sh --census   # the census line + each row over 0
#
# Env: CM_STUCK_MIN (default 45), CM_CONFIG (config file override). Rules live
# in classify.jq (the comment-claim reader is claims.jq, shared with teardown.sh). Reads the ledger ($CM_HOME/ledger.json): standing and beads
# epics come from it alone. Without a readable ledger every item is flagged
# standing-unknown (no retire or teardown suggested); names never decide.
# Reads the active config through lib.sh (CM_CONFIG, else config.yaml next to
# SKILL.md, else $CM_HOME/config.yaml; never config.example.yaml): its
# `ownership` block gives every in-scope worktree an `owner`, flags rows nobody
# owns ORPHAN and a lane lead whose session is gone while it owns open work
# LEAD-DEAD (SKILL.md § Ownership). No readable config: ownership is skipped
# (.ownership.configured=false), never guessed.
# Forbidden agents (config agents.forbidden, env CM_FORBIDDEN_AGENTS): each terminal in
# discover's `terminals` running one is a `.violations` row (host, worktree, handle, title,
# agent); --table prints a `violations:` line and one VIOLATION row each. Unlisted, offline,
# cut-off or failed hosts make the check incomplete (CHECK INCOMPLETE), never "none"; so does a
# reachable remote host that is only terminal-scanned (a forbidden-agent process there with no Plugly
# terminal is not seen). A local-only fleet is complete.
# Orphan Supabase stacks (running stacks no live worktree names): `.supabaseStacks` {orphans, complete, gaps};
# --census adds a `supabase-stacks: orphans N (target 0)` line (CHECK INCOMPLETE when docker or a host could
# not be read) and one row per stack, --table a `supabase-stacks: N` line and SUPABASE-STACK rows.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
MODE=json
case "${1:-}" in
  --table) MODE=table ;;
  --census) MODE=census ;;
  -h|--help) sed -n '2,/^set -euo/{/^#/p;}' "$0"; exit 0 ;;
  '') ;;
  *) printf 'classify.sh: unknown arg: %s\n' "$1" >&2; exit 2 ;;
esac

LEDGER="${CM_HOME:-$HOME/.concertmaster}/ledger.json"
# A ledger of another project is never read (cm_ledger_guard, lib.sh): exit 3 with the reason.
cm_ledger_guard "$LEDGER" || exit 3
LEDGER_WHY=""
if [ -s "$LEDGER" ] && jq -e 'type == "object"' "$LEDGER" >/dev/null 2>&1; then
  # a workers that is false or a list, or a key written twice under workers (jq keeps the last), cannot say which lane stands: held and SAID (lib.sh cm_workers_gate)
  if LEDGER_WHY="$(cm_workers_gate "$LEDGER")"; then LEDGER_ARGS=(--slurpfile ledger "$LEDGER")
  else
    printf 'classify.sh: ledger %s cannot be read as a worker map (%s): every item standing-unknown\n' "$LEDGER" "${LEDGER_WHY:-unreadable}" >&2
    LEDGER_ARGS=(--argjson ledger '[]')
  fi
else
  printf 'classify.sh: ledger %s missing or unreadable: every item standing-unknown\n' "$LEDGER" >&2
  LEDGER_ARGS=(--argjson ledger '[]')
fi

PLUGLY_REPO="$(cm_plugly_repo)"
if [ -n "${CM_CONFIG_FILE:-}" ] && [ -z "${CM_PLUGLY_REPO:-}" ] && [ -z "$(cm_cfg .worktrees.plugly_repo)" ] && [ -n "$PLUGLY_REPO" ]; then
  printf 'classify.sh: WARNING: worktrees.plugly_repo missing, using legacy repo key fallback from config; rename to worktrees.plugly_repo\n' >&2
fi

FORBIDDEN="$(jq -nc --arg s "$CM_FORBIDDEN_AGENTS" '$s | split(" ") | map(select(length > 0))')"
OWN=null
OWN_ERR=""
if [ -n "${CM_CONFIG:-}" ] && [ ! -r "$CM_CONFIG" ]; then
  OWN_ERR="CM_CONFIG=$CM_CONFIG is not readable"
  printf 'classify.sh: %s: ownership accounting skipped\n' "$OWN_ERR" >&2
elif [ -z "${CM_CONFIG_FILE:-}" ]; then
  OWN_ERR="no config.yaml found"
  printf 'classify.sh: %s: ownership accounting skipped\n' "$OWN_ERR" >&2
elif OWN="$(printf '%s' "$CM_CFG_JSON" | jq -ce --arg repo "$PLUGLY_REPO" '
        def strs: type == "array" and all(.[]; type == "string");
        def lanes: type == "object" and length > 0 and all(.[]; type == "string" and length > 0);
        {repo: $repo, self: .worktrees.self_name, neverTouch: (.worktrees.never_touch // []),
         leads: (.ownership.leads // {}), prefixes: (.ownership.prefixes // {}),
         markers: (.ownership.comment_markers // []), stopWords: (.ownership.comment_stop_words // []),
         scratchPathRegex: ((.ownership.scratch_path_regex // null) as $r
           | if $r == null then null
             elif (try ("" | test($r) | true) catch false) and ($r | contains("(?<worker>")) then $r
             else null end)}
        | select((.repo | type == "string" and length > 0) and (.self | type == "string" and length > 0)
                 and (.neverTouch | strs) and (.leads | lanes) and (.prefixes | lanes)
                 and (.markers | strs and length > 0 and all(.[]; length > 0)) and (.stopWords | strs))' 2>/dev/null)" \
   && [ -n "$OWN" ]; then
  :
else
  OWN=null
  OWN_ERR="ownership config missing or malformed in $CM_CONFIG_FILE (yq missing or the ownership block invalid: needs worktrees.plugly_repo, worktrees.self_name, ownership.leads, prefixes and comment_markers)"
  printf 'classify.sh: %s: ownership accounting skipped\n' "$OWN_ERR" >&2
fi

# Project scope for class other-project: the one Plugly repo this project owns and the names of
# other projects that share the hosts (worktrees.plugly_repo, worktrees.never_touch). Unset: null.
SCOPE="$(printf '%s' "$CM_CFG_JSON" | jq -c --arg repo "$PLUGLY_REPO" '{repo: $repo, neverTouch: ((.worktrees.never_touch // []) | map(select(type == "string" and length > 0)))}
  | select(.repo | type == "string" and length > 0)' 2>/dev/null || true)"
[ -n "$SCOPE" ] || SCOPE=null

OUT="$(jq -L "$HERE" --argjson scope "$SCOPE" --argjson stuckMin "${CM_STUCK_MIN:-45}" --argjson forbidden "$FORBIDDEN" --argjson own "$OWN" --arg ownErr "$OWN_ERR" "${LEDGER_ARGS[@]}" -f <(printf 'include "claims";\n%s\n' "$CM_JQ_STATE_DEFS"; cat "$HERE/classify.jq"))"

if [ "$MODE" = json ]; then
  printf '%s\n' "$OUT"
  exit 0
fi

# census: the report line (SKILL.md § Reporting), data not prose. One line, then each row over 0
# (worktree @ host: reason), then the apart count. Orphans print "?" when ownership is not configured.
if [ "$MODE" = census ]; then
  printf '%s\n' "$OUT" | jq -r '
    .census as $c
    | "census: orphans \($c.orphans // "?"), unknown-git \($c.unknownGit), dirty \($c.dirty) (target 0)",
      ($c.rows[] | "  \(.kind): \(.worktree) @ \(.host): \(.reason)"),
      (if $c.ownershipConfigured then empty else "  orphans: ? (ownership off: \(.ownership.error))" end),
      "other-project: \($c.otherProject) (listed apart, not counted)",
      (.supabaseStacks as $sb
       | "supabase-stacks: orphans \($sb.orphans | length) (target 0)"
         + (if $sb.complete then "" else " (CHECK INCOMPLETE: \($sb.gaps | join("; ")))" end),
         ($sb.orphans[] | "  supabase-stack: \(.projectId) @ \(.host): \(.reason)"))'
  exit 0
fi

printf '%s\n' "$OUT" | jq -r '"summary: " + (.summary | to_entries | map("\(.key)=\(.value)") | join(" "))'
# A forbidden agent on project work: always a line when the census is on, never silent.
printf '%s\n' "$OUT" | jq -r 'if .violationCheck.enabled | not then "violations: off (agents.forbidden is empty)"
  else "violations: \(.violations | length)"
    + (if .violationCheck.complete then "" else " (CHECK INCOMPLETE: \(.violationCheck.gaps | join("; ")))" end) end'
printf '%s\n' "$OUT" | jq -r '.violations[] | ["VIOLATION", .agent, .host, .worktree, (.handle // "-"), (.title // "-")] | @tsv' | {
  if command -v column >/dev/null 2>&1; then column -t -s "$(printf '\t')"; else cat; fi
}
# Running Supabase stacks with no live worktree: always a line, incomplete is never read as none.
printf '%s\n' "$OUT" | jq -r '.supabaseStacks as $sb | "supabase-stacks: \($sb.orphans | length)"
  + (if $sb.complete then "" else " (CHECK INCOMPLETE: \($sb.gaps | join("; ")))" end),
  ($sb.orphans[] | ["SUPABASE-STACK", .host, .projectId, "\(.containers) containers"] | @tsv)'
printf '%s\n' "$OUT" | jq -r '"ownership: " + (if .ownership.configured then "orphans=\(.ownership.orphans) lead-dead=\(.ownership.leadDead | length)" else "NOT CONFIGURED, ownership is off: \(.ownership.error)" end)'
printf '%s\n' "$OUT" | jq -r '
  (["host", "class", "worktree", "owner", "branch", "pr", "idle", "flags", "suggest"] | @tsv),
  (.items | sort_by(.class, .host)[]
    | [ .host, .class,
        ((.path // "-") | split("/") | last),
        (.owner // "-"),
        (.branch // "-"),
        (if .pr == null then "-" else "#\(.pr.number) \(.pr.state)" end),
        (if .idleMinutes == null then "-" else "\(.idleMinutes)m" end),
        ([.flags[]? | select(. == "ORPHAN" or . == "LEAD-DEAD")] | join(",") | if . == "" then "-" else . end),
        .suggest ] | @tsv)' | {
  if command -v column >/dev/null 2>&1; then column -t -s "$(printf '\t')"; else cat; fi
}
