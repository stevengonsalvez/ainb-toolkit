#!/usr/bin/env bash
# cm-post.sh: the one way the concertmaster posts on a pull request or issue. One helper, so the same checks run every time:
# a banned-character check BEFORE anything is posted, the concertmaster's own prefix on every comment (the watcher,
# scripts/comment-watch.sh, skips it), an optional pointer to a lane terminal, and one audit line in the post log. `edit` rewrites the concertmaster's OWN newest
# comment instead of adding one.
#
#   scripts/cm-post.sh comment <repo> <number> [--no-prefix] [--send <terminal-handle> [--host <name>]] <text | ->
#   scripts/cm-post.sh ready   <repo> <number> --step <step> [--send <terminal-handle> [--host <name>]] <text | ->
#   scripts/cm-post.sh edit    <repo> <number> [--no-prefix] <text | ->
#
# `ready` is a comment that calls a pull request ready. It is refused unless scripts/ready-gate.sh --check <step> finds a
# fresh, clean receipt (a clean pre-flight and a clean staging versus production parity diff): exit 2, nothing posted.
#
# `edit` finds the newest comment on that issue or pull request whose author login is post.own_login (case ignored) AND whose
# body starts with post.own_prefix, and PATCHes its body. No post.own_login configured (env CM_OWN_LOGIN wins), or no such comment:
# exit 2, nothing written. `--send` is not accepted with edit (exit 2): an edit sends no pointer.
#
# "-" reads the text from stdin. The text is posted as `<post.own_prefix><text>`. A lane posting its own line (the
# in-session review line, references/lanes.md) passes --no-prefix: the line is posted exactly as given, and every other check
# still runs. The concertmaster never passes it, so its posts always carry the prefix the watcher looks for.
#
# Order, and what stops it:
#   0. ready only: a fresh clean receipt for --step, for THIS repo, number and the pull request's current head (read from gh, not
#      supplied), else exit 2
#   1. the repo is one of this project's (github.only_repos, exclude globs): else exit 2
#   2. banned characters (post.banned_chars; default: the em-dash): any one in the text: exit 2, nothing posted, nothing sent.
#      A ban list that is not a list of text (a malformed value) refuses the post; it never switches the check off
#   2b. a go line (go_line.pattern) on the approval thread (go_line.thread): exit 2, nothing posted
#   3. a credential-shaped text: exit 3, nothing posted
#   4. the audit file (posts.log) must not be a symlink: else exit 1, nothing posted
#   4b. edit only: post.own_login must be set, else exit 2, nothing written
#   5. gh posts the comment (issues/<number>/comments, which also takes a pull request number). The body goes to gh from a
#      private temp file (`-F body=@file`), never on the command line, so it is not in the process list; a failure: exit 1.
#      edit: gh first reads the comment list (`--paginate`; a reply that is not a list: exit 1), the newest own comment is taken (none:
#      exit 2, nothing written), then gh PATCHes issues/comments/<id> with the body from the same kind of private file
#   6. one line is appended to $CM_HOME/posts.log for EVERY successful post: `<UTC> <comment|ready|edit> <repo>#<n> id=<comment id>
#      sent=<handle|none|failed|refused>` (an edit logs the id it edited and sent=none); a failed append exits 1 with the post kept
#   7. with --send, one FIXED-FORMAT pointer goes to the lane terminal through the fleet CLI:
#      `post <repo>#<n> comment <id>`. It is built only from the validated repo name, the number and the numeric
#      comment id: never the comment text, never any free text, and never the prefix (configurable text). If gh gave no numeric
#      comment id nothing is sent at all and the exit is 1 with or without --send (`id=unknown` in the audit line, `sent=refused` with --send):
#      the post stays, the pointer would have nothing to point at A terminal that sits at a shell prompt therefore has
#      nothing to execute. The lane reads the comment itself. A failed send keeps the post and exits 1
#
# Config: post.own_prefix (default "[cm] "), post.own_login (edit only), post.banned_chars (a list of text; [] turns the check off; env CM_POST_BANNED,
# one character per line, wins). Env CM_GH_TIMEOUT (a positive whole number of seconds, default 60, per gh call).
# Exit: 0 posted; 1 gh, the send or the audit line failed, or the audit file is a symlink; 2 usage, a refused repo, a
# banned character, a malformed ban list, a go line, --send with edit, or an edit with no post.own_login or no own comment; 3 credential-shaped text.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'cm-post: %s\n' "$1" >&2; exit "${2:-1}"; }
case "${1:-}" in -h|--help) sed -n '2,52p' "$0"; exit 0 ;; esac
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 1
kind="${1:-}"
case "$kind" in comment|ready|edit) ;; *) die "usage: cm-post.sh comment|ready|edit <repo> <number> [--step <step>] [--no-prefix] [--send <handle> [--host <name>]] <text | ->" 2 ;; esac
shift
[ $# -ge 3 ] || die "usage: cm-post.sh comment <repo> <number> [--send <handle> [--host <name>]] <text | ->" 2
repo="$1"; num="$2"; shift 2
handle=""; host="local"; text=""; have_text=0; noprefix=0; step=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-prefix) noprefix=1; shift ;;
    --send) [ $# -ge 2 ] || die "usage: --send needs a terminal handle" 2; handle="$2"; shift 2 ;;
    --host) [ $# -ge 2 ] || die "usage: --host needs a name" 2; host="$2"; shift 2 ;;
    --step) [ $# -ge 2 ] || die "usage: --step needs a name" 2; step="$2"; shift 2 ;;
    *) [ "$have_text" = 0 ] || die "usage: one text only (quote it)" 2; text="$1"; have_text=1; shift ;;
  esac
