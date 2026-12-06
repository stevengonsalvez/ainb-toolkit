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
#      A PR is named as owner/repo#N, name#N, #N, PR #N, PR: #N, PR-N, PRs #N, pull/N or a pull URL; an explicit form
#      beats a bare #N, then the one nearest the word review is the one reviewed. The repo in the key is the one
#      written next to the PR in the prompt, else the cwd git origin, else "?". A sha is a hex word after
#      head/sha/commit/at/@ holding a letter a-f (nearest the PR or review; one after previous/old/base/prior/since/
#      delta is ignored; a..b means b); with none, the first hex word with a digit and a letter.
#      Ledger: $CM_HOME/opus-reviews.tsv (default ~/.concertmaster): epoch, repo#pr, sha, type. The check and the
#      append run under an atomic mkdir lock (macOS has no flock; a lock whose epoch file is over 2 s old is
#      taken over), and rows older than 7 days are pruned on append.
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
# the pinned list must match the agent definitions that pin model: opus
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
  if [ -n "$model" ]; then what="'$stype' with model $model"; else what="'$stype' (its agent definition pins Opus)"; fi
  deny "Opus subagents are for code review only here ($what is not a review). Spawn it again with model sonnet, or leave the model out so it inherits this session. A real review uses subagent_type code-reviewer, once per PR head. Owner rule: no working session or helper runs on Opus; Opus is for the final review."
fi
[ "${CM_ALLOW_OPUS_REVIEW_AGAIN:-0}" = 1 ] && exit 0

# shortcut: scans the first 8 KB, raise if prompts name the PR later
text="$(printf '%s %s' "$(printf '%s' "$input" | jq -r '.tool_input.description // ""' 2>/dev/null)" "$(printf '%s' "$input" | jq -r '.tool_input.prompt // ""' 2>/dev/null)" | tr '\n' ' ' | tr '[:upper:]' '[:lower:]' | cut -c1-8192)"
# One awk pass prints "<repo or -> <pr> <sha or ->".
# PR reference: owner/repo#N, name#N, owner/repo/pull/N, pull/N, "PR #N" / "PR: #N" / "PR-N" / "PRs #N" / "PR N" /
# "pull request N" rank above a bare #N; within a rank the one nearest the word "review" wins.
# sha: a hex word (7 to 40, one letter a-f, so never a timestamp) introduced by head/sha/commit/at/@, nearest the PR
# reference or the word review, not one right after previous/old/base/prior/since/delta, and b of an a..b range;
# else the first hex word holding both a digit and a letter.
parsed="$(printf '%s' "$text" | awk '
  function ok(p) { return p <= 1 || substr(t, p - 1, 1) !~ /[a-z0-9_]/ }
  function add(p, len, rp, n, rank,   q) {
    if (n + 0 < 1 || length(n) > 6) return 0
    for (q = p; q < p + len; q++) if (q in cov) return 0
    for (q = p; q < p + len; q++) cov[q] = 1
    nc++; cs[nc] = p; ce[nc] = p + len; cr[nc] = rp; cn[nc] = n; ck[nc] = rank
    return 1
  }
  function scan(re, kind,   s, base, rst, rln, tok, p, pre, k, n, adv, w) {
    s = t; base = 0
    while (match(s, re)) {
      rst = RSTART; rln = RLENGTH; p = base + rst; tok = substr(s, rst, rln); adv = 1
      if (ok(p)) {
        if (kind == "A") { k = index(tok, "#"); w = add(p, rln, substr(tok, 1, k - 1), substr(tok, k + 1), 0) }
        else if (kind == "B") { k = index(tok, "/pull/"); w = add(p, rln, substr(tok, 1, k - 1), substr(tok, k + 6), 0) }
        else if (kind == "C") w = add(p, rln, "", substr(tok, 6), 0)
        else if (kind == "D") {
          match(tok, /[0-9]+$/); n = substr(tok, RSTART)
          pre = substr(t, (p > 80 ? p - 80 : 1), (p > 80 ? 80 : p - 1)); k = ""
          if (match(pre, /[a-z0-9_.-]+\/[a-z0-9_.-]+ +$/)) { k = substr(pre, RSTART); sub(/ +$/, "", k) }
          w = add(p, length(tok), k, n, 0)
        }
        else if (kind == "F") { k = index(tok, "#"); w = add(p, rln, substr(tok, 1, k - 1), substr(tok, k + 1), 0) }
        else w = add(p, rln, "", substr(tok, 2), 1)
        if (w) adv = rln
      }
      base += rst - 1 + adv; s = substr(s, rst + adv)
    }
  }
  function hex(h) { return h ~ /^[0-9a-f]+$/ && length(h) >= 7 && length(h) <= 40 }
  function near(p, q, r) { r = p > q ? p - q : q - p; return r }
  { t = $0 }
  END {
    if (index(t, "#")) { scan("[a-z0-9_.-]+/[a-z0-9_.-]+#[0-9]+", "A") }
    if (index(t, "pull/")) { scan("[a-z0-9_.-]+/[a-z0-9_.-]+/pull/[0-9]+", "B"); scan("pull/[0-9]+", "C") }
    if (index(t, "pr") || index(t, "pull request")) scan("(pr|prs|pull request|pull requests)[ :#-]*[0-9]+", "D")
    if (index(t, "#")) { scan("[a-z0-9_.-]+#[0-9]+", "F"); scan("#[0-9]+", "E") }
    if (nc == 0) exit
    nr = 0
    s = t; base = 0
    while ((k = index(s, "review")) > 0) { nr++; rp[nr] = base + k; base += k; s = substr(s, k + 1) }
    best = 1; bk = 9; bg = -1
    for (i = 1; i <= nc; i++) {
      g = 0
      if (nr > 0) {
        g = 1000000
        for (r = 1; r <= nr; r++) {
          d = (cs[i] >= rp[r] + 6) ? cs[i] - rp[r] - 6 : ((ce[i] <= rp[r]) ? rp[r] - ce[i] : 0)
          if (d < g) g = d
        }
      }
      if (ck[i] < bk || (ck[i] == bk && g < bg)) { bk = ck[i]; bg = g; best = i }
    }
    # tokens with start positions; "@" is the word at; a in a..b is skipped
    L = length(t); nt = 0; i = 1
    while (i <= L) {
      c = substr(t, i, 1)
      if (c ~ /[a-z0-9]/) {
        j = i; while (j < L && substr(t, j + 1, 1) ~ /[a-z0-9]/) j++
        nt++; tw[nt] = substr(t, i, j - i + 1); tp[nt] = i; rng[nt] = (substr(t, j + 1, 2) == ".." && hex(tw[nt]))
        i = j + 1
      } else { if (c == "@") { nt++; tw[nt] = "at"; tp[nt] = i; rng[nt] = 0 } i++ }
    }
    sb = ""; sg = -1; fb = ""
    for (i = 1; i <= nt; i++) {
      pw = (i > 1 ? tw[i - 1] : "")
      h = ""; hi = 0
      if (tw[i] == "head" || tw[i] == "sha" || tw[i] == "commit" || tw[i] == "at") { hi = i + 1; if (hi <= nt && rng[hi]) hi++; if (hi <= nt) h = tw[hi] }
      if (hex(h) && h ~ /[a-f]/ && pw !~ /^(previous|old|base|prior|since|delta)$/) {
        g = near(tp[hi], cs[best]); if (g > near(tp[hi], ce[best])) g = near(tp[hi], ce[best])
        for (r = 1; r <= nr; r++) { d = near(tp[hi], rp[r]); if (d < g) g = d }
        if (sg < 0 || g < sg) { sg = g; sb = substr(h, 1, 7) }
      }
      if (fb == "" && !rng[i] && hex(tw[i]) && tw[i] ~ /[0-9]/ && tw[i] ~ /[a-f]/ && pw !~ /^(previous|old|base|prior|since|delta)$/) fb = substr(tw[i], 1, 7)
    }
    if (sb == "") sb = fb
    print (cr[best] == "" ? "-" : cr[best]), cn[best], (sb == "" ? "-" : sb)
  }')"
