#!/usr/bin/env bash
# cm-post.sh: the one way the concertmaster posts on a pull request or issue. One helper, so the same checks run every time:
# a banned-character check BEFORE anything is posted, the concertmaster's own prefix on every comment (the watcher,
# scripts/comment-watch.sh, skips it), an optional pointer to a lane terminal, and one audit line in the post log.
#
#   scripts/cm-post.sh comment <repo> <number> [--no-prefix] [--send <terminal-handle> [--host <name>]] <text | ->
#   scripts/cm-post.sh ready   <repo> <number> --step <step> [--send <terminal-handle> [--host <name>]] <text | ->
#
# `ready` is a comment that calls a pull request ready. It is refused unless scripts/ready-gate.sh --check <step> finds a
# fresh, clean receipt (a clean pre-flight and a clean staging versus production parity diff): exit 2, nothing posted.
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
#   5. gh posts the comment (issues/<number>/comments, which also takes a pull request number). The body goes to gh from a
#      private temp file (`-F body=@file`), never on the command line, so it is not in the process list; a failure: exit 1
#   6. one line is appended to $CM_HOME/posts.log for EVERY successful post: `<UTC> <comment|ready> <repo>#<n> id=<comment id>
#      sent=<handle|none|failed|refused>`; a failed append exits 1 with the post kept
#   7. with --send, one FIXED-FORMAT pointer goes to the lane terminal through the fleet CLI:
#      `post <repo>#<n> comment <id>`. It is built only from the validated repo name, the number and the numeric
#      comment id: never the comment text, never any free text, and never the prefix (configurable text). If gh gave no numeric
#      comment id nothing is sent at all and the exit is 1 with or without --send (`id=unknown` in the audit line, `sent=refused` with --send):
#      the post stays, the pointer would have nothing to point at A terminal that sits at a shell prompt therefore has
#      nothing to execute. The lane reads the comment itself. A failed send keeps the post and exits 1
#   7b. menu-safe: right before the send the pane is read (`terminal read --screen --json`, on the same host as the send). The send is
#      REFUSED, and nothing is typed, when the bottom 12 non-empty lines match CM_MENU_RE (lib.sh, case ignored: a question menu
#      is open and a typed pointer would answer it) or the pane cannot be read (the read failed or the screen is empty): the
#      comment stays posted, the audit line says sent=refused, a warning names the reason, the exit is 1 (hard rule 3)
#
# Config: post.own_prefix (default "[cm] "), post.banned_chars (a list of text; [] turns the check off; env CM_POST_BANNED,
# one character per line, wins). Env CM_GH_TIMEOUT (a positive whole number of seconds, default 60, per gh call).
# Exit: 0 posted; 1 gh, the send (also a send refused for a menu or an unreadable pane) or the audit line failed, or the audit file is a symlink; 2 usage, a refused repo, a
# banned character or a malformed ban list; 3 credential-shaped text.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'cm-post: %s\n' "$1" >&2; exit "${2:-1}"; }
case "${1:-}" in -h|--help) sed -n '2,43p' "$0"; exit 0 ;; esac
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 1
kind="${1:-}"
case "$kind" in comment|ready) ;; *) die "usage: cm-post.sh comment|ready <repo> <number> [--step <step>] [--no-prefix] [--send <handle> [--host <name>]] <text | ->" 2 ;; esac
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
prefix="$(cm_cfg .post.own_prefix '[cm] ')"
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

# 5. post, the body from a private file
command -v gh >/dev/null 2>&1 || die "gh not found" 1
tmpd="$(mktemp -d "${TMPDIR:-/tmp}/cm-post.XXXXXX")" || die "cannot create a temp dir" 1
trap 'rm -rf -- "${tmpd:?}"' EXIT
( umask 077; printf '%s' "$body" > "$tmpd/body" ) || die "cannot write the body file" 1
resp="$(cm_timeout "$TMO" gh api -X POST "repos/$CM_ORG/$repo/issues/$num/comments" -F "body=@$tmpd/body" 2>"$tmpd/err")" \
  || die "gh post to $CM_ORG/$repo#$num failed (nothing sent or logged): $(head -c 200 "$tmpd/err" | tr '\n' ' ')" 1
cid="$(printf '%s' "$resp" | jq -r '.id // empty' 2>/dev/null)"
[[ $cid =~ ^[0-9]+$ ]] || cid=unknown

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
  refused=""
  if [ -n "$PLUGLY" ] && cm_cli_host_into hostargs "$host"; then
    # 7b: never type into a question menu (hard rule 3): read the pane first; a menu or an unreadable pane refuses the send
    screen="$(cm_timeout 30 "$PLUGLY" terminal read --terminal "$handle" --screen --json ${hostargs[@]+"${hostargs[@]}"} </dev/null 2>/dev/null | jq -r 'if .ok == true then (((.result.terminal.tail // empty) | if type == "array" then join("\n") else tostring end | select(length > 0)) // .result.screen // .result.text // .result.output // "") | tostring else "" end' 2>/dev/null)"
    bottom="$(printf '%s\n' "$screen" | grep -v '^[[:space:]]*$' | tail -n 12)"
    if [ -z "$bottom" ]; then refused="the pane of $handle is unreadable (the read failed or the screen is empty)"
    elif grep -qiE "$CM_MENU_RE" <<<"$bottom"; then refused="a question menu is showing in $handle"
    else
      pointer="post $repo#$num comment $cid"   # no prefix: it is configurable text, and a prefix such as [cm] is a shell glob at a prompt
      if cm_timeout 60 "$PLUGLY" terminal send --terminal "$handle" --text "$pointer" --enter ${hostargs[@]+"${hostargs[@]}"} --json </dev/null >/dev/null 2>&1; then
        sent="$handle"; rc=0
      fi
    fi
  fi
  if [ -n "$refused" ]; then sent=refused; cm_warn "cm-post: posted, but no pointer was sent: $refused"
  elif [ "$rc" != 0 ]; then cm_warn "cm-post: posted, but the pointer was not sent to $handle"; fi
fi

# 6. the audit line, for every successful post
mkdir -p "$CM_HOME" 2>/dev/null
if [ -L "$AUDIT" ] || ! printf '%s %s %s#%s id=%s sent=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$kind" "$repo" "$num" "$cid" "$sent" >> "$AUDIT" 2>/dev/null; then
  cm_warn "cm-post: posted on $repo#$num (comment $cid) but the audit line could not be written to $AUDIT"
  exit 1
fi
printf 'cm-post: posted on %s#%s (comment %s)\n' "$repo" "$num" "$cid"
exit "$rc"
