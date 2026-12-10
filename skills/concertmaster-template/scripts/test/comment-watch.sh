#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# comment-watch.sh (test): a comment that starts with the concertmaster's own prefix (post.own_prefix) is skipped and a
# lane comment is emitted, oldest first; the newest id is remembered so a second run prints only newer comments, an own
# post still moves the mark, a failed or malformed read keeps the mark, --stdin keeps no state. Stub gh; no network.
#
#   scripts/test/comment-watch.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-comment-watch.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME" "$ROOT/bin"
COMMENTS="$ROOT/comments.json"
cat > "$ROOT/bin/gh" <<STUB
#!/usr/bin/env bash
[ -z "\${STUB_GH_FAIL:-}" ] || { echo "HTTP 500" >&2; exit 1; }
cat "$COMMENTS"
STUB
chmod +x "$ROOT/bin/gh"
export PATH="$ROOT/bin:$PATH"
CFG="$ROOT/config.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  own_prefix: "[cm] "\n  own_login: "Operator"\n'; } > "$CFG"
export CM_CONFIG="$CFG" CM_TEST=1   # the fixture declares no github.only_repos: only a test run may match repos without one
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
W="$SCRIPTS/comment-watch.sh"
cat > "$COMMENTS" <<'JSON'
[
 {"id": 30, "user": {"login": "lane-a"}, "body": "gates green at 1234567\nsecond line"},
 {"id": 20, "user": {"login": "operator"}, "body": "[cm] ready gate passed, sent to the lane"},
 {"id": 40, "user": {"login": "operator"}, "body": "  [cm] indented own post"},
 {"id": 50, "user": {"login": "lane-b"}, "body": "mentions [cm] mid-sentence: still a lane comment"},
 {"id": 55, "user": {"login": "lane-c"}, "body": "[cm] a third party who starts with the prefix is not the concertmaster"},
 {"id": "x", "user": {"login": "odd"}, "body": "no numeric id"},
 {"id": 60, "user": null, "body": null}
]
JSON

echo "--- own posts skipped, lane posts emitted"
OUT="$("$W" acme-app 5 2>&1)"; RC=$?
check "exit 0" '[ "$RC" = 0 ]'
check "the lane comments are emitted oldest first, first line only" '[ "$(printf "%s\n" "$OUT" | sed -n 1p)" = "30 lane-a gates green at 1234567" ] && [ "$(printf "%s\n" "$OUT" | sed -n 2p)" = "50 lane-b mentions [cm] mid-sentence: still a lane comment" ]'
check "a third party that starts its comment with the prefix IS emitted (marker alone proves nothing, the author login is required too)" '[ "$(printf "%s\n" "$OUT" | sed -n 3p)" = "55 lane-c [cm] a third party who starts with the prefix is not the concertmaster" ]'
check "the own posts (the prefix AND the configured login, any case, plain and indented) are not in the output" '! printf "%s" "$OUT" | grep -q "ready gate passed\|indented own post"'
check "a null body and user are a row, not a crash; a non-numeric id is dropped" 'printf "%s" "$OUT" | grep -q "^60 unknown $" && ! printf "%s" "$OUT" | grep -q "no numeric id"'
check "the newest id is remembered" '[ "$(cat "$CM_HOME/comment-watch/acme-app-5.last")" = 60 ]'

echo "--- the mark"
check "a second run prints nothing" '[ -z "$("$W" acme-app 5)" ]'
cat > "$COMMENTS" <<'JSON'
[{"id": 30, "user": {"login": "lane-a"}, "body": "old"},
 {"id": 70, "user": {"login": "operator"}, "body": "[cm] my own newer post"},
 {"id": 80, "user": {"login": "lane-a"}, "body": "new lane comment"}]