[ -n "$parsed" ] || exit 0   # no PR named: nothing to track
read -r prrepo pr sha <<<"$parsed"
[ "$prrepo" = "-" ] && prrepo=""
[ "$sha" = "-" ] && sha=""
key="$(printf '%s' "${prrepo:-${repo:-?}}" | tr '[:upper:]' '[:lower:]')#$pr"
ledger="${CM_HOME:-$HOME/.concertmaster}/opus-reviews.tsv"
mkdir -p "$(dirname "$ledger")" 2>/dev/null || exit 0
lock="$ledger.lock.d"
token="$(date +%s).$$"
i=0
until mkdir "$lock" 2>/dev/null; do
  # a lock whose epoch is over 2 s old (the hook body takes milliseconds) or that never got one is a crashed hook: move
  # it aside atomically, and put it back if the epoch we move is not the stale one we read (a waiter re-took it).
  # shortcut: the takeover race is narrowed, not eliminated; worst case is one duplicate allow, raise if that matters
  held="$(cat "$lock/epoch" 2>/dev/null)"; he="${held%%.*}"
  case "$he" in *[!0-9]*) he="" ;; esac
  if { [ -n "$he" ] && [ $(( $(date +%s) - he )) -gt 2 ]; } || { [ -z "$he" ] && [ "$i" -ge 10 ]; }; then
    dead="$lock.dead.$$"
    if mv "$lock" "$dead" 2>/dev/null; then
      if [ "$(cat "$dead/epoch" 2>/dev/null)" = "$held" ]; then rm -rf "$dead"; elif [ -e "$lock" ]; then rm -rf "$dead"; else mv "$dead" "$lock"; fi
    fi
    i=$((i + 1)); [ "$i" -ge 40 ] && exit 0
    continue
  fi
  i=$((i + 1)); [ "$i" -ge 40 ] && exit 0   # could not lock in 4 s: do not block the spawn
  sleep 0.1
done
printf '%s' "$token" 2>/dev/null > "$lock/epoch"
trap '[ "$(cat "$lock/epoch" 2>/dev/null)" = "$token" ] && rm -rf "$lock"' EXIT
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
# test only: widen the check-to-append window so a missing lock shows up as a duplicate allow
[ "${CM_TEST:-0}" = 1 ] && sleep "${CM_TEST_LOCK_HOLD:-0}"
printf '%s\t%s\t%s\t%s\n' "$now" "$key" "$sha" "$stype" >> "$ledger" 2>/dev/null
exit 0
