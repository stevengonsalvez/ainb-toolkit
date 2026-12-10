#!/usr/bin/env bash
# parity.sh: staging versus production parity, names only. For each pair in config parity.pairs it lists what
# environment A sets that environment B does not, and what B sets that A does not. A value is never read into the
# output: only the NAME of each key.
#
#   scripts/parity.sh                 # every pair; one or two lines each
#   scripts/parity.sh <pair-name>     # one pair
#
# parity.pairs is a list of {name, a, b}. Each side is {file: <path>} or {cmd: <read-only command>}: a file is read as
# it is (a relative path is under the skill directory), a command is run with `bash -c` (30 s) and must only read.
# Either one yields lines of `KEY=value` or `export KEY=value`; blank lines and `#` comments are skipped. A name is taken
# ONLY from such a `KEY=` line (key matching [A-Za-z_][A-Za-z0-9_.-]*, optional spaces round the `=`), never from a
# bare word. A value that opens a double or single quote and does not close it on the same line is multi-line: every
# line up to the closing quote is part of the value and yields no name, even if it looks like `FOO=bar`. Only the part
# before the first `=` is ever kept. A readable but empty side is an empty set, not an error.
#
# Output per pair, in this order: `parity <name>: A sets, B does not: K1 K2` and/or `parity <name>: B sets, A does not: K3`
# (a side with no names at all says `parity <name>: A sets no names` / `B sets no names` in place of its line), or
# `parity <name>: clean` when both directions are empty (`clean (A and B set no names)` when both sides are empty).
# Exit: 0 every pair clean; 1 at least one pair differs in either direction; 2 usage, no pair configured, an unreadable
# side, a failed comparison or a pair that is malformed (a gate treats these as red, never as clean).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SKILL="$(cd "$HERE/.." && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'parity: %s\n' "$1" >&2; exit "${2:-2}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 2
case "${1:-}" in -h|--help) sed -n '2,21p' "$0"; exit 0 ;; esac
[ $# -le 1 ] || die "usage: parity.sh [<pair-name>]" 2
want="${1:-}"
pairs="$(cm_cfg_json .parity.pairs '[]')"
printf '%s' "$pairs" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1 || die "no parity.pairs configured: nothing was compared" 2

# names <side-json>: the key names of one side, sorted and unique, one per line; returns 1 when the side cannot be read
names() {
  local side="$1" file cmd raw
  file="$(printf '%s' "$side" | jq -r '.file // empty | strings')"
  cmd="$(printf '%s' "$side" | jq -r '.cmd // empty | strings')"
  if [ -n "$file" ]; then
    case "$file" in /*) ;; *) file="$SKILL/$file" ;; esac
    [ -r "$file" ] && [ -f "$file" ] || return 1
    raw="$(cat "$file")" || return 1
  elif [ -n "$cmd" ]; then
    raw="$(cm_timeout 30 bash -c "$cmd" </dev/null 2>/dev/null)" || return 1
  else
    return 1
  fi
  # awk: only `KEY=` lines yield a name; an open multi-line quoted value hides its continuation lines
  printf '%s\n' "$raw" | awk -v sq="'" '
    function closes(s, q,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q == "\"" && c == "\\") { i++; continue }
        if (c == q) return 1
      }
      return 0
    }
    { sub(/\r$/, "") }
    openq != "" { if (closes($0, openq)) openq = ""; next }
    {
      line = $0; sub(/^[ \t]+/, "", line)
      if (line ~ /^#/) next
      sub(/^export[ \t]+/, "", line)
      if (!match(line, /^[A-Za-z_][A-Za-z0-9_.-]*[ \t]*=/)) next
      key = substr(line, 1, RLENGTH - 1); sub(/[ \t]+$/, "", key)
      val = substr(line, RLENGTH + 1); sub(/^[ \t]+/, "", val)
      print key
      q = substr(val, 1, 1)
      if ((q == "\"" || q == sq) && !closes(substr(val, 2), q)) openq = q
    }' | LC_ALL=C sort -u
}

rc=0; seen=0
count="$(printf '%s' "$pairs" | jq 'length')"
i=0
while [ "$i" -lt "$count" ]; do
  pair="$(printf '%s' "$pairs" | jq -c ".[$i]")"; i=$((i + 1))
  name="$(printf '%s' "$pair" | jq -r '.name // empty | strings')"
  if [ -z "$name" ] || ! [[ $name =~ ^[A-Za-z0-9._-]+$ ]]; then printf 'parity: a pair has no usable name\n' >&2; rc=2; continue; fi
  if [ -n "$want" ] && [ "$name" != "$want" ]; then continue; fi
  seen=$((seen + 1))
  a="$(names "$(printf '%s' "$pair" | jq -c '.a // {}')")" || { printf 'parity %s: side A could not be read\n' "$name"; rc=2; continue; }
  b="$(names "$(printf '%s' "$pair" | jq -c '.b // {}')")" || { printf 'parity %s: side B could not be read\n' "$name"; rc=2; continue; }
  # one comm per direction; a failed comparison is red, never read as "no difference"
  a_only="$(LC_ALL=C comm -23 <(printf '%s\n' "$a" | sed '/^$/d') <(printf '%s\n' "$b" | sed '/^$/d') | tr '\n' ' ' | sed 's/ $//')" || { printf 'parity %s: the comparison failed\n' "$name"; rc=2; continue; }
  b_only="$(LC_ALL=C comm -13 <(printf '%s\n' "$a" | sed '/^$/d') <(printf '%s\n' "$b" | sed '/^$/d') | tr '\n' ' ' | sed 's/ $//')" || { printf 'parity %s: the comparison failed\n' "$name"; rc=2; continue; }
  if [ -z "$a_only" ] && [ -z "$b_only" ]; then
    if [ -z "$a" ] && [ -z "$b" ]; then printf 'parity %s: clean (A and B set no names)\n' "$name"; else printf 'parity %s: clean\n' "$name"; fi
    continue
  fi
  if [ -n "$a_only" ]; then printf 'parity %s: A sets, B does not: %s\n' "$name" "$a_only"
  elif [ -z "$a" ]; then printf 'parity %s: A sets no names\n' "$name"; fi
  if [ -n "$b_only" ]; then printf 'parity %s: B sets, A does not: %s\n' "$name" "$b_only"
  elif [ -z "$b" ]; then printf 'parity %s: B sets no names\n' "$name"; fi
  [ "$rc" = 2 ] || rc=1
done
[ "$seen" -gt 0 ] || die "no pair named '$want' in parity.pairs" 2
exit "$rc"
