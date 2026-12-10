#!/usr/bin/env bash
# rules-lint.sh: warns on a rule that does not record who set it, when, and a link. A rule with no provenance cannot be
# questioned or retired by anyone who was not there, so every rule carries three facts.
#
#   scripts/rules-lint.sh [--strict] [--section "<heading>"] [file]
#
# Default file: SKILL.md next to scripts/. Default section: "Hard rules" (the heading text after `## `). A rule is a line
# starting `<number>. `; its block runs to the next rule or the next `## ` heading. The block must hold a line:
#
#     Provenance: who: <person or role>; when: <YYYY-MM-DD>; link: <url, issue, pull request or commit>
#
# (the line may be indented, and `Provenance:` may follow the rule's last sentence on one line). who and link must be
# non-empty and the date must be a real-looking YYYY-MM-DD. No private names are needed: a role (`owner`,
# `concertmaster`) is a valid who.
#
# Output: one line per rule that lacks something (`rule 7: missing who, link`), then a count. Exit 0 always (it warns);
# with --strict, exit 1 when any rule lacks provenance. Exit 2 usage, or a section or file that cannot be read.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
strict=0; section="Hard rules"; file="$HERE/../SKILL.md"
while [ $# -gt 0 ]; do
  case "$1" in
    --strict) strict=1; shift ;;
    --section) [ $# -ge 2 ] || { echo "rules-lint: --section needs a heading" >&2; exit 2; }; section="$2"; shift 2 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    -*) echo "usage: rules-lint.sh [--strict] [--section \"<heading>\"] [file]" >&2; exit 2 ;;
    *) file="$1"; shift ;;
  esac
done
[ -r "$file" ] && [ -f "$file" ] || { echo "rules-lint: cannot read $file" >&2; exit 2; }
out="$(awk -v sec="$section" '
  function flush(   miss) {
    if (n == "") return
    miss = ""
    if (!(block ~ /[Pp]rovenance:/)) miss = "who, when, link"
    else {
      prov = block; sub(/^.*[Pp]rovenance:/, "", prov)
      if (!(prov ~ /who:[ \t]*[^ \t;][^;]*/)) miss = miss (miss == "" ? "" : ", ") "who"
      if (!(prov ~ /when:[ \t]*[0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]/)) miss = miss (miss == "" ? "" : ", ") "when"
      if (!(prov ~ /link:[ \t]*[^ \t;][^;]*/)) miss = miss (miss == "" ? "" : ", ") "link"
    }
    total++
    if (miss != "") { bad++; printf "rule %s: missing %s\n", n, miss }
    n = ""; block = ""
  }
  /^## / { flush(); on = (substr($0, 4) == sec); next }
  on && /^[0-9]+\. / { flush(); n = $0; sub(/\..*$/, "", n); block = $0; next }
  on && n != "" { block = block "\n" $0 }
  END { flush(); printf "COUNT %d %d\n", bad + 0, total + 0 }
' "$file")" || { echo "rules-lint: could not read $file" >&2; exit 2; }
counts="$(printf '%s\n' "$out" | sed -n 's/^COUNT //p')"
bad="${counts%% *}"; total="${counts##* }"
[ "$total" -gt 0 ] || { echo "rules-lint: no rules found under '## $section' in $file" >&2; exit 2; }
printf '%s\n' "$out" | grep -v '^COUNT '
echo "rules-lint: $bad of $total rules lack provenance (who, when, link)"
[ "$strict" = 0 ] || [ "$bad" = 0 ]