done
[ "$have_text" = 1 ] || die "usage: no text given" 2
[ "$kind" != edit ] || [ -z "$handle" ] || die "usage: an edit sends no pointer, so --send is not accepted with edit" 2
[ "$text" != "-" ] || text="$(cat)"
[ -n "$text" ] || die "usage: the text is empty" 2
[[ $repo =~ ^[A-Za-z0-9._-]+$ ]] || die "usage: bad repo name" 2
[[ $num =~ ^[1-9][0-9]*$ ]] || die "usage: the number is a whole number" 2
[ -z "$handle" ] || [[ $handle =~ ^[A-Za-z0-9._:-]+$ ]] || die "usage: bad terminal handle" 2
TMO="${CM_GH_TIMEOUT:-60}"; [[ $TMO =~ ^[1-9][0-9]*$ ]] || die "CM_GH_TIMEOUT must be a positive whole number of seconds, got '$TMO'" 2
if [ "$kind" = ready ]; then
  [ -n "$step" ] || die "usage: ready needs --step <step>" 2
  verdict="$("$HERE/ready-gate.sh" --check "$step" --repo "$repo" --pr "$num" 2>&1)" || die "refused: no ready call. $verdict" 2
else
  [ -z "$step" ] || die "usage: --step is only for ready" 2
fi
[ -n "$CM_ORG" ] || die "github.org is not set: nothing posted" 2
if cm_repo_excluded "$repo"; then die "refused: $repo is not one of this project's repos" 2; fi

# 2. banned characters, before any call
prefix="$(cm_cfg .post.own_prefix '[cm] ')"; own_prefix="$prefix"
[ "$noprefix" = 0 ] || prefix=""
body="$prefix$text"
bans=()
if [ -n "${CM_POST_BANNED+x}" ]; then
  while IFS= read -r c; do [ -z "$c" ] || bans+=("$c"); done <<BANS
$CM_POST_BANNED
BANS
else
  # read the raw key: cm_cfg_json treats false and null as unset, which would switch the check back to the default silently
  cfgbans="$(printf '%s' "$CM_CFG_JSON" | jq -c 'if ((.post | type) == "object") and (.post | has("banned_chars")) then {set: .post.banned_chars} else {unset: true} end' 2>/dev/null)" \
    || die "refused: the config could not be read, so the character check cannot run (nothing posted)" 2
  if [ "$cfgbans" = '{"unset":true}' ]; then bans=($'\xe2\x80\x94')
  else
    printf '%s' "$cfgbans" | jq -e '.set | type == "array" and all(.[]; type == "string")' >/dev/null 2>&1 \
      || die "refused: post.banned_chars is present but is not a list of text (a boolean, number, map or empty value), so the character check cannot run; fix the config (nothing posted)" 2
    while IFS= read -r c; do [ -z "$c" ] || bans+=("$c"); done < <(printf '%s' "$cfgbans" | jq -r '.set[]')
  fi
fi
for c in ${bans[@]+"${bans[@]}"}; do
  case "$body" in *"$c"*) die "refused: the text holds the banned character '$c' (post.banned_chars); nothing was posted or sent" 2 ;; esac
done
# 2b. the go line is the owner's act: never typed on the approval thread (go_line.thread, go_line.pattern)
gthread="${CM_GO_LINE_THREAD:-$(cm_cfg .go_line.thread)}"; gpattern="${CM_GO_LINE_PATTERN:-$(cm_cfg .go_line.pattern)}"   # :- so an EMPTY override falls back to the config instead of switching the check off
if [ -n "$gthread" ] && [ -n "$gpattern" ] && { [ "$gthread" = "$repo#$num" ] || [ "$gthread" = "$num" ]; }; then
  gtext="$(printf '%s' "$text" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  if printf '%s' "$gtext" | grep -Eiq -- "$gpattern" 2>/dev/null; then
    die "refused: that text is a go line on the approval thread $gthread. The owner types it; no agent does (go_line.pattern)" 2
  fi
fi
# 3. credentials
if printf '%s' "$body" | cm_text_looks_secret; then die "refused: the text looks like it holds a credential; nothing was posted" 3; fi
# 4. the audit file is never a symlink
AUDIT="$CM_HOME/posts.log"
[ ! -L "$AUDIT" ] || die "refused: $AUDIT is a symlink; nothing was posted" 1
# 4b. edit: the own login proves which comment is ours (the same rule as scripts/comment-watch.sh)
own=""
if [ "$kind" = edit ]; then
  own="$(printf '%s' "${CM_OWN_LOGIN-$(cm_cfg .post.own_login)}" | tr '[:upper:]' '[:lower:]')"
  [ -n "$own" ] || die "refused: post.own_login is not set (env CM_OWN_LOGIN), so no comment can be proven to be yours; nothing was edited" 2
  [[ $own =~ ^[a-z0-9][a-z0-9-]*(\[bot\])?$ ]] || die "refused: post.own_login '$own' is not a GitHub login; nothing was edited" 2
