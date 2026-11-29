#!/usr/bin/env bash
# agent-model-guard-hook.sh: Claude Code PreToolUse hook (matcher: Agent) that keeps Opus for code review only,
# and runs an Opus review ONCE per PR head.
#
# Why: a seven-day log scan of one fleet showed 72 percent of the Opus spend came from Opus subagents spawned by
# sessions that were themselves on Sonnet (code-reviewer rounds over and over on one PR, plus general-purpose,
# Plan and engineer subagents started with model=opus). Switching a session to Sonnet does not touch what it spawns.
#
# Rules (explicit model only; a subagent that inherits Sonnet is never touched):
#   1. An Opus subagent that is not a reviewer is denied. Reviewer types: code-reviewer, review-opus, security-agent
#      (CM_OPUS_REVIEW_TYPES, space separated, matched on the last ":" segment too). A type whose agent definition pins
#      Opus (CM_OPUS_PINNED_TYPES, default "deep-reasoner distinguished-engineer") counts as Opus with no model set.
#   2. An Opus review of a PR is allowed once per head. The key is <repo>#<pr>@<sha7>, or <repo>#<pr> when the prompt
#      names no sha. Ledger: $CM_HOME/opus-reviews.tsv (default ~/.concertmaster). A second review of the same key inside
#      its TTL (7 days with a sha, 12 hours without) is denied with a pointer to the earlier one.
#      A review prompt that names no PR is allowed and not tracked.
# Allowed: any other tool, no model or a non-Opus model, parse doubt, a missing jq, a session outside this project's
# checkouts (worktrees.path_match, or a git origin in github.org, same scope as rm-guard-hook.sh), CM_ALLOW_OPUS_AGENT=1
# (any Opus agent) and CM_ALLOW_OPUS_REVIEW_AGAIN=1 (a repeated review).
#
# Install: references/prompt-stalls.md. Exit code is always 0; the verdict is the JSON.
set -u
input="$(cat 2>/dev/null || true)"
command -v jq >/dev/null 2>&1 || exit 0
case "$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" in Agent|Task) ;; *) exit 0 ;; esac
[ "${CM_ALLOW_OPUS_AGENT:-0}" = 1 ] && exit 0
model="$(printf '%s' "$input" | jq -r '.tool_input.model // empty' 2>/dev/null | tr '[:upper:]' '[:lower:]')"
stype="$(printf '%s' "$input" | jq -r '.tool_input.subagent_type // "general-purpose"' 2>/dev/null)"
base="${stype##*:}"
pinned=0
for t in ${CM_OPUS_PINNED_TYPES:-deep-reasoner distinguished-engineer}; do [ "$t" = "$stype" ] || [ "$t" = "$base" ] && pinned=1; done
case "$model" in
  *opus*) ;;
  "") [ "$pinned" = 1 ] || exit 0 ;;
  *) exit 0 ;;   # an explicit non-Opus model wins over a definition pin
esac

# Scope: this project's checkouts only (a global hook must not change other projects).
here="$(cd "$(dirname "$0")" && pwd)"
lib=""
for c in "$here/lib.sh" "$here/../lib.sh" "$HOME/.concertmaster/bin/lib.sh"; do
  if [ -r "$c" ]; then lib="$c"; break; fi
done
[ -n "$lib" ] || exit 0
# shellcheck source=SCRIPTDIR/../lib.sh
. "$lib" 2>/dev/null || exit 0
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
in_scope=0
if [ -n "${CM_PATH_MATCH:-}" ] && [ -n "$cwd" ]; then
  shopt -s nocasematch
  [[ "$cwd/" =~ $CM_PATH_MATCH ]] && in_scope=1
  shopt -u nocasematch
fi
repo=""
if [ -n "$cwd" ] && [ -d "$cwd" ] && command -v git >/dev/null 2>&1; then
  url="$(git -C "$cwd" remote get-url origin 2>/dev/null || true)"
  [ -n "$url" ] && repo="$(basename "${url%.git}")"
  if [ "$in_scope" = 0 ] && [ -n "$url" ] && cm_org_slug "$url" >/dev/null 2>&1; then in_scope=1; fi
fi
[ "$in_scope" = 1 ] || exit 0

deny() {
  jq -n --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}

reviewer=0
for t in ${CM_OPUS_REVIEW_TYPES:-code-reviewer review-opus security-agent}; do [ "$t" = "$stype" ] || [ "$t" = "$base" ] && reviewer=1; done
if [ "$reviewer" = 0 ]; then
  deny "Opus subagents are for code review only here ('$stype' with model opus is not a review). Spawn it again with model sonnet, or leave the model out so it inherits this session. A real review uses subagent_type code-reviewer, once per PR head. Owner rule: no working session or helper runs on Opus; Opus is for the final review."
fi
[ "${CM_ALLOW_OPUS_REVIEW_AGAIN:-0}" = 1 ] && exit 0

text="$(printf '%s' "$input" | jq -r '[.tool_input.description // "", .tool_input.prompt // ""] | join(" ")' 2>/dev/null)"
pr="$(printf '%s' "$text" | grep -oiE '(pr|pull request|pull)[ /#]*#?[0-9]{2,6}' | head -1 | grep -oE '[0-9]+$')"
[ -n "$pr" ] || exit 0   # no PR named: nothing to track
sha="$(printf '%s' "$text" | grep -oE '\b[0-9a-f]{7,40}\b' | awk '/[0-9]/ && /[a-f]/ {print substr($0,1,7); exit}')"
key="${repo:-$(basename "${cwd:-unknown}")}#$pr${sha:+@$sha}"
ttl=43200; [ -n "$sha" ] && ttl=604800
ledger="${CM_HOME:-$HOME/.concertmaster}/opus-reviews.tsv"
now="$(date +%s)"
if [ -r "$ledger" ]; then
  prev="$(awk -F'\t' -v k="$key" -v n="$now" -v t="$ttl" '$2 == k && n - $1 < t {print $1; exit}' "$ledger")"
  if [ -n "$prev" ]; then
    when="$(date -d "@$prev" '+%F %T' 2>/dev/null || date -r "$prev" '+%F %T' 2>/dev/null || echo "$prev")"
    deny "An Opus review of $key already ran at $when. Reuse its verdict instead of spawning another round. Run a new Opus review only when the PR head changes (a new sha in the prompt), as the final pre-merge gate. For an earlier or draft pass use model sonnet. To repeat on purpose set CM_ALLOW_OPUS_REVIEW_AGAIN=1."
  fi
fi
mkdir -p "$(dirname "$ledger")" 2>/dev/null && printf '%s\t%s\t%s\n' "$now" "$key" "$stype" >> "$ledger" 2>/dev/null
exit 0
