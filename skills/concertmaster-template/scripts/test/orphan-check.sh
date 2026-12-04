#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015,SC2016  # pass/ok always succeed; stub bodies and assertions are single-quoted on purpose
# orphan-check.sh (test): hermetic tests for scripts/orphan-check.sh.
# Covers:
#   - root concertmaster excluded by self_host + self_path (not name suffix)
#   - full parent-chain verification to configured root (same-host, cross-host, broken chain, dangling parent, unreachable parent)
#   - failed/truncated host reads exit 3 and print UNREACHABLE <env>
#   - cm_timeout wraps every CLI call (timeout -> UNREACHABLE / UNKNOWN-WT (ERR))
#   - worktree show failure / ok:false prints UNKNOWN-WT ... (ERR), not NONE
#   - worktrees.never_touch honoured (exact match, never prefix)
#   - repo and main-checkout identity derived from CLI metadata and CM_PATH_MATCH, not path shape
#   - ROOT-TERM only with live-PTY evidence (saved/exited panes ignored)
#   - ignored hosts skipped, bad usage exit 2
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
SCRIPT="$SCRIPTS/orphan-check.sh"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-orphan-check.XXXXXX")" || exit 1
[ -n "$ROOT" ] && [ -d "$ROOT" ] || exit 1
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "${2:-}"; }
has() { grep -qF -- "$2" <<<"$OUT" && ok "$1" || bad "$1" "missing [$2] in [$OUT]"; }
hasnt() { grep -qF -- "$2" <<<"$OUT" && bad "$1" "unexpected [$2] in [$OUT]" || ok "$1"; }

BIN="$ROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/plugly" <<'STUB'
#!/usr/bin/env bash
env="local"; wt=""; prev=""
for arg in "$@"; do
  case "$prev" in
    --environment) env="$arg"; prev="" ;;
    --worktree) wt="$arg"; prev="" ;;
    *) case "$arg" in --environment|--worktree) prev="$arg" ;; esac ;;
  esac
done
case "$1 $2" in
  "host list")
    if [ -n "${STUB_SLEEP_HOST:-}" ]; then sleep "$STUB_SLEEP_HOST"; fi
    if [ -r "$FX/hosts.rc" ]; then rc=$(cat "$FX/hosts.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    cat "$FX/hosts.json" ;;
  "repo list")
    if [ -r "$FX/repos-$env.rc" ]; then rc=$(cat "$FX/repos-$env.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    if [ -r "$FX/repos-$env.json" ]; then cat "$FX/repos-$env.json"
    else printf '{"ok":true,"result":{"repos":[]}}\n'; fi ;;
  "worktree list")
    if [ "${STUB_SLEEP_WL_ENV:-}" = "$env" ]; then sleep "${STUB_SLEEP_WL:-2}"; fi
    if [ -r "$FX/wl-$env.rc" ]; then rc=$(cat "$FX/wl-$env.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    cat "$FX/wl-$env.json" ;;
  "worktree show")
    key="${wt#id:}"; key="${key//\//_}"; key="${key//:/_}"
    if [ "${STUB_SLEEP_SHOW_KEY:-}" = "$key" ]; then sleep "${STUB_SLEEP_SHOW:-2}"; fi
    if [ -r "$FX/show-$key.rc" ]; then rc=$(cat "$FX/show-$key.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    if [ -r "$FX/show-$env-$key.json" ]; then cat "$FX/show-$env-$key.json"
    elif [ -r "$FX/show-$key.json" ]; then cat "$FX/show-$key.json"
    else printf '{"ok":false}\n'; fi ;;
  "terminal list")
    if [ "${STUB_SLEEP_TL_ENV:-}" = "$env" ]; then sleep "${STUB_SLEEP_TL:-2}"; fi
    if [ -r "$FX/tl-$env.rc" ]; then rc=$(cat "$FX/tl-$env.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    if [ -r "$FX/tl-$env.json" ]; then cat "$FX/tl-$env.json"
    else printf '{"ok":true,"result":{"terminals":[]}}\n'; fi ;;
  *) printf '{"ok":true}\n' ;;
