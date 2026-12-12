#!/usr/bin/env bash
# own-plugin-sync.sh: read-only report of own-plugin drift for /sync-learnings v2.
#
# Enumerates marketplaces from known_marketplaces.json installLocation (covers
# github-cloned AND directory-source local-path installs), keeps the ones whose
# clone/dir is THIS toolkit repo, then reports:
#   1. clone drift:  marketplace clone vs its origin (unpushed local edits)
#   2. cache drift:  installed plugin cache vs the clone HEAD (in-session
#      hot-fixes; DESTROYED by the next `claude plugin update` unless ported)
# Emits candidates; never pushes, never edits.
#
# env: KNOWN_MARKETPLACES_FILE (default ~/.claude/plugins/known_marketplaces.json)
#      PLUGIN_CACHE_DIR        (default ~/.claude/plugins/cache)
#      TOOLKIT_REMOTE_MATCH    space-separated owner/repo names an origin must equal exactly
#                              (default: stevengonsalvez/plugly-toolkit stevengonsalvez/ainb-toolkit,
#                              the pre-rename name); host must be github.com
#      TOOLKIT_TRUSTED_PATHS   colon-separated local paths trusted as the toolkit when they have
#                              no verified origin (directory-source installs); default none
set -euo pipefail

KM="${KNOWN_MARKETPLACES_FILE:-$HOME/.claude/plugins/known_marketplaces.json}"
CACHE="${PLUGIN_CACHE_DIR:-$HOME/.claude/plugins/cache}"
MATCHES="${TOOLKIT_REMOTE_MATCH:-stevengonsalvez/plugly-toolkit stevengonsalvez/ainb-toolkit}"
TRUSTED="${TOOLKIT_TRUSTED_PATHS:-}"

# one accepted owner/repo per line (the variable is space separated)
MATCH_LINES="$(printf '%s\n' "$MATCHES" | tr -s ' \t' '\n\n')"

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# owner/repo of a github.com remote, lower-cased; prints nothing for any other host or shape
repo_slug() {
  local u="${1%.git}"; u="${u%/}"
  case "$u" in
    https://github.com/*|http://github.com/*) u="${u#*://github.com/}" ;;
    ssh://git@github.com/*) u="${u#ssh://git@github.com/}" ;;
    git@github.com:*) u="${u#git@github.com:}" ;;
    *) return 0 ;;
  esac
  case "$u" in */*/*|*/|/*|"") return 0 ;; */*) lower "$u" ;; esac
}

[ -f "$KM" ] || { echo "own-plugin-sync: no known_marketplaces.json at $KM"; exit 0; }
command -v jq >/dev/null || { echo "own-plugin-sync: jq required" >&2; exit 1; }

FOUND=0
while IFS=$'\t' read -r NAME LOC SRC; do
  [ -n "$LOC" ] && [ -d "$LOC" ] || continue
  OWN=0; PUSH_OK=0
  # The marketplace path must BE the worktree root: git discovers parent
  # repositories, so a directory nested in an owned clone would inherit its origin.
  ROOT="$(git -C "$LOC" rev-parse --show-toplevel 2>/dev/null || true)"
  if [ -n "$ROOT" ] && [ "$(cd "$ROOT" && pwd -P)" = "$(cd "$LOC" && pwd -P)" ]; then
    # EVERY fetch and push URL of origin must be an owned repository: the skill recommends
    # an explicit `git push origin`, which sends to all of the remote's push URLs.
    # Each query must itself succeed and return at least one URL: a failed or empty query
    # is "unknown", never "nothing to object to".
    OWNED_URLS=1
    FETCH_URLS="$(git -C "$LOC" remote get-url --all origin 2>/dev/null)" || FETCH_URLS=""
    PUSH_URLS="$(git -C "$LOC" remote get-url --push --all origin 2>/dev/null)" || PUSH_URLS=""
    { [ -n "$FETCH_URLS" ] && [ -n "$PUSH_URLS" ]; } || OWNED_URLS=0
    # One URL per line, read verbatim: a URL with spaces or glob characters stays one value.
    while IFS= read -r URL; do
      SLUG="$(repo_slug "$URL")"; HIT=0
      while IFS= read -r MATCH; do
        [ -n "$MATCH" ] && [ -n "$SLUG" ] && [ "$SLUG" = "$(lower "$MATCH")" ] && HIT=1
      done <<<"$MATCH_LINES"
      [ "$HIT" = 1 ] || OWNED_URLS=0
    done <<EOF
$FETCH_URLS
$PUSH_URLS
EOF
    [ "$OWNED_URLS" = 1 ] && { OWN=1; PUSH_OK=1; }
  fi
  # No verified origin: an explicitly trusted path is reported (read-only drift), never
  # authorised to push; the directory name never counts.
  if [ "$OWN" = 0 ] && [ -n "$TRUSTED" ]; then
    REAL="$(cd "$LOC" && pwd -P)"
    IFS=: read -ra TP <<<"$TRUSTED"
    for T in "${TP[@]}"; do
      [ -n "$T" ] && [ -d "$T" ] && [ "$REAL" = "$(cd "$T" && pwd -P)" ] && OWN=1
    done
  fi
  [ "$OWN" = 1 ] || continue
  FOUND=1
  echo "== own marketplace: $NAME ($SRC) at $LOC"
  if [ "$PUSH_OK" = 1 ]; then
    echo "  push: git push origin (every fetch and push URL is an owned repository)"
  else
    echo "  push: not authorised (no verified origin); open a PR from a verified clone instead"
  fi

  # 1. clone drift vs origin
  if [ -d "$LOC/.git" ]; then
    git -C "$LOC" fetch --quiet origin 2>/dev/null || true
    DIRTY="$(git -C "$LOC" status --porcelain -- plugins/ 2>/dev/null || true)"
    [ -n "$DIRTY" ] && { echo "  CANDIDATE (uncommitted clone edits under plugins/):"; echo "$DIRTY" | sed 's/^/    /'; }
    AHEAD="$(git -C "$LOC" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)"
    [ "$AHEAD" != "0" ] && if [ "$PUSH_OK" = 1 ]; then echo "  CANDIDATE: $AHEAD unpushed commit(s) in the clone — push them with \`git push origin\` or open a PR"; else echo "  CANDIDATE: $AHEAD unpushed commit(s) in the clone — not pushable from here (unverified origin); open a PR from a verified clone"; fi
  fi

  # 2. cache drift vs clone HEAD, per installed plugin version
  MKT_CACHE="$CACHE/$NAME"
  [ -d "$MKT_CACHE" ] || continue
  for PDIR in "$MKT_CACHE"/*/*/; do
    [ -d "$PDIR" ] || continue
    PLUGIN="$(basename "$(dirname "$PDIR")")"
    SRC_DIR="$LOC/plugins/$PLUGIN"
    [ -d "$SRC_DIR" ] || continue
    if ! diff -rq \
        --exclude '.git' \
        "$PDIR" "$SRC_DIR" >/dev/null 2>&1; then
      echo "  CANDIDATE (cache drift, WILL BE LOST on plugin update): $PDIR"
      diff -rq --exclude '.git' "$PDIR" "$SRC_DIR" 2>/dev/null | head -10 | sed 's/^/    /'
    fi
  done
done < <(jq -r 'to_entries[] | [.key, .value.installLocation, .value.source.source] | @tsv' "$KM")

[ "$FOUND" = 1 ] || echo "own-plugin-sync: no own marketplaces registered"
exit 0
