#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# env-reviewer-check.sh (test): a stub gh serves fixture answers for the environment, the token's login and team membership.
# Both answers are covered: a human required reviewer and an agent that could not approve (ok, exit 0); the agent's login as
# a required reviewer, a member of a required team, an unreadable login, only a bot reviewer, no required reviewer (all
# not ok, exit 1); an unreadable environment, malformed or missing reviewer data and a team membership that fails with a 403
# (all exit 3, never ok; only a clean 404 is "not a member"); it creates no file. Read only: the stub records every call and none is a write.
#
#   scripts/test/env-reviewer-check.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-envrev.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME" "$ROOT/bin"
CALLS="$ROOT/calls.log"
cat > "$ROOT/bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CALLS"
[ -z "\${STUB_WATCH_DIR:-}" ] || ls -A "\$STUB_WATCH_DIR" >> "$ROOT/watch.log"
case "\$*" in
  "api repos/AcmeOrg/acme-app/environments/production") [ -f "$ROOT/env.json" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }; cat "$ROOT/env.json" ;;
  "api user --jq .login") [ -z "\${STUB_NO_LOGIN:-}" ] || exit 1; echo "\${STUB_LOGIN:-agent-account}" ;;
  "api orgs/AcmeOrg/teams/release-team/memberships/"*) a="\$*"; [ "\${STUB_MEMBER:-}" = "\${a##*/}" ] || { echo "\${STUB_MEMBER_ERR:-HTTP 404: Not Found}" >&2; exit 1; }; echo '{"state":"active"}' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 1 ;;
esac
STUB
chmod +x "$ROOT/bin/gh"
export PATH="$ROOT/bin:$PATH"
export CM_CONFIG="$HERE/fixtures/config.test.yaml" CM_REPO=acme-app
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
E="$SCRIPTS/env-reviewer-check.sh"
mkenv() { jq -n --argjson revs "$1" '{name: "production", protection_rules: [{type: "wait_timer", wait_timer: 0}, {type: "required_reviewers", prevent_self_review: false, reviewers: $revs}]}' > "$ROOT/env.json"; }
OWNER='{"type":"User","reviewer":{"login":"owner-person","type":"User"}}'
BOT='{"type":"User","reviewer":{"login":"deploy-helper[bot]","type":"Bot"}}'
AGENT='{"type":"User","reviewer":{"login":"agent-account","type":"User"}}'
TEAM='{"type":"Team","reviewer":{"slug":"release-team","name":"Release team"}}'

echo "--- the answer the owner wants: a human reviews, the agent cannot approve"
mkenv "[$OWNER]"
OUT="$("$E")"; RC=$?
check "exit 0 and verdict ok" '[ "$RC" = 0 ] && printf "%s" "$OUT" | grep -qx "verdict: ok"'
check "it reports the reviewers, the human, the agent login and could approve: no" 'printf "%s" "$OUT" | grep -qx "required reviewers: yes (1): user:owner-person" && printf "%s" "$OUT" | grep -qx "human required reviewer: yes" && printf "%s" "$OUT" | grep -qx "agent token login: agent-account" && printf "%s" "$OUT" | grep -q "^agent token could approve: no "'
check "a team the agent is not in (a clean 404), next to the human, is still ok" 'mkenv "[$OWNER, $TEAM]"; STUB_MEMBER=someone-else "$E" >/dev/null; [ "$?" = 0 ]'

echo "--- the answer to fix: the agent could approve, or no human reviews"
mkenv "[$OWNER, $AGENT]"
OUT="$("$E")"; RC=$?
check "the agent's own login is a required reviewer: exit 1, could approve yes" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "^agent token could approve: yes " && printf "%s" "$OUT" | grep -q "NOT ok: the agent.s token could approve a run"'
mkenv "[$OWNER, $TEAM]"
OUT="$(STUB_MEMBER=agent-account "$E")"; RC=$?
check "the agent is in a required team: exit 1, the team is named" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "member of the required team release-team"'
mkenv "[$OWNER]"
OUT="$(STUB_NO_LOGIN=1 "$E")"; RC=$?
check "an unreadable token login is unknown and fails closed: exit 1" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -qx "agent token login: unknown" && printf "%s" "$OUT" | grep -q "could not rule out"'
mkenv "[$BOT]"
OUT="$("$E")"; RC=$?
check "only a bot as reviewer is not a human reviewer: exit 1" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -qx "human required reviewer: no" && printf "%s" "$OUT" | grep -q "no human is a required reviewer"'
mkenv "[]"
OUT="$("$E")"; RC=$?
check "no required reviewer at all: exit 1 and it says so" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -qx "required reviewers: none" && printf "%s" "$OUT" | grep -q "no required reviewer is set"'