esac
STUB
chmod +x "$BIN/plugly"

cat > "$ROOT/config.yaml" <<'CFG'
schema: concertmaster.config/v1
cli: plugly
project: { name: Acme, id: acme, owner: { name: Alex, id: alex } }
github: { org: acme, main_repo: alpha, only_repos: [alpha, beta] }
worktrees:
  plugly_repo: alpha
  self_name: alpha-cm-1
  self_host: local
  self_path: /home/u/plugly/workspaces/alpha/alpha-cm-1
  never_touch: [exempt-wt]
hosts: { home: local }
health: { ignore_hosts: [dup-host] }
CFG

run_check() {
  FX="$1"
  shift || true
  env PATH="$BIN:$PATH" FX="$FX" CM_TEST=1 CM_CONFIG="$ROOT/config.yaml" CM_CLI_KIND=plugly PLUGLY_CLI_COMMAND="$BIN/plugly" bash "$SCRIPT" "$@" 2>&1
}

echo "--- 1. clean tree: root skipped, full chain OK, cross-host lineage OK, ignored host & never_touch skipped"
FX1="$ROOT/fx1"; mkdir -p "$FX1"
cat > "$FX1/hosts.json" <<'JSON'
{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"},{"kind":"environment","name":"mac-1"},{"kind":"environment","name":"dup-host"}]}}
JSON
cat > "$FX1/repos-local.json" <<'JSON'
{"ok":true,"result":{"repos":[
  {"id":"r1","displayName":"alpha","path":"/home/u/code/alpha"},
  {"id":"r3","displayName":"other-repo","path":"/home/u/code/other-repo"},
  {"id":"r9","displayName":"unrelated-main","path":"/home/u/unrelated-main"}
]}}
JSON
cat > "$FX1/repos-mac-1.json" <<'JSON'
{"ok":true,"result":{"repos":[
  {"id":"r2","displayName":"beta","path":"/Users/u/code/beta"}
]}}
JSON
cat > "$FX1/wl-local.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/dev-sweeper","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/dev-sweeper","isMainWorktree":false,"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1"},
  {"id":"r1::/home/u/plugly/workspaces/alpha/exempt-wt","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/exempt-wt","isMainWorktree":false},
  {"id":"r3::/home/u/plugly/workspaces/other-repo/unrelated","repoId":"r3","path":"/home/u/plugly/workspaces/other-repo/unrelated","isMainWorktree":false},
  {"id":"r9::/home/u/unrelated-main","repoId":"r9","path":"/home/u/unrelated-main","isMainWorktree":true},
  {"id":"r1::/home/u/code/alpha","repoId":"r1","path":"/home/u/code/alpha","isMainWorktree":true}
]}}
JSON
cat > "$FX1/wl-mac-1.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r2::/Users/u/plugly/workspaces/beta/worker-1","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/worker-1","isMainWorktree":false}
]}}
JSON
cat > "$FX1/wl-dup-host.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/would-fail-if-checked","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/would-fail-if-checked","isMainWorktree":false}
]}}
JSON
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1"}}}' > "$FX1/show-r1___home_u_plugly_workspaces_alpha_dev-sweeper.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null,"crossStoreLineage":{"parent":{"workspaceKey":"worktree:r1::/home/u/plugly/workspaces/alpha/dev-sweeper"}}}}}' > "$FX1/show-r2___Users_u_plugly_workspaces_beta_worker-1.json"
echo '{"ok":true,"result":{"terminals":[{"handle":"term_111","worktreeId":"r1::/home/u/plugly/workspaces/alpha/dev-sweeper","worktreePath":"/home/u/plugly/workspaces/alpha/dev-sweeper","ptyId":"pty-111","connected":true,"writable":true},{"handle":"term_112","worktreeId":"r9::/home/u/unrelated-main","worktreePath":"/home/u/unrelated-main","ptyId":"pty-112","connected":true,"writable":true},{"handle":"term_saved","worktreeId":"r1::/home/u/code/alpha","worktreePath":"/home/u/code/alpha","ptyId":null,"connected":false,"writable":false},{"handle":"term_exited","worktreeId":"r1::/home/u/code/alpha","worktreePath":"/home/u/code/alpha","ptyId":"pty-ex","verdict":"exited"},{"handle":"term_nolive","worktreeId":"r1::/home/u/code/alpha","worktreePath":"/home/u/code/alpha"}]}}' > "$FX1/tl-local.json"
echo '{"ok":true,"result":{"terminals":[]}}' > "$FX1/tl-mac-1.json"

