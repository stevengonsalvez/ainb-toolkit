#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # the command texts below are data, not shell
# go-line-hook.sh test. THE RULE: a comment on the approval thread (go_line.thread), or one that cannot be shown to be ANOTHER thread, passes
# only with an inline readable body that is not a go line; a body from a file, stdin, a here-document, a variable or an editor and a
# GraphQL comment are denied with a pointer to cm-post.sh. A target shown to be another thread (another number, or another repository)
# passes. Quoted and unquoted bodies, -R before or after, the URL form and the gh api form are read. Fails closed (exit 2): a compound
# command, a truncated payload, no jq, no lib.sh, no cmd-parse.py. Without jq only a command that can post is denied.
#
#   scripts/test/go-line-hook.sh        # exit 0 when every case passes
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
export CM_PATH_MATCH="/acme-app/"
unset CM_GO_LINE_THREAD CM_GO_LINE_PATTERN CM_ORG CM_REPO
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-goline.XXXXXX")" || exit 1
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 && command -v yq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "missing dependency: jq, yq or python3" >&2; exit 1; }
INST="$ROOT/noproj/scripts"; mkdir -p "$INST/hooks"
cp "$SCRIPTS/lib.sh" "$INST/"; cp "$SCRIPTS/hooks/go-line-hook.sh" "$SCRIPTS/hooks/cmd-parse.py" "$INST/hooks/"
HOOK="$INST/hooks/go-line-hook.sh"
export CM_HOME="$ROOT/home" HOME="$ROOT/h"; mkdir -p "$CM_HOME" "$HOME"
WORK="$ROOT/work/acme-app/lane"; mkdir -p "$WORK"; git -C "$WORK" init -q; git -C "$WORK" remote add origin https://github.com/AcmeOrg/acme-app.git
{ cat "$HERE/fixtures/config.test.yaml"; printf 'go_line:\n  thread: "acme-app#99"\n  pattern: "^(go|approved|ship it)([ .!]|$)"\n'; } > "$ROOT/on.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'go_line:\n  pattern: "^go$"\n'; } > "$ROOT/nothread.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'go_line:\n  thread: "99"\n'; } > "$ROOT/nopattern.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'go_line:\n  thread: "99"\n  pattern: "(unclosed"\n'; } > "$ROOT/badre.yaml"
ON="$ROOT/on.yaml"
fail=0
payload() { jq -n --arg t "$1" --arg c "$2" --arg w "${3-$WORK}" '{hook_event_name:"PreToolUse",tool_name:$t,cwd:$w,tool_input:{command:$c}} | if .cwd == "" then del(.cwd) else . end'; }
verdict() {
  local out rc err="$ROOT/stderr.txt"
  out="$(CM_CONFIG="$1" "${HOOKRUN[@]}" 2>"$err")"; rc=$?
  if [ "$rc" = 2 ] && [ -s "$err" ] && [ -z "$out" ]; then echo deny-exit2
  elif [ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" = deny ]; then echo deny-json
  elif [ "$rc" = 0 ] && [ -z "$out" ]; then echo allow
  else echo "odd(rc=$rc)"; fi
}
HOOKRUN=("$HOOK")
want() { local got; got="$(verdict "$3")"
  if [ "$got" = "$1" ]; then echo "ok   $1: $2"; else echo "FAIL want $1 got $got: $2"; fail=1; : > "$ROOT/failed"; fi; }
B() { payload Bash "$1" "${2-$WORK}"; }

echo "--- a go line written inline on the approval thread is denied, whatever the quoting and the flags"
B 'gh issue comment 99 --body "go"'                         | want deny-json "double quoted" "$ON"
B "gh issue comment 99 --body 'GO'"                         | want deny-json "single quoted, upper case" "$ON"
B 'gh issue comment 99 --body go'                           | want deny-json "UNQUOTED --body go" "$ON"
B 'gh issue comment 99 -b go'                               | want deny-json "UNQUOTED -b go" "$ON"
B 'gh issue comment 99 --body=go'                           | want deny-json "--body=go" "$ON"
B 'gh pr comment 99 -b "Approved. ship it"'                 | want deny-json "gh pr comment, a longer go line" "$ON"
B 'gh issue comment -R AcmeOrg/acme-app 99 --body go'       | want deny-json "-R before the number" "$ON"
B 'gh issue comment 99 --body go -R AcmeOrg/acme-app'       | want deny-json "-R after the body" "$ON"
B 'gh issue comment https://github.com/AcmeOrg/acme-app/issues/99 --body go' | want deny-json "the issue URL form" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments -f body=go'     | want deny-json "gh api, -f body=go" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments -f body="go"'   | want deny-json "gh api, -f body quoted" "$ON"
B "gh api repos/AcmeOrg/acme-app/issues/99/comments -f 'body=go'"   | want deny-json "gh api, the whole body=go quoted" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments -f body=$B'    | want deny-exit2 "gh api, the body is a variable" "$ON"
B 'gh api repos/AcmeOrg/acme-app/pulls/99/comments -F body=go'      | want deny-json "gh api on a pull request, -F body=go" "$ON"
B 'gh api -X POST repos/AcmeOrg/acme-app/issues/99/comments --raw-field body=go' | want deny-json "gh api -X POST, --raw-field" "$ON"
B 'gh issue comment 99 --body go' ""                        | want deny-json "no cwd: the number is known and is the thread's" "$ON"
echo "--- a body that cannot be read, to the thread or to a target not shown to be another: denied, with a pointer to cm-post.sh"
B 'gh issue comment 99 --body-file notes.md'                | want deny-exit2 "--body-file" "$ON"
B 'gh issue comment 99 --body-file -'                       | want deny-exit2 "--body-file - (stdin)" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments -F body=@-'    | want deny-exit2 "-F body=@- (stdin)" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments -F body=@note.md' | want deny-exit2 "-F body=@file" "$ON"
B 'gh issue comment 99 --body "$BODY"'                      | want deny-exit2 "a variable body" "$ON"
B 'gh issue comment 99 --body "$(cat f)"'                   | want deny-exit2 "a substituted body" "$ON"
B 'gh issue comment 99'                                     | want deny-exit2 "no body at all (an editor)" "$ON"
B 'gh issue comment 99 --body-file - <<EOF
go
EOF'                                                        | want deny-exit2 "a here-document" "$ON"
B 'gh api graphql -f query="mutation { addComment(input: {subjectId: \"x\", body: \"go\"}) { clientMutationId } }"' | want deny-exit2 "a GraphQL comment" "$ON"
B 'gh issue comment $N --body go'                           | want deny-json "the number is a variable and the body is a go line: not shown to be another thread, so the go line is denied" "$ON"
B 'gh issue comment $N --body-file f'                       | want deny-exit2 "the number is a variable and the body is a file" "$ON"
B 'gh issue comment 99 -R $R --body-file f'                 | want deny-exit2 "the repository is a variable (unknown) and the number is the thread's" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/$N/comments -f body=x -F body=@f' | want deny-exit2 "an API path with a variable number, the body from a file" "$ON"
B 'gh issue comment 99 --body-file f && echo done'          | want deny-exit2 "a compound command" "$ON"
B 'cd x && gh issue comment 99 --body go'                   | want deny-exit2 "a compound command with a go line" "$ON"
B 'echo go | gh issue comment 99 --body-file -'             | want deny-exit2 "a pipe" "$ON"
printf '{"hook_event_name":"PreToolUse","tool_name":"Bash","cwd":"%s","tool_input":{"command":"gh issue comment 99 --body go"' "$WORK" | want deny-exit2 "a truncated payload that holds a comment command" "$ON"
echo "--- round 2 ruling: readable or denied (one case per row)"
B '"gh" issue comment 99 --body go'                         | want deny-exit2 "a quoted command word" "$ON"
B 'gh "issue" comment 99 --body go'                         | want deny-exit2 "a quoted subcommand word" "$ON"
B "'gh' issue comment 99 --body-file f"                     | want deny-exit2 "a single quoted command word" "$ON"
B 'GH_REPO=AcmeOrg/other gh issue comment 99 --body-file f' | want deny-exit2 "an environment prefix" "$ON"
B 'env gh issue comment 99 --body-file f'                   | want deny-exit2 "the env wrapper" "$ON"
B 'command gh issue comment 99 --body-file f'               | want deny-exit2 "the command wrapper" "$ON"
B 'timeout 9 gh issue comment 99 --body-file f'             | want deny-exit2 "the timeout wrapper" "$ON"
B '/usr/bin/gh issue comment 99 --body go'                  | want deny-exit2 "a first word that is a path to gh, not exactly gh" "$ON"
B 'gh issue comment 99 --body go # note'                    | want deny-exit2 "a comment character" "$ON"
B 'gh issue comment 99 --body g?'                           | want deny-exit2 "a glob character in an unquoted word" "$ON"
B 'gh issue comment 99 --body ~'                            | want deny-exit2 "a tilde in an unquoted word" "$ON"
B 'gh issue comment 99 --body ok --frobnicate'              | want deny-exit2 "a flag the reader does not know" "$ON"
B 'gh issue comment 99 --body'                              | want deny-exit2 "a flag with no value" "$ON"
B 'gh issue comment 99 --body ok --body go'                 | want deny-exit2 "two body sources" "$ON"
B 'CM_GO_LINE_THREAD= scripts/cm-post.sh comment acme-app 99 go' | want deny-exit2 "an environment prefix in front of cm-post.sh" "$ON"
B 'gh issue comment 099 --body go'                          | want deny-json "099 is thread 99 (numbers are compared as integers)" "$ON"
B 'gh issue comment 0099 --body-file f'                     | want deny-exit2 "0099 is the thread, and the body is a file" "$ON"
B 'gh issue comment -R github.com/AcmeOrg/acme-app 99 --body go' | want deny-json "-R HOST/OWNER/REPO with the default host: the host is not the owner" "$ON"
B 'gh issue comment 99 -RAcmeOrg/acme-app --body go'        | want deny-json "-R attached to its value" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments --raw-field=body=go' | want deny-json "--raw-field=body=go" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments -fbody=go'  | want deny-json "-fbody=go (attached short flag)" "$ON"
B 'gh api graphql -F query=@q.graphql'                      | want deny-exit2 "GraphQL whose query is read from a file" "$ON"
B 'gh api graphql -f query=@-'                              | want deny-exit2 "GraphQL whose query is read from stdin" "$ON"
B 'gh api graphql --input q.json'                           | want deny-exit2 "GraphQL from --input" "$ON"
B 'gh issue comment 98 --body g?'                           | want deny-exit2 "another thread, but a glob makes the whole command unreadable" "$ON"
echo "--- round 3: a tab or newline separator, -b=go, a mid-word quote, *.github.com, --input with fields"
TAB=$'\t'; NL=$'\n'
B "gh issue${TAB}comment 99 --body go"                      | want deny-json  "a TAB between gh issue and comment (the filter runs on the decoded command)" "$ON"
B "gh${TAB}issue comment 99 --body go"                      | want deny-json  "a tab after gh" "$ON"
B "gh issue${NL}comment 99 --body go"                       | want deny-exit2 "a NEWLINE between the words (two commands to a shell)" "$ON"
B 'gh issue comment 99 -b=go'                               | want deny-json  "-b=go (one leading = stripped from an attached short-flag value)" "$ON"
B 'gh issue comment 99 -b="go"'                             | want deny-json  "-b=\"go\"" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments -f "body=g"o'    | want deny-exit2 "a quote that CLOSES mid-word" "$ON"
B "gh api repos/AcmeOrg/acme-app/issues/99/comments -f 'body='hello" | want deny-exit2 "a quote that closes mid-word, then more text" "$ON"
B 'gh issue comment 99 --body a"b"c'                        | want deny-exit2 "a quote that OPENS mid-word" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments -f body="go"'   | want deny-json  "key=\"value\" is still read (the quote opens right after =)" "$ON"
B 'gh issue comment -R www.github.com/AcmeOrg/acme-app 99 --body go' | want deny-json "-R www.github.com/o/r: every *.github.com host is github.com" "$ON"
B 'gh issue comment https://www.github.com/AcmeOrg/acme-app/issues/99 --body go' | want deny-json "the URL form on www.github.com" "$ON"
B 'gh issue comment -R api.github.com/AcmeOrg/acme-app 99 --body go' | want deny-json "api.github.com" "$ON"
B 'gh issue comment 99 --body-file f -R ghe.example.com/AcmeOrg/acme-app' | want allow "a different host is still another repository" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments --input f.json -f body=ok' | want deny-exit2 "--input with a field beside it: the body is the file (fields never decide)" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments -f body=ok --input f.json' | want deny-exit2 "--input after the field" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments --input -'          | want deny-exit2 "--input - (stdin)" "$ON"
echo "--- the denial for a first word that is not gh says how to get through"
err="$(B 'echo "gh issue comment 99 --body go"' | CM_CONFIG="$ON" "$HOOK" 2>&1 >/dev/null)"
printf '%s' "$err" | grep -q 'git commit -F' && echo "ok   the message names git commit -F" || { echo "FAIL commit -F hint"; fail=1; : > "$ROOT/failed"; }
echo "--- empty override"
out="$(B 'gh issue comment 99 --body go' | CM_GO_LINE_THREAD= CM_GO_LINE_PATTERN= CM_CONFIG="$ON" "$HOOK" 2>/dev/null)"
[ -n "$out" ] && echo "ok   deny: an EMPTY CM_GO_LINE_THREAD / CM_GO_LINE_PATTERN falls back to the config and does not switch the hook off" || { echo "FAIL empty override"; fail=1; : > "$ROOT/failed"; }
echo "--- allowed"
B 'gh issue comment 99 --body "status: gates green, waiting for the owner go"' | want allow "status text inline on the thread" "$ON"
B 'gh issue comment 99 --body-file notes.md -R AcmeOrg/other'  | want allow "the same number in ANOTHER repository (shown to be another thread)" "$ON"
B 'gh issue comment 99 --body-file notes.md -R ghe.example.com/AcmeOrg/acme-app' | want allow "the same repository name on ANOTHER HOST (HOST/OWNER/REPO)" "$ON"
B 'gh issue comment 098 --body-file notes.md'               | want allow "098 is 98: another thread by integer compare" "$ON"
B 'gh issue comment 99 --body "g?"'                         | want allow "a QUOTED glob character is plain text: an inline body that is not a go line" "$ON"
B 'gh api graphql -f query="{ viewer { login } }"'          | want allow "an inline read-only GraphQL query" "$ON"
B 'gh issue comment 98 --body-file notes.md'                | want allow "another number, a file body" "$ON"
B 'gh issue comment 98 --body go'                           | want allow "another number, a go-looking body" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/990/comments -f body=go'  | want allow "another number via the API path" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments'        | want allow "a READ of the thread's comments (no write)" "$ON"
B 'gh issue comment https://github.com/AcmeOrg/acme-app/issues/98 --body-file f' | want allow "the URL form of another number" "$ON"
B 'scripts/cm-post.sh comment acme-app 99 "go"'             | want allow "cm-post.sh comment (the helper refuses a go line itself)" "$ON"
B 'echo "gh issue comment 99 --body go"'                    | want deny-exit2 "another program that merely mentions the words: the first word is not exactly gh (ruled: readable or denied)" "$ON"
B 'ls -la'                                                  | want allow "an unrelated command" "$ON"
payload Read 'gh issue comment 99 --body go' | want allow "another tool" "$ON"
B 'gh issue comment 99 --body go' | want allow "no thread configured" "$ROOT/nothread.yaml"
B 'gh issue comment 99 --body go' | want allow "no pattern configured" "$ROOT/nopattern.yaml"
B 'gh issue comment 99 --body go' | want deny-exit2 "a pattern that does not compile (cannot decide)" "$ROOT/badre.yaml"
printf 'not json' | want allow "garbage that holds no comment command" "$ON"
out="$(CM_GO_LINE_THREAD=7 CM_GO_LINE_PATTERN='^go$' CM_CONFIG="$ROOT/nothread.yaml" "$HOOK" < <(B 'gh pr comment 7 --body go') 2>/dev/null)"
[ -n "$out" ] && echo "ok   deny: env thread and pattern win over the config" || { echo "FAIL env override"; fail=1; : > "$ROOT/failed"; }
echo "--- fails closed: a broken install denies a command that can post, and allows the rest"
mkdir -p "$ROOT/nojq"; for t in bash env cat grep sed tr dirname basename printf git head awk sort wc date id mktemp rm mkdir python3 yq; do p="$(command -v "$t" 2>/dev/null)" && [ -n "$p" ] && ln -sf "$p" "$ROOT/nojq/$t"; done
HOOKRUN=(env PATH="$ROOT/nojq" bash "$HOOK")
B 'gh issue comment 5 --body hello'                         | want deny-exit2 "no jq: gh issue comment" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/5/comments -f body=x' | want deny-exit2 "no jq: gh api with a write" "$ON"
B 'scripts/cm-post.sh comment acme-app 5 "x"'               | want deny-exit2 "no jq: cm-post.sh comment" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/99/comments'        | want allow "no jq: a READ of a comments path is not blocked" "$ON"
B 'gh api repos/AcmeOrg/acme-app/issues/5/comments --jq length' | want allow "no jq: another read of a comments path" "$ON"
B 'ls -la'                                                  | want allow "no jq: a command that posts nothing" "$ON"
HOOKRUN=("$HOOK")
mk() { rm -rf "$ROOT/$1"; mkdir -p "$ROOT/$1/scripts/hooks"; cp "$SCRIPTS/hooks/go-line-hook.sh" "$ROOT/$1/scripts/hooks/"; }
mk nolib;   cp "$SCRIPTS/hooks/cmd-parse.py" "$ROOT/nolib/scripts/hooks/"
mk noparse; cp "$SCRIPTS/lib.sh" "$ROOT/noparse/scripts/"
for d in nolib noparse; do
  HOOKRUN=("$ROOT/$d/scripts/hooks/go-line-hook.sh")
  B 'gh issue comment 5 --body hello' | want deny-exit2 "$d: a piece of the install is missing (fails closed)" "$ON"
  B 'gh issue view 5'                 | want allow "$d: a command that cannot post" "$ON"
done
HOOKRUN=("$HOOK")
echo "--- the refusal points to cm-post.sh"
out="$(B 'gh issue comment 99 --body go' | CM_CONFIG="$ON" "$HOOK")"
printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'acme-app#99' && printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'scripts/cm-post.sh comment' && echo "ok   a go line refusal names the thread and cm-post.sh" || { echo "FAIL refusal text"; fail=1; : > "$ROOT/failed"; }
err="$(B 'gh issue comment 99 --body-file f' | CM_CONFIG="$ON" "$HOOK" 2>&1 >/dev/null)"
printf '%s' "$err" | grep -q 'scripts/cm-post.sh comment' && echo "ok   an unreadable-body refusal says why and names cm-post.sh" || { echo "FAIL stderr text"; fail=1; : > "$ROOT/failed"; }
[ "$fail" = 0 ] && [ ! -e "$ROOT/failed" ]
