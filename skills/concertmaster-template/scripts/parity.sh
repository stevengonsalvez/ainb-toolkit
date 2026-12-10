#!/usr/bin/env bash
# parity.sh: staging versus production parity, names only. For each pair in config parity.pairs it lists what
# environment A sets that environment B does not. A value is never read into the output: only the NAME of each key.
#
#   scripts/parity.sh                 # every pair; one line each
#   scripts/parity.sh <pair-name>     # one pair
#
# parity.pairs is a list of {name, a, b}. Each side is {file: <path>} or {cmd: <read-only command>}: a file is read as
# it is (a relative path is under the skill directory), a command is run with `bash -c` (30 s) and must only read.
# Either one yields lines of `KEY=value`, `export KEY=value` or a bare `KEY`; blank lines and `#` comments are skipped,
# a line whose key is not a plain name ([A-Za-z_][A-Za-z0-9_.-]*) is skipped without being printed. Only the part
# before the first `=` is ever kept.
#
# Output: `parity <name>: clean` or `parity <name>: A sets, B does not: KEY1 KEY2 ...`.
# Exit: 0 every pair clean; 1 at least one pair differs; 2 usage, no pair configured, an unreadable side or a pair that
# is malformed (a gate treats these as red, never as clean).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SKILL="$(cd "$HERE/.." && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'parity: %s\n' "$1" >&2; exit "${2:-2}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 2
case "${1:-}" in -h|--help) sed -n '2,19p' "$0"; exit 0 ;; esac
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
  printf '%s\n' "$raw" | sed -e 's/\r$//' -e 's/^[[:space:]]*export[[:space:]]\{1,\}//' -e 's/^[[:space:]]*//' \
    | grep -v '^#' | sed 's/=.*$//' | sed 's/[[:space:]]*$//' | grep -E '^[A-Za-z_][A-Za-z0-9_.-]*$' | sort -u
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
  diff="$(comm -23 <(printf '%s\n' "$a" | grep -v '^$') <(printf '%s\n' "$b" | grep -v '^$') | tr '\n' ' ' | sed 's/ $//')"
  if [ -z "$diff" ]; then printf 'parity %s: clean\n' "$name"
  else printf 'parity %s: A sets, B does not: %s\n' "$name" "$diff"; [ "$rc" = 2 ] || rc=1; fi
done
[ "$seen" -gt 0 ] || die "no pair named '$want' in parity.pairs" 2
exit "$rc"