OUT="$(run_check "$FX1")"; rc=$?
[ "$rc" -eq 0 ] && ok "clean tree exits 0 (never_touch + saved/exited panes ignored)" || bad "clean tree exit" "rc=$rc out=$OUT"
[ -z "$OUT" ] && ok "clean tree prints nothing" || bad "clean tree output" "$OUT"

echo "--- 2. orphans, UNKNOWN-WT on show failure/ok:false, never_touch exact vs prefix, root resolution, metadata + live PTY"
FX2="$ROOT/fx2"; mkdir -p "$FX2"
cp "$FX1/hosts.json" "$FX2/hosts.json"
cp "$FX1/repos-local.json" "$FX2/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX2/repos-mac-1.json"
cat > "$FX2/wl-local.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/nested/alpha-cm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/nested/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/exempt-wt-2","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/exempt-wt-2","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/unparented-task","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/unparented-task","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/broken-show","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/broken-show","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/ok-false-show","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/ok-false-show","isMainWorktree":false},
  {"id":"r1::/srv/lanes/custom/custom-wt","repoId":"r1","path":"/srv/lanes/custom/custom-wt","isMainWorktree":false},
  {"id":"r1::/srv/workspaces/checkouts/alpha","repoId":"r1","path":"/srv/workspaces/checkouts/alpha","isMainWorktree":true},
  {"id":"r1::/home/u/plugly/workspaces/alpha/orphan-grandparent","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/orphan-grandparent","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/broken-chain-child","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/broken-chain-child","isMainWorktree":false,"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/orphan-grandparent"}
]}}
JSON
cat > "$FX2/wl-mac-1.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r2::/home/u/plugly/workspaces/alpha/alpha-cm-1","repoId":"r2","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r2::/Users/u/plugly/workspaces/beta/dangling-cross","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/dangling-cross","isMainWorktree":false}
]}}
JSON
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_nested_alpha-cm-1.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_exempt-wt-2.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_unparented-task.json"
printf 'not json\n' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_broken-show.json"
echo '{"ok":false,"error":"transient"}' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_ok-false-show.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX2/show-r1___srv_lanes_custom_custom-wt.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_orphan-grandparent.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/orphan-grandparent"}}}' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_broken-chain-child.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX2/show-r2___home_u_plugly_workspaces_alpha_alpha-cm-1.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null,"crossStoreLineage":{"parent":{"workspaceKey":"worktree:r1::/home/u/plugly/workspaces/alpha/deleted-parent"}}}}}' > "$FX2/show-r2___Users_u_plugly_workspaces_beta_dangling-cross.json"
cat > "$FX2/tl-local.json" <<'JSON'
{"ok":true,"result":{"terminals":[
  {"handle":"term_201","worktreeId":"r1::/srv/workspaces/checkouts/alpha","worktreePath":"/srv/workspaces/checkouts/alpha","ptyId":"pty-201","connected":true,"writable":true},
  {"handle":"term_202","worktreeId":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","worktreePath":"/home/u/plugly/workspaces/alpha/alpha-cm-1","ptyId":"pty-202","connected":true,"writable":true},
  {"handle":"term_saved_main","worktreeId":"r1::/srv/workspaces/checkouts/alpha","worktreePath":"/srv/workspaces/checkouts/alpha","ptyId":null,"connected":false,"writable":false}
]}}
JSON
echo '{"ok":true,"result":{"terminals":[]}}' > "$FX2/tl-mac-1.json"

OUT="$(run_check "$FX2")"; rc=$?
[ "$rc" -eq 1 ] && ok "orphans found exits 1" || bad "orphans exit" "rc=$rc out=$OUT"
has "self_path suffix on same host not exempt" "ORPHAN-WT local alpha/alpha-cm-1 (NONE)"
has "same self_path on other host not exempt" "ORPHAN-WT mac-1 beta/alpha-cm-1 (NONE)"
has "never_touch prefix not exempt" "ORPHAN-WT local alpha/exempt-wt-2 (NONE)"
has "unparented worktree flagged" "ORPHAN-WT local alpha/unparented-task (NONE)"
has "custom path derived from CLI metadata flagged" "ORPHAN-WT local alpha/custom-wt (NONE)"
has "broken parent chain flagged" "ORPHAN-WT local alpha/broken-chain-child (BROKEN-CHAIN)"
has "dangling cross-store parent flagged" "ORPHAN-WT mac-1 beta/dangling-cross (MISSING-PARENT)"
has "invalid show JSON prints UNKNOWN-WT (ERR)" "UNKNOWN-WT local alpha/broken-show (ERR)"
has "ok:false show prints UNKNOWN-WT (ERR) not NONE" "UNKNOWN-WT local alpha/ok-false-show (ERR)"
hasnt "ok:false does not print NONE" "ok-false-show (NONE)"
has "isMainWorktree:true with /workspaces/ in path + live PTY flagged ROOT-TERM" "ROOT-TERM local term_201 /srv/workspaces/checkouts/alpha"
hasnt "isMainWorktree:true saved pane not flagged ROOT-TERM" "term_saved_main"
hasnt "workspace terminal not flagged ROOT-TERM" "term_202"

echo "--- 3. CM_PATH_MATCH fallback when worktree omits repo metadata"
FX3="$ROOT/fx3"; mkdir -p "$FX3"
echo '{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"}]}}' > "$FX3/hosts.json"
echo '{"ok":true,"result":{"repos":[]}}' > "$FX3/repos-local.json"
cat > "$FX3/wl-local.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"x::/srv/custom-proj/alpha-cm-1","path":"/srv/custom-proj/alpha-cm-1","isMainWorktree":false},
  {"id":"x::/srv/custom-proj/unparented-pm","path":"/srv/custom-proj/unparented-pm","isMainWorktree":false}
]}}
JSON
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX3/show-x___srv_custom-proj_unparented-pm.json"
echo '{"ok":true,"result":{"terminals":[]}}' > "$FX3/tl-local.json"
OUT="$(CM_ORPHAN_REPOS="" CM_PATH_MATCH="/custom-proj/" CM_SELF_HOST=local CM_SELF_PATH=/srv/custom-proj/alpha-cm-1 run_check "$FX3")"; rc=$?
[ "$rc" -eq 1 ] && has "CM_PATH_MATCH matches non-/workspaces/ path" "ORPHAN-WT local /srv/custom-proj/unparented-pm (NONE)" || bad "CM_PATH_MATCH" "rc=$rc out=$OUT"

