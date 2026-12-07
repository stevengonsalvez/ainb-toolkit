#!/usr/bin/env bash
# comment-fold.sh: tick step 3: copy each live worktree comment into the ledger and count the tick.
#
#   scripts/comment-fold.sh [discover.json]     # default: $CM_HOME/last-discover.json
#
# For every ledger worker whose host|path is in the discover document: lastComment = the whole comment
# (every line: ledger.md keeps it, readers pick the line they need), updatedAt = now, and a `spawning` worker becomes `running` only when its comment's first line starts
# `cm:running` or discovery shows a live-state agent in it (a bare worktree row is not a running worker). Workers not
# in the document keep every field. Always bumps tick.count and tick.lastAt. The write goes through cm_ledger_write only.
# Exit 0 written; 1 unreadable discover document or a refused write; 3 foreign ledger.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
case "${1:-}" in -h|--help) sed -n '2,10p' "$0"; exit 0 ;; esac
command -v jq >/dev/null 2>&1 || { cm_warn "missing dependency: jq"; exit 1; }
SRC="${1:-$CM_HOME/last-discover.json}"
# One entry per worktree, the whole comment, passed as a file: a map in argv is capped
# near 128 KB by the kernel. A git-only discovery row (source `git`) has a synthetic empty comment: it is skipped, so a
# worker seen only through git keeps its last real comment (a missing row is not an observed clear). live: an agent in a live state (live-states.jq, shared with classify.jq; a `done` agent
# stays in discovery and is not live).
MAP="$(mktemp "$CM_HOME/fold.XXXXXX")" || { cm_warn "comment-fold: cannot create a temp file in $CM_HOME"; exit 1; }
trap 'rm -f -- "$MAP"' EXIT
jq -c -L "$HERE" 'include "live-states"; [.worktrees[] | select(.source != "git") | {key: ((.host // .environment) + "|" + .path),
        value: {c: (.comment // ""), live: ((.agents // []) | live_agents | length > 0)}}] | from_entries' "$SRC" > "$MAP" 2>/dev/null \
  || { cm_warn "comment-fold: $SRC is missing or has no worktrees[]: nothing written"; exit 1; }
# shellcheck disable=SC2016  # jq program
CM_LEDGER_SHRINK_OK=1 cm_ledger_write '.workers |= with_entries(($c[0][.value.host + "|" + .value.path]) as $m
    | if $m then .value.lastComment = $m.c | .value.updatedAt = $now
                  | (if .value.state == "spawning" and ($m.live or ($m.c | (split("\n")[0] // "") | startswith("cm:running"))) then .value.state = "running" else . end)
      else . end)
  | .tick.count += 1 | .tick.lastAt = $now' --slurpfile c "$MAP" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