JSON
check "only the newer lane comment is printed, the newer own post is not" '[ "$("$W" acme-app 5)" = "80 lane-a new lane comment" ] && [ "$(cat "$CM_HOME/comment-watch/acme-app-5.last")" = 80 ]'
cat > "$COMMENTS" <<'JSON'
[{"id": 90, "user": {"login": "operator"}, "body": "[cm] only my own"}]
JSON
check "an own post alone prints nothing but still moves the mark" '[ -z "$("$W" acme-app 5)" ] && [ "$(cat "$CM_HOME/comment-watch/acme-app-5.last")" = 90 ]'
check "another PR has its own mark" '[ -z "$("$W" acme-app 6)" ] && [ "$(cat "$CM_HOME/comment-watch/acme-app-6.last")" = 90 ]'
STUB_GH_FAIL=1 "$W" acme-app 5 >/dev/null 2>&1; RC=$?
check "a failed gh read exits 1 and keeps the mark" '[ "$RC" = 1 ] && [ "$(cat "$CM_HOME/comment-watch/acme-app-5.last")" = 90 ]'
printf '{"message":"Not Found"}\n' > "$COMMENTS"
"$W" acme-app 5 >/dev/null 2>&1; RC=$?
check "a reply that is not a list exits 1 and keeps the mark" '[ "$RC" = 1 ] && [ "$(cat "$CM_HOME/comment-watch/acme-app-5.last")" = 90 ]'

echo "--- stdin, prefix from config, usage"
OUT="$(printf '[{"id":1,"user":{"login":"a"},"body":"hello"},{"id":2,"user":{"login":"b"},"body":"[cm] mine"}]' | CM_OWN_LOGIN=b "$W" --stdin)"
check "--stdin filters and keeps no state" '[ "$OUT" = "1 a hello" ] && [ ! -e "$CM_HOME/comment-watch/stdin.last" ]'
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  own_prefix: "ORCH: "\n'; } > "$ROOT/other.yaml"
OUT="$(printf '[{"id":1,"user":{"login":"a"},"body":"ORCH: mine"},{"id":2,"user":{"login":"b"},"body":"[cm] not mine here"}]' | CM_OWN_LOGIN=a CM_CONFIG="$ROOT/other.yaml" "$W" --stdin)"
check "the prefix comes from post.own_prefix" '[ "$OUT" = "2 b [cm] not mine here" ]'
echo "--- the login is required"
OUT="$(printf '[{"id":1,"user":{"login":"operator"},"body":"[cm] mine"},{"id":2,"user":{"login":"x"},"body":"hello"}]' | CM_OWN_LOGIN="" "$W" --stdin 2>"$ROOT/warn.txt")"
check "no own_login: nothing is proven own, every comment is emitted and one warning says so" '[ "$(printf "%s\n" "$OUT" | wc -l | tr -d " ")" = 2 ] && grep -q "own_login is not set" "$ROOT/warn.txt"'
OUT="$(printf '[{"id":1,"user":{"login":"operator"},"body":"no prefix from the same account"}]' | "$W" --stdin)"
check "the own login without the prefix is emitted (the marker is required too)" '[ "$OUT" = "1 operator no prefix from the same account" ]'
printf '[]' | CM_OWN_LOGIN='bad login;x' "$W" --stdin >/dev/null 2>&1; A=$?
CM_GH_TIMEOUT=0 "$W" acme-app 5 >/dev/null 2>&1; B=$?
CM_GH_TIMEOUT=abc "$W" acme-app 5 >/dev/null 2>&1; C=$?
check "a malformed own login and a zero or non-numeric timeout exit 2" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$C" = 2 ]'
printf 'garbage' | "$W" --stdin >/dev/null 2>&1; A=$?
"$W" acme-app >/dev/null 2>&1; B=$?
"$W" "bad repo" 5 >/dev/null 2>&1; C=$?
"$W" mirror-x 5 >/dev/null 2>&1; D=$?
check "garbage on stdin exits 1; a missing number, a bad repo and an excluded repo exit 2" '[ "$A" = 1 ] && [ "$B" = 2 ] && [ "$C" = 2 ] && [ "$D" = 2 ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