echo "--- 4. failed or truncated host reads exit 3 and print UNREACHABLE"
FX4="$ROOT/fx4"; mkdir -p "$FX4"
cp "$FX1/hosts.json" "$FX4/hosts.json"
cp "$FX1/repos-local.json" "$FX4/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX4/repos-mac-1.json"
cp "$FX1/wl-local.json" "$FX4/wl-local.json"
echo '1' > "$FX4/wl-mac-1.rc"
echo 'not-json' > "$FX4/wl-mac-1.json"
cp "$FX1/tl-local.json" "$FX4/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX4/tl-mac-1.json"
cp "$FX1/show-"* "$FX4/"
OUT="$(run_check "$FX4")"; rc=$?
[ "$rc" -eq 3 ] && has "failed worktree list prints UNREACHABLE mac-1 and exits 3" "UNREACHABLE mac-1" || bad "failed wl" "rc=$rc out=$OUT"

# Cross-store child pointing to unreadable host must report incomplete (exit 3), not ORPHAN-WT.
FX4B="$ROOT/fx4b"; mkdir -p "$FX4B"
cp "$FX1/hosts.json" "$FX4B/hosts.json"
cp "$FX1/repos-local.json" "$FX4B/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX4B/repos-mac-1.json"
echo '1' > "$FX4B/wl-local.rc"; echo '{}' > "$FX4B/wl-local.json"
cp "$FX1/wl-mac-1.json" "$FX4B/wl-mac-1.json"
cp "$FX1/tl-local.json" "$FX4B/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX4B/tl-mac-1.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null,"crossStoreLineage":{"parent":{"workspaceKey":"worktree:r1::/home/u/plugly/workspaces/alpha/dev-sweeper"}}}}}' > "$FX4B/show-r2___Users_u_plugly_workspaces_beta_worker-1.json"
OUT="$(run_check "$FX4B")"; rc=$?
[ "$rc" -eq 3 ] && has "unreadable parent host prints UNREACHABLE" "UNREACHABLE local" && hasnt "unreadable parent host not misclassified as ORPHAN-WT" "ORPHAN-WT" || bad "unreadable parent" "rc=$rc out=$OUT"

