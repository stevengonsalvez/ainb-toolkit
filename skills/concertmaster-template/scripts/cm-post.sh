#!/usr/bin/env bash
# cm-post.sh: the one way the concertmaster posts on a pull request or issue. One helper, so the same checks run every time:
# a banned-character check BEFORE anything is posted, the concertmaster's own prefix on every comment (the watcher,
# scripts/comment-watch.sh, skips it), an optional note to a lane terminal, and one state line in the post log.
#
#   scripts/cm-post.sh comment <repo> <number> [--send <terminal-handle> [--host <name>]] <text | ->
#
# "-" reads the text from stdin. The text is posted as `<post.own_prefix><text>`.
#
# Order, and what stops it:
#   1. the repo is one of this project's (github.only_repos, exclude globs): else exit 2
#   2. banned characters (post.banned_chars; default: the em-dash): any one in the text: exit 2, nothing posted, nothing sent
#   3. a credential-shaped text: exit 3, nothing posted
#   4. gh posts the comment (issues/<number>/comments, which also takes a pull request number); a failure: exit 1
#   5. with --send, one line goes to the lane terminal through the fleet CLI: `<prefix><repo>#<n> posted: <first line, cut>`
#   6. one line is appended to $CM_HOME/posts.log: `<UTC> comment <repo>#<n> id=<comment id> sent=<handle|none|failed>`
# A failed send after a good post exits 1 with the post kept and the state line saying sent=failed.
#
# Config: post.own_prefix (default "[cm] "), post.banned_chars (a list; [] turns the check off; env CM_POST_BANNED, a
# newline-separated list of characters, wins). Env CM_GH_TIMEOUT (default 60 s per gh call).
# Exit: 0 posted; 1 gh or the send failed; 2 usage or a refused repo or character; 3 credential-shaped text.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'cm-post: %s\n' "$1" >&2; exit "${2:-1}"; }
case "${1:-}" in -h|--help) sed -n '2,24p' "$0"; exit 0 ;; esac
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 1
[ "${1:-}" = comment ] || die "usage: cm-post.sh comment <repo> <number> [--send <handle> [--host <name>]] <text | ->" 2
shift
[ $# -ge 3 ] || die "usage: cm-post.sh comment <repo> <number> [--send <handle> [--host <name>]] <text | ->" 2
repo="$1"; num="$2"; shift 2
handle=""; host="local"; text=""; have_text=0
while [ $# -gt 0 ]; do
  case "$1" in
    --send) [ $# -ge 2 ] || die "usage: --send needs a terminal handle" 2; handle="$2"; shift 2 ;;
    --host) [ $# -ge 2 ] || die "usage: --host needs a name" 2; host="$2"; shift 2 ;;
    *) [ "$have_text" = 0 ] || die "usage: one text only (quote it)" 2; text="$1"; have_text=1; shift ;;
  esac
done
[ "$have_text" = 1 ] || die "usage: no text given" 2
[ "$text" != "-" ] || text="$(cat)"
[ -n "$text" ] || die "usage: the text is empty" 2
[[ $repo =~ ^[A-Za-z0-9._-]+$ ]] || die "usage: bad repo name" 2
[[ $num =~ ^[1-9][0-9]*$ ]] || die "usage: the number is a whole number" 2
[ -z "$handle" ] || [[ $handle =~ ^[A-Za-z0-9._:-]+$ ]] || die "usage: bad terminal handle" 2
[ -n "$CM_ORG" ] || die "github.org is not set: nothing posted" 2
if cm_repo_excluded "$repo"; then die "refused: $repo is not one of this project's repos" 2; fi

# 2. banned characters, before any call
prefix="$(cm_cfg .post.own_prefix '[cm] ')"
body="$prefix$text"
bans=()
if [ -n "${CM_POST_BANNED+x}" ]; then
  while IFS= read -r c; do [ -z "$c" ] || bans+=("$c"); done <<BANS
$CM_POST_BANNED
BANS
else
  cfgbans="$(cm_cfg_json .post.banned_chars null)"
  if [ "$cfgbans" = null ]; then bans=($'\xe2\x80\x94')
  else while IFS= read -r c; do [ -z "$c" ] || bans+=("$c"); done < <(printf '%s' "$cfgbans" | jq -r '.[]? | strings')
  fi
fi
for c in ${bans[@]+"${bans[@]}"}; do
  case "$body" in *"$c"*) die "refused: the text holds the banned character '$c' (post.banned_chars); nothing was posted or sent" 2 ;; esac
done
# 3. credentials
if printf '%s' "$body" | cm_text_looks_secret; then die "refused: the text looks like it holds a credential; nothing was posted" 3; fi

# 4. post
command -v gh >/dev/null 2>&1 || die "gh not found" 1
err="$(mktemp "${TMPDIR:-/tmp}/cm-post.XXXXXX")" || die "cannot create a temp file" 1
trap 'rm -f -- "${err:?}"' EXIT
resp="$(cm_timeout "${CM_GH_TIMEOUT:-60}" gh api -X POST "repos/$CM_ORG/$repo/issues/$num/comments" -f body="$body" 2>"$err")" \
  || die "gh post to $CM_ORG/$repo#$num failed (nothing sent or logged): $(head -c 200 "$err" | tr '\n' ' ')" 1
cid="$(printf '%s' "$resp" | jq -r '.id // empty' 2>/dev/null)"; [ -n "$cid" ] || cid=unknown

# 5. send
sent=none; rc=0
if [ -n "$handle" ]; then
  first="$(printf '%s' "$text" | head -n 1 | tr -d '[:cntrl:]' | cut -c1-200)"
  PLUGLY="$(cm_cli)" || die "posted, but the configured CLI is unknown: not sent" 1
  cm_cli_host_into hostargs "$host" || die "posted, but the host '$host' is not usable: not sent" 1
  if cm_timeout 60 "$PLUGLY" terminal send --terminal "$handle" --text "$prefix$repo#$num posted: $first" --enter ${hostargs[@]+"${hostargs[@]}"} --json </dev/null >/dev/null 2>&1; then
    sent="$handle"
  else
    sent=failed; rc=1; cm_warn "cm-post: posted, but the terminal send to $handle failed"
  fi
fi

# 6. one state line
mkdir -p "$CM_HOME" 2>/dev/null
printf '%s comment %s#%s id=%s sent=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$repo" "$num" "$cid" "$sent" >> "$CM_HOME/posts.log" 2>/dev/null \
  || cm_warn "cm-post: could not append to $CM_HOME/posts.log"
printf 'cm-post: posted on %s#%s (comment %s)\n' "$repo" "$num" "$cid"
exit "$rc"