echo "--- unreadable data fails closed: never ok, exit 3"
mkenv "[$OWNER, $TEAM]"
OUT="$(STUB_MEMBER=someone-else STUB_MEMBER_ERR='HTTP 403: Resource not accessible by integration' "$E")"; RC=$?
check "a team membership lookup that is a 403 is unreadable: exit 3, NOT ok, names the team" '[ "$RC" = 3 ] && printf "%s" "$OUT" | grep -q "^verdict: NOT ok: .*membership of team release-team could not be read" && printf "%s" "$OUT" | grep -q "^agent token could approve: unknown"'
OUT="$(STUB_MEMBER=someone-else STUB_MEMBER_ERR='HTTP 404: Not Found' "$E")"; RC=$?
check "the same lookup as a clean 404 is not a member: exit 0" '[ "$RC" = 0 ] && printf "%s" "$OUT" | grep -qx "verdict: ok"'
OUT="$(STUB_MEMBER=agent-account STUB_MEMBER_ERR='HTTP 403: Forbidden' "$E")"; RC=$?
check "a member answer still wins: exit 1, could approve yes" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "member of the required team"'
mkreq() { jq -n --argjson revs "$1" '{name: "production", protection_rules: [{type: "required_reviewers", reviewers: $revs}]}' > "$ROOT/env.json"; }
for bad in '[{"reviewer":{"login":"owner-person"}}]' '[{"type":"User"}]' '[{"type":"User","reviewer":"owner-person"}]' '[{"type":"Robot","reviewer":{"login":"x"}}]' '[null]' '"owner-person"'; do
  mkreq "$bad"
  OUT="$("$E")"; RC=$?
  check "malformed reviewers $bad: exit 3, unreadable, never ok" '[ "$RC" = 3 ] && printf "%s" "$OUT" | grep -qx "required reviewers: unreadable" && printf "%s" "$OUT" | grep -q "^verdict: NOT ok: " && ! printf "%s" "$OUT" | grep -qx "verdict: ok"'
done
printf '%s' '{"name":"production","protection_rules":[{"type":"required_reviewers","reviewers":[{"type":"User","reviewer":{"login":"owner-person"}}]},"oops"]}' > "$ROOT/env.json"
OUT="$("$E")"; RC=$?
check "a protection_rules entry of the wrong type: exit 3, unreadable" '[ "$RC" = 3 ] && printf "%s" "$OUT" | grep -qx "required reviewers: unreadable" && ! printf "%s" "$OUT" | grep -qx "verdict: ok"'
printf '%s' '{"name":"production"}' > "$ROOT/env.json"
OUT="$("$E")"; RC=$?
check "no protection_rules key is not none: unreadable, NOT ok, exit 3" '[ "$RC" = 3 ] && printf "%s" "$OUT" | grep -qx "required reviewers: unreadable" && ! printf "%s" "$OUT" | grep -qx "required reviewers: none" && printf "%s" "$OUT" | grep -q "^verdict: NOT ok: "'
printf '%s' '{"name":"production","protection_rules":"none"}' > "$ROOT/env.json"
OUT="$("$E")"; RC=$?
check "protection_rules a string is unreadable too: exit 3" '[ "$RC" = 3 ] && printf "%s" "$OUT" | grep -qx "required reviewers: unreadable"'
printf '%s' '{"name":"production","protection_rules":[{"type":"wait_timer","wait_timer":0}]}' > "$ROOT/env.json"
OUT="$("$E")"; RC=$?
check "a protection_rules list with no required_reviewers rule is still none: exit 1" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -qx "required reviewers: none"'

echo "--- unreadable environment, usage, read only"
rm -f "$ROOT/env.json"
OUT="$("$E")"; RC=$?
check "an environment that cannot be read: exit 3, nothing assumed" '[ "$RC" = 3 ] && printf "%s" "$OUT" | grep -q "could not be read"'
"$E" --env 'bad;env' >/dev/null 2>&1; A=$?; "$E" --repo 'a/b' >/dev/null 2>&1; B=$?; "$E" --frobnicate >/dev/null 2>&1; C=$?
check "a bad environment name, a bad repo and an unknown flag exit 2" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$C" = 2 ]'
mkenv "[$OWNER, $TEAM]"
TD="$ROOT/tmpd"; mkdir -p "$TD"
# the stub lists TMPDIR on every gh call, so a temp file that the script made and later removed is still caught
export STUB_WATCH_DIR="$TD"
TMPDIR="$TD" STUB_MEMBER=someone-else "$E" >/dev/null 2>&1; TMPDIR="$TD" STUB_MEMBER=someone-else STUB_MEMBER_ERR='HTTP 403: Forbidden' "$E" >/dev/null 2>&1
rm -f "$ROOT/env.json"; TMPDIR="$TD" "$E" >/dev/null 2>&1
unset STUB_WATCH_DIR
check "the script creates no file: TMPDIR is empty before every gh call and after (ok, unreadable team, unreadable environment)" '[ -z "$(ls -A "$TD")" ] && [ -f "$ROOT/watch.log" ] && [ ! -s "$ROOT/watch.log" ]'
check "every gh call was a GET-style read: no -X, no -f, no POST" '! grep -Eq -- "-X|-f |-F |POST|PUT|PATCH|DELETE" "$CALLS"'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