# Truncated worktree list -> exit 3 + UNREACHABLE
FX4T="$ROOT/fx4t"; mkdir -p "$FX4T"
cp "$FX1/hosts.json" "$FX4T/hosts.json"
cp "$FX1/repos-local.json" "$FX4T/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX4T/repos-mac-1.json"
cp "$FX1/wl-local.json" "$FX4T/wl-local.json"
echo '{"ok":true,"result":{"truncated":true,"totalCount":99,"worktrees":[]}}' > "$FX4T/wl-mac-1.json"
cp "$FX1/tl-local.json" "$FX4T/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX4T/tl-mac-1.json"
cp "$FX1/show-"* "$FX4T/"
OUT="$(run_check "$FX4T")"; rc=$?
[ "$rc" -eq 3 ] && has "truncated worktree list prints UNREACHABLE mac-1 and exits 3" "UNREACHABLE mac-1 worktree-list-truncated" || bad "trunc wl" "rc=$rc out=$OUT"

# Truncated terminal list -> exit 3 + UNREACHABLE
FX4TL="$ROOT/fx4tl"; mkdir -p "$FX4TL"
cp "$FX1/hosts.json" "$FX4TL/hosts.json"
cp "$FX1/repos-local.json" "$FX4TL/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX4TL/repos-mac-1.json"
cp "$FX1/wl-local.json" "$FX4TL/wl-local.json"
cp "$FX1/wl-mac-1.json" "$FX4TL/wl-mac-1.json"
cp "$FX1/tl-local.json" "$FX4TL/tl-local.json"
echo '{"ok":true,"result":{"truncated":true,"totalCount":10,"terminals":[]}}' > "$FX4TL/tl-mac-1.json"
cp "$FX1/show-"* "$FX4TL/"
OUT="$(run_check "$FX4TL")"; rc=$?
[ "$rc" -eq 3 ] && has "truncated terminal list prints UNREACHABLE mac-1 and exits 3" "UNREACHABLE mac-1 terminal-list-truncated" || bad "trunc tl" "rc=$rc out=$OUT"

# Failed host list -> exit 3 + UNREACHABLE host-list
FX4H="$ROOT/fx4h"; mkdir -p "$FX4H"
echo '1' > "$FX4H/hosts.rc"; echo '{}' > "$FX4H/hosts.json"
OUT="$(run_check "$FX4H")"; rc=$?
[ "$rc" -eq 3 ] && has "failed host list prints UNREACHABLE host-list and exits 3" "UNREACHABLE host-list" || bad "failed hosts" "rc=$rc out=$OUT"

echo "--- 5. cm_timeout bounds hung CLI calls"
FX5="$ROOT/fx5"; mkdir -p "$FX5"
cp "$FX1/hosts.json" "$FX5/hosts.json"
cp "$FX1/repos-local.json" "$FX5/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX5/repos-mac-1.json"
cp "$FX1/wl-local.json" "$FX5/wl-local.json"
cp "$FX1/wl-mac-1.json" "$FX5/wl-mac-1.json"
cp "$FX1/tl-local.json" "$FX5/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX5/tl-mac-1.json"
cp "$FX1/show-"* "$FX5/"
OUT="$(CM_HOST_TIMEOUT=1 STUB_SLEEP_WL_ENV=mac-1 STUB_SLEEP_WL=3 run_check "$FX5")"; rc=$?
[ "$rc" -eq 3 ] && has "hung worktree list timed out by cm_timeout -> UNREACHABLE mac-1" "UNREACHABLE mac-1" || bad "timeout wl" "rc=$rc out=$OUT"

