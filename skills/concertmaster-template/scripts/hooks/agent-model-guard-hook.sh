#!/usr/bin/env bash
# agent-model-guard-hook.sh: Claude Code PreToolUse hook (matcher: Agent|Task) that keeps Opus for code review only,
# and runs an Opus review ONCE per PR head.
#
# Why: a seven-day log scan of one fleet showed 72 percent of the Opus spend came from Opus subagents spawned by
# sessions that were themselves on Sonnet (code-reviewer rounds over and over on one PR, plus general-purpose,
# Plan and engineer subagents started with model=opus). Switching a session to Sonnet does not touch what it spawns.
#
# Rules:
#   1. An Opus subagent that is not a reviewer is denied. Reviewer types: code-reviewer, review-opus, security-agent
#      (CM_OPUS_REVIEW_TYPES, space separated, matched on the last ":" segment too). A type whose agent definition pins
#      Opus (CM_OPUS_PINNED_TYPES, default "deep-reasoner distinguished-engineer") counts as Opus with no model set.
#   2. A review that is, or may be, Opus (model opus, or a reviewer type with no model, because its definition may pin
#      Opus) of a PR is allowed once per head. The head is the sha in the prompt. Two reviews of one PR conflict when
#      either names no sha or both name the same sha, inside the TTL (7 days with a sha, 12 hours without); only two
#      different shas are allowed together. A repeat is denied with a pointer to the earlier one. A prompt that names
#      no PR is allowed and not tracked. A reviewer with an explicit non-Opus model is never tracked.
#      Ledger: $CM_HOME/opus-reviews.tsv (default ~/.concertmaster): epoch, repo#pr, sha, type. The check and the
#      append run under an atomic mkdir lock (macOS has no flock), and rows older than 7 days are pruned on append.
#      A review is recorded when it is allowed, before it runs: if it never runs, set CM_ALLOW_OPUS_REVIEW_AGAIN=1.
# Allowed: any other tool, a non-Opus model, parse doubt, a missing jq, a session outside this project's checkouts
# (worktrees.path_match, or a git origin in github.org, same scope as rm-guard-hook.sh), CM_ALLOW_OPUS_AGENT=1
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
in_list() { local t; for t in $1; do if [ "$t" = "$stype" ] || [ "$t" = "$base" ]; then return 0; fi; done; return 1; }
reviewer=0; in_list "${CM_OPUS_REVIEW_TYPES:-code-reviewer review-opus security-agent}" && reviewer=1
pinned=0; in_list "${CM_OPUS_PINNED_TYPES:-deep-reasoner distinguished-engineer}" && pinned=1
case "$model" in
  *opus*) ;;
  "") [ "$pinned" = 1 ] || [ "$reviewer" = 1 ] || exit 0 ;;   # no model: only a pinned type or a reviewer may be Opus
  *) exit 0 ;;                                                   # an explicit non-Opus model wins over a definition pin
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
  # owner/repo from https://host/owner/repo(.git) or git@host:owner/repo(.git)
  [ -n "$url" ] && repo="$(printf '%s' "${url%.git}" | sed -E 's#^.*[:/]([^/:]+/[^/:]+)$#\1#')"
  if [ "$in_scope" = 0 ] && [ -n "$url" ] && cm_org_slug "$url" >/dev/null 2>&1; then in_scope=1; fi
fi
[ "$in_scope" = 1 ] || exit 0

deny() {
  jq -n --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}

if [ "$reviewer" = 0 ]; then
  deny "Opus subagents are for code review only here ('$stype' with model opus is not a review). Spawn it again with model sonnet, or leave the model out so it inherits this session. A real review uses subagent_type code-reviewer, once per PR head. Owner rule: no working session or helper runs on Opus; Opus is for the final review."
fi
[ "${CM_ALLOW_OPUS_REVIEW_AGAIN:-0}" = 1 ] && exit 0

text="$(printf '%s' "$input" | jq -r '[.tool_input.description // "", .tool_input.prompt // ""] | join(" ")' 2>/dev/null)"
# PR number: "PR #60" / "pull request #60" first, then "pull/60", then a loose "PR 60"; one digit is enough
pr="$(printf '%s' "$text" | grep -oiE '\b(pr|pull request) *#[0-9]{1,6}\b' | head -1 | grep -oE '[0-9]+$')"
[ -n "$pr" ] || pr="$(printf '%s' "$text" | grep -oiE '\bpull/[0-9]{1,6}\b' | head -1 | grep -oE '[0-9]+$')"
[ -n "$pr" ] || pr="$(printf '%s' "$text" | grep -oiE '\b(pr|pull request) +[0-9]{1,6}\b' | head -1 | grep -oE '[0-9]+$')"
[ -n "$pr" ] || exit 0   # no PR named: nothing to track
# head sha: one introduced by head/sha/commit/at/@ first, else the first hex word (7 to 40) holding a digit and a letter
sha="$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]' | grep -oE '(head|sha|commit|at|@)[ :=@]*[0-9a-f]{7,40}\b' | head -1 | grep -oE '[0-9a-f]{7,40}$' | cut -c1-7)"
[ -n "$sha" ] || sha="$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]' | grep -oE '\b[0-9a-f]{7,40}\b' | awk '/[0-9]/ && /[a-f]/ {print substr($0,1,7); exit}')"
key="${repo:-?}#$pr"
ledger="${CM_HOME:-$HOME/.concertmaster}/opus-reviews.tsv"
mkdir -p "$(dirname "$ledger")" 2>/dev/null || exit 0
lock="$ledger.lock.d"
i=0
until mkdir "$lock" 2>/dev/null; do
  # a lock older than 10 s is a crashed hook: take it over
  if [ -d "$lock" ] && [ -n "$(find "$lock" -maxdepth 0 -mmin +0.17 2>/dev/null)" ]; then rmdir "$lock" 2>/dev/null; continue; fi
  i=$((i + 1)); [ "$i" -ge 30 ] && exit 0   # could not lock in 3 s: do not block the spawn
  sleep 0.1
done
trap 'rmdir "$lock" 2>/dev/null' EXIT
now="$(date +%s)"
if [ -r "$ledger" ]; then
  prev="$(awk -F'\t' -v k="$key" -v s="$sha" -v n="$now" '
    $2 == k { ttl = ($3 == "" ? 43200 : 604800)
              if (n - $1 < ttl && ($3 == "" || s == "" || $3 == s)) { print $1; exit } }' "$ledger")"
  if [ -n "$prev" ]; then
    when="$(date -d "@$prev" '+%F %T' 2>/dev/null || date -r "$prev" '+%F %T' 2>/dev/null || echo "$prev")"
    deny "An Opus review of $key${sha:+ at $sha} already ran at $when. Reuse its verdict instead of spawning another round. Run a new Opus review only when the PR head changes (a new sha in the prompt), as the final pre-merge gate. For an earlier or draft pass use model sonnet. If that review never actually ran, or to repeat on purpose, set CM_ALLOW_OPUS_REVIEW_AGAIN=1."
  fi
  # drop rows past the longest TTL (7 days) so the ledger does not grow without bound
  awk -F'\t' -v n="$now" 'n - $1 < 604800' "$ledger" > "$ledger.tmp" 2>/dev/null && mv "$ledger.tmp" "$ledger" 2>/dev/null
fi
printf '%s\t%s\t%s\t%s\n' "$now" "$key" "$sha" "$stype" >> "$ledger" 2>/dev/null
exit 0