fi

# 5. post, the body from a private file
command -v gh >/dev/null 2>&1 || die "gh not found" 1
tmpd="$(mktemp -d "${TMPDIR:-/tmp}/cm-post.XXXXXX")" || die "cannot create a temp dir" 1
trap 'rm -rf -- "${tmpd:?}"' EXIT
( umask 077; printf '%s' "$body" > "$tmpd/body" ) || die "cannot write the body file" 1
if [ "$kind" = edit ]; then
  raw="$(cm_timeout "$TMO" gh api --paginate "repos/$CM_ORG/$repo/issues/$num/comments?per_page=100" 2>"$tmpd/err")" \
    || die "gh could not read the comments of $CM_ORG/$repo#$num (nothing edited or logged): $(head -c 200 "$tmpd/err" | tr '\n' ' ')" 1
  list="$(printf '%s' "$raw" | jq -sc 'if length > 0 and all(.[]; type == "array") then add // [] else error("not a comment list") end' 2>/dev/null)" \
    || die "the reply of gh for $CM_ORG/$repo#$num was not a comment list (nothing edited or logged)" 1
  eid="$(printf '%s' "$list" | jq -r --arg p "$own_prefix" --arg own "$own" '[.[] | select(type == "object" and (.id | type) == "number"
      and (((.user.login // "") | ascii_downcase) == $own) and ((.body // "" | sub("^\\s+"; "")) | startswith($p)))] | sort_by(.id) | last | .id // empty' 2>/dev/null)"
  [[ $eid =~ ^[0-9]+$ ]] || die "refused: no comment of yours with the prefix '$own_prefix' by $own on $repo#$num; nothing was edited" 2
  cm_timeout "$TMO" gh api -X PATCH "repos/$CM_ORG/$repo/issues/comments/$eid" -F "body=@$tmpd/body" >/dev/null 2>"$tmpd/err" \
    || die "gh edit of comment $eid on $CM_ORG/$repo#$num failed (nothing logged): $(head -c 200 "$tmpd/err" | tr '\n' ' ')" 1
  cid="$eid"
else
  resp="$(cm_timeout "$TMO" gh api -X POST "repos/$CM_ORG/$repo/issues/$num/comments" -F "body=@$tmpd/body" 2>"$tmpd/err")" \
    || die "gh post to $CM_ORG/$repo#$num failed (nothing sent or logged): $(head -c 200 "$tmpd/err" | tr '\n' ' ')" 1
  cid="$(printf '%s' "$resp" | jq -r '.id // empty' 2>/dev/null)"
  [[ $cid =~ ^[0-9]+$ ]] || cid=unknown
fi

# 7. send a fixed-format pointer, never the text (a failure here still leaves the audit line to be written)
sent=none; rc=0
if [ "$cid" = unknown ]; then
  # the comment was posted but gh gave no usable id: the post stays, the exit is non-zero with or without --send (the caller cannot
  # trust the record), and with --send there is nothing valid to point at, so nothing is typed into the terminal
  rc=1; [ -z "$handle" ] || sent=refused
  cm_warn "cm-post: posted, but the comment id could not be read${handle:+, so no pointer was sent to $handle}"
elif [ -n "$handle" ]; then
  sent=failed; rc=1
  PLUGLY="$(cm_cli)" || PLUGLY=""
  if [ -n "$PLUGLY" ] && cm_cli_host_into hostargs "$host"; then
    pointer="post $repo#$num comment $cid"   # no prefix: it is configurable text, and a prefix such as [cm] is a shell glob at a prompt
    if cm_timeout 60 "$PLUGLY" terminal send --terminal "$handle" --text "$pointer" --enter ${hostargs[@]+"${hostargs[@]}"} --json </dev/null >/dev/null 2>&1; then
      sent="$handle"; rc=0
    fi
  fi
  [ "$rc" = 0 ] || cm_warn "cm-post: posted, but the pointer was not sent to $handle"
fi

# 6. the audit line, for every successful post
mkdir -p "$CM_HOME" 2>/dev/null
if [ -L "$AUDIT" ] || ! printf '%s %s %s#%s id=%s sent=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$kind" "$repo" "$num" "$cid" "$sent" >> "$AUDIT" 2>/dev/null; then
  cm_warn "cm-post: posted on $repo#$num (comment $cid) but the audit line could not be written to $AUDIT"
  exit 1
fi
if [ "$kind" = edit ]; then printf 'cm-post: edited comment %s on %s#%s\n' "$cid" "$repo" "$num"; else printf 'cm-post: posted on %s#%s (comment %s)\n' "$repo" "$num" "$cid"; fi
exit "$rc"
