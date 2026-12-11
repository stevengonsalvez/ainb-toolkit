#!/usr/bin/env bash
# tick-delta.sh: print a tick report, or one line when the owner has already seen it. A full tick still runs every step;
# this only decides what is PRINTED, so the same unchanged owner table is not repeated for dozens of ticks and a new ask
# is not buried under it.
#
#   scripts/tick-delta.sh <report-file>
#
# <report-file> is this tick's full report as the concertmaster composed it (SKILL.md § Reporting): a line
# `Blocked on you` and its markdown table, a line `Moved this tick` and its markdown table, and one line starting `next:`.
# Rows are the table lines after the header row and the `|---|` row. A Blocked row is normalised before it is compared: a
# trailing age in its last cell (`, 38m |`, `, 3h12m |`, `, 2h |`) is cut and runs of spaces are squeezed, so a row that only
# got older is the same row. "Nothing moved" means the Moved table has exactly one row and its first cell is `nothing`.
#
# State: $CM_HOME/report-last.json = {at, blocked: [normalised rows], next}, the last report printed in full.
#   - nothing moved AND the normalised Blocked rows equal the stored ones (same rows, same order) AND the next: line equals
#     the stored one: prints ONE line `unchanged since <at> | blocked <n> | <next line>` and leaves the state as it is;
#   - anything else (a new, changed, cleared or reordered Blocked row, any Moved row, a new next: line, a missing, empty,
#     damaged or wrong-shaped state): prints the report file unchanged and rewrites the state (at = now, UTC), in one
#     rename of a temp file made next to it, so a reader never sees half a state.
# A report that lacks a part (no Blocked on you table, no Moved this tick table, no table rows, no next: line), or a file
# that cannot be read, is never shortened: a readable file is printed unchanged and the state is not touched.
#
# Clock: CM_NOW (epoch seconds) overrides now, for tests.
# Exit: 0 printed (the full report or the one line); 1 the report is unreadable or incomplete (a readable one printed
# unchanged), or the state could not be written (the full report was printed first); 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'tick-delta: %s\n' "$1" >&2; exit "${2:-1}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 1
[ $# -eq 1 ] || die "usage: tick-delta.sh <report-file>" 2
REPORT="$1"
[ -f "$REPORT" ] && [ -r "$REPORT" ] || die "cannot read $REPORT" 1
STATE="$CM_HOME/report-last.json"
TMP=""
trap '[ -n "$TMP" ] && rm -f -- "${TMP:?}"' EXIT

# rows <heading>: the data rows of the first table after the line <heading>, one per line (CRs dropped). Exit 1 when the
# heading or the table is missing, or the table has no data row.
rows() {
  tr -d '\r' < "$REPORT" | awk -v h="$1" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    !done && !found { if (trim($0) == h) found = 1; next }
    found && !done {
      if ($0 ~ /^[ \t]*\|/) { n++; if (n == 1) next; if (n == 2 && $0 ~ /^[ \t]*\|[ \t]*:?-+/) next; print; out++; next }
      if (n > 0) done = 1
    }
    END { exit (found && out > 0) ? 0 : 1 }'
}
# norm: cut a trailing age from the last cell, then squeeze spaces
norm() {
  sed -E -e 's/,[[:space:]]*[0-9]+h([0-9]+m)?[[:space:]]*\|[[:space:]]*$/ |/' \
         -e 's/,[[:space:]]*[0-9]+m[[:space:]]*\|[[:space:]]*$/ |/' \
         -e 's/[[:space:]]+/ /g' -e 's/^ //' -e 's/ $//'
}

BLOCKED_RAW="$(rows 'Blocked on you')" || { cat "$REPORT"; die "no Blocked on you table in $REPORT: printed unchanged" 1; }
MOVED_RAW="$(rows 'Moved this tick')" || { cat "$REPORT"; die "no Moved this tick table in $REPORT: printed unchanged" 1; }
NEXT="$(tr -d '\r' < "$REPORT" | awk '/^next:/ { sub(/[ \t]+$/, ""); print; exit }')"
[ -n "$NEXT" ] || { cat "$REPORT"; die "no next: line in $REPORT: printed unchanged" 1; }

BLOCKED_JSON="$(printf '%s\n' "$BLOCKED_RAW" | norm | jq -R . | jq -s -c .)" || { cat "$REPORT"; die "could not encode the Blocked rows: printed unchanged" 1; }
NOTHING=0
if [ "$(printf '%s\n' "$MOVED_RAW" | wc -l | tr -d ' ')" = 1 ]; then
  first="$(printf '%s' "$MOVED_RAW" | awk -F'|' '{ c = $2; gsub(/^[ \t]+|[ \t]+$/, "", c); print c }')"
  [ "$first" = nothing ] && NOTHING=1
fi

if [ "$NOTHING" = 1 ] && [ -s "$STATE" ] \
   && jq -e --argjson b "$BLOCKED_JSON" --arg n "$NEXT" \
        '(.at | type) == "string" and (.blocked | type) == "array" and (.next | type) == "string" and .blocked == $b and .next == $n' \
        "$STATE" >/dev/null 2>&1; then
  printf 'unchanged since %s | blocked %s | %s\n' "$(jq -r .at "$STATE")" "$(jq -r 'length' <<<"$BLOCKED_JSON")" "$NEXT"
  exit 0
fi

cat "$REPORT"
NOW="${CM_NOW:-}"
case "$NOW" in *[!0-9]*) die "CM_NOW is not epoch seconds" 2 ;; esac
if [ -n "$NOW" ]; then AT="$(date -u -d "@$NOW" +%FT%TZ 2>/dev/null || date -u -r "$NOW" +%FT%TZ)"; else AT="$(date -u +%FT%TZ)"; fi
mkdir -p -- "$CM_HOME" 2>/dev/null
TMP="$(mktemp "$STATE.XXXXXX")" || die "cannot write next to $STATE: state not updated" 1
if ! jq -n -c --arg at "$AT" --argjson b "$BLOCKED_JSON" --arg n "$NEXT" '{at: $at, blocked: $b, next: $n}' > "$TMP" || ! mv -f -- "$TMP" "$STATE"; then
  die "cannot write $STATE: state not updated" 1
fi
TMP=""
exit 0