OUT="$(CM_HOST_TIMEOUT=1 STUB_SLEEP_SHOW_KEY=r1___home_u_plugly_workspaces_alpha_dev-sweeper STUB_SLEEP_SHOW=3 run_check "$FX5")"; rc=$?
[ "$rc" -eq 1 ] && has "hung worktree show timed out by cm_timeout -> UNKNOWN-WT (ERR)" "UNKNOWN-WT local alpha/dev-sweeper (ERR)" || bad "timeout show" "rc=$rc out=$OUT"

echo "--- 6. unresolved root fails closed (exit 3, ROOT-UNRESOLVED, no ORPHAN-WT)"
FX6="$ROOT/fx6"; mkdir -p "$FX6"
cp "$FX2/hosts.json" "$FX6/hosts.json"
cp "$FX2/repos-local.json" "$FX6/repos-local.json"
cp "$FX2/repos-mac-1.json" "$FX6/repos-mac-1.json"
cat > "$FX6/wl-local.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/missing-cm","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/missing-cm","isMainWorktree":false,"isArchived":true},
  {"id":"r1::/home/u/plugly/workspaces/alpha/unparented-task","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/unparented-task","isMainWorktree":false}
]}}
JSON
cat > "$FX6/wl-mac-1.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r2::/home/u/plugly/workspaces/alpha/missing-cm","repoId":"r2","path":"/home/u/plugly/workspaces/alpha/missing-cm","isMainWorktree":false},
  {"id":"r2::/Users/u/plugly/workspaces/beta/unparented-remote","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/unparented-remote","isMainWorktree":false}
]}}
JSON
echo '{"ok":true,"result":{"terminals":[]}}' > "$FX6/tl-local.json"
echo '{"ok":true,"result":{"terminals":[]}}' > "$FX6/tl-mac-1.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX6/show-r1___home_u_plugly_workspaces_alpha_unparented-task.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX6/show-r2___home_u_plugly_workspaces_alpha_missing-cm.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX6/show-r2___Users_u_plugly_workspaces_beta_unparented-remote.json"
OUT="$(CM_SELF_HOST=local CM_SELF_PATH=/home/u/plugly/workspaces/alpha/missing-cm run_check "$FX6")"; rc=$?
[ "$rc" -eq 3 ] && ok "unresolved root (missing self_path on self_host) exits 3" || bad "unresolved root exit" "rc=$rc out=$OUT"
has "unresolved root prints ROOT-UNRESOLVED <self_host> <self_path>" "ROOT-UNRESOLVED local /home/u/plugly/workspaces/alpha/missing-cm"
hasnt "unresolved root prints no ORPHAN-WT" "ORPHAN-WT"
hasnt "unresolved root prints no UNKNOWN-WT" "UNKNOWN-WT"

OUT="$(CM_SELF_HOST=missing-host CM_SELF_PATH=/home/u/plugly/workspaces/alpha/alpha-cm-1 run_check "$FX2")"; rc=$?
[ "$rc" -eq 3 ] && ok "unresolved root (missing self_host) exits 3" || bad "missing self_host exit" "rc=$rc out=$OUT"
has "missing self_host prints ROOT-UNRESOLVED <self_host> <self_path>" "ROOT-UNRESOLVED missing-host /home/u/plugly/workspaces/alpha/alpha-cm-1"
hasnt "missing self_host prints no ORPHAN-WT" "ORPHAN-WT"

echo "--- 7. usage errors"
OUT="$(run_check "$FX1" --bogus)"; rc=$?
[ "$rc" -eq 2 ] && ok "unknown flag exits 2" || bad "unknown flag exit" "rc=$rc"

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
