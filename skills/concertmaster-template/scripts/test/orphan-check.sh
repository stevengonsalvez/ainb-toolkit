#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015,SC2016  # pass/ok always succeed; stub bodies and assertions are single-quoted on purpose
# orphan-check.sh (test): hermetic tests for scripts/orphan-check.sh and SKILL.md remote-spawn contract.
# Covers:
#   - root concertmaster excluded by self_host + self_path (not name suffix)
#   - full parent-chain verification to configured root (same-host, cross-host via installationId+instanceId, multi-hop local+cross, broken chain, dangling parent, unreachable parent)
#   - canonical owner/repo scope + exclude_repo_patterns (foreign clones and excluded repos ignored)
#   - host list SSH targets skipped and environment names with spaces preserved
#   - hostScope.omittedHostIds reported as UNREACHABLE (exit 3)
#   - folder workspaces (kind: folder / workspaceKind: folder-workspace) never flagged ROOT-TERM / ORPHAN-WT
#   - failed/truncated host reads exit 3 and print UNREACHABLE <env>
#   - cm_timeout and CM_ORPHAN_BUDGET bound hung CLI calls
#   - worktree show failure / ok:false prints UNKNOWN-WT ... (ERR), not NONE
#   - worktrees.never_touch honoured (exact match, never prefix)
#   - ROOT-TERM only with live-PTY evidence (saved/exited/unverifiable panes ignored)
#   - ambiguous/unresolved root fails closed (exit 3, ROOT-UNRESOLVED, no ORPHAN-WT)
#   - self_host named by this machine's hostname resolves to local
#   - remote spawn in SKILL.md / references/lanes.md uses --parent-worktree id:<id> --parent-environment local, never active
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
SKILL="$(cd "$SCRIPTS/.." && pwd)"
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
if [ -n "${FX:-}" ] && [ -d "$FX" ]; then
  printf '%s\t%s\n' "$1 $2" "$env" >> "$FX/env-calls.log"
fi
case "$1 $2" in
  "host list")
    if [ -n "${STUB_SLEEP_HOST:-}" ]; then sleep "$STUB_SLEEP_HOST"; fi
    if [ -r "$FX/hosts.rc" ]; then rc=$(cat "$FX/hosts.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    cat "$FX/hosts.json" ;;
  "repo list")
    if [ -r "$FX/repos-$env.rc" ]; then rc=$(cat "$FX/repos-$env.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    if [ -r "$FX/repos-$env.json" ]; then cat "$FX/repos-$env.json"
    else printf '{"ok":true,"result":{"repos":[]}}\n'; fi ;;
  "worktree ps")
    if [ "${STUB_SLEEP_WL_ENV:-}" = "$env" ]; then sleep "${STUB_SLEEP_WL:-2}"; fi
    if [ -r "$FX/ps-$env.rc" ]; then rc=$(cat "$FX/ps-$env.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    if [ -r "$FX/wl-$env.rc" ]; then rc=$(cat "$FX/wl-$env.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    if [ -r "$FX/ps-$env.json" ]; then cat "$FX/ps-$env.json"
    else cat "$FX/wl-$env.json"; fi ;;
  "worktree list")
    if [ "${STUB_SLEEP_WL_ENV:-}" = "$env" ]; then sleep "${STUB_SLEEP_WL:-2}"; fi
    if [ -r "$FX/wl-$env.rc" ]; then rc=$(cat "$FX/wl-$env.rc"); [ "$rc" = 0 ] || exit "$rc"; fi
    cat "$FX/wl-$env.json" ;;
  "worktree show")
    key="${wt#id:}"; key="${key//\//_}"; key="${key//:/_}"
    if [ "${STUB_SLEEP_SHOW_KEY:-}" = "$key" ] || [ "${STUB_SLEEP_SHOW_KEY:-}" = "*" ]; then sleep "${STUB_SLEEP_SHOW:-2}"; fi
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
github: { org: acme, main_repo: alpha, only_repos: [alpha, beta], exclude_repo_patterns: ["mirror-*"] }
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
  rm -f -- "$FX/env-calls.log"
  env PATH="$BIN:$PATH" FX="$FX" CM_TEST=1 CM_CONFIG="${TEST_CFG:-$ROOT/config.yaml}" CM_CLI_KIND=plugly PLUGLY_CLI_COMMAND="$BIN/plugly" bash "$SCRIPT" "$@" 2>&1
}

echo "--- 1. clean tree: root skipped, full chain OK, cross-host lineage OK, ignored host & never_touch skipped"
FX1="$ROOT/fx1"; mkdir -p "$FX1"
cat > "$FX1/hosts.json" <<'JSON'
{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"},{"kind":"environment","id":"env-mac-1","name":"mac-1"},{"kind":"environment","id":"env-dup","name":"dup-host"}]}}
JSON
cat > "$FX1/repos-local.json" <<'JSON'
{"ok":true,"result":{"repos":[
  {"id":"r1","displayName":"alpha","path":"/home/u/code/alpha","gitRemoteIdentity":{"canonicalKey":"github.com/acme/alpha","remoteUrl":"https://github.com/acme/alpha.git"}},
  {"id":"r3","displayName":"other-repo","path":"/home/u/code/other-repo","gitRemoteIdentity":{"canonicalKey":"github.com/other/other-repo","remoteUrl":"https://github.com/other/other-repo.git"}},
  {"id":"r9","displayName":"unrelated-main","path":"/home/u/unrelated-main","gitRemoteIdentity":{"canonicalKey":"github.com/other/unrelated-main","remoteUrl":"https://github.com/other/unrelated-main.git"}}
]}}
JSON
cat > "$FX1/repos-mac-1.json" <<'JSON'
{"ok":true,"result":{"repos":[
  {"id":"r2","displayName":"beta","path":"/Users/u/code/beta","gitRemoteIdentity":{"canonicalKey":"github.com/acme/beta","remoteUrl":"https://github.com/acme/beta.git"}}
]}}
JSON
cat > "$FX1/wl-local.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-local","worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","instanceId":"inst-cm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/dev-sweeper","instanceId":"inst-dev-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/dev-sweeper","isMainWorktree":false,"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1"},
  {"id":"r1::/home/u/plugly/workspaces/alpha/exempt-wt","instanceId":"inst-ex-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/exempt-wt","isMainWorktree":false},
  {"id":"r3::/home/u/plugly/workspaces/other-repo/unrelated","instanceId":"inst-unr-1","repoId":"r3","path":"/home/u/plugly/workspaces/other-repo/unrelated","isMainWorktree":false},
  {"id":"r9::/home/u/unrelated-main","instanceId":"inst-unr-2","repoId":"r9","path":"/home/u/unrelated-main","isMainWorktree":true},
  {"id":"r1::/home/u/code/alpha","instanceId":"inst-main-1","repoId":"r1","path":"/home/u/code/alpha","isMainWorktree":true}
]}}
JSON
cat > "$FX1/wl-mac-1.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-mac-1","worktrees":[
  {"id":"r2::/Users/u/plugly/workspaces/beta/worker-1","instanceId":"inst-w-1","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/worker-1","isMainWorktree":false}
]}}
JSON
cat > "$FX1/wl-dup-host.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-dup","worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/would-fail-if-checked","instanceId":"inst-dup-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/would-fail-if-checked","isMainWorktree":false}
]}}
JSON
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1"}}}' > "$FX1/show-r1___home_u_plugly_workspaces_alpha_dev-sweeper.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null,"crossStoreLineage":{"parent":{"installationId":"inst-local","workspaceKey":"worktree:r1::/home/u/plugly/workspaces/alpha/dev-sweeper","instanceId":"inst-dev-1"}}}}}' > "$FX1/show-r2___Users_u_plugly_workspaces_beta_worker-1.json"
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
{"ok":true,"result":{"installationId":"inst-local","worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","instanceId":"inst-cm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/nested/alpha-cm-1","instanceId":"inst-ncm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/nested/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/exempt-wt-2","instanceId":"inst-ex-2","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/exempt-wt-2","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/unparented-task","instanceId":"inst-ut-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/unparented-task","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/broken-show","instanceId":"inst-bs-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/broken-show","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/ok-false-show","instanceId":"inst-of-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/ok-false-show","isMainWorktree":false},
  {"id":"r1::/srv/lanes/custom/custom-wt","instanceId":"inst-cw-1","repoId":"r1","path":"/srv/lanes/custom/custom-wt","isMainWorktree":false},
  {"id":"r1::/srv/workspaces/checkouts/alpha","instanceId":"inst-m-2","repoId":"r1","path":"/srv/workspaces/checkouts/alpha","isMainWorktree":true},
  {"id":"r1::/home/u/plugly/workspaces/alpha/orphan-grandparent","instanceId":"inst-og-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/orphan-grandparent","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/broken-chain-child","instanceId":"inst-bc-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/broken-chain-child","isMainWorktree":false,"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/orphan-grandparent"}
]}}
JSON
cat > "$FX2/wl-mac-1.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-mac-1","worktrees":[
  {"id":"r2::/home/u/plugly/workspaces/alpha/alpha-cm-1","instanceId":"inst-m-cm","repoId":"r2","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r2::/Users/u/plugly/workspaces/beta/dangling-cross","instanceId":"inst-dc-1","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/dangling-cross","isMainWorktree":false}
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
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null,"crossStoreLineage":{"parent":{"installationId":"inst-local","workspaceKey":"worktree:r1::/home/u/plugly/workspaces/alpha/deleted-parent","instanceId":"inst-deleted"}}}}}' > "$FX2/show-r2___Users_u_plugly_workspaces_beta_dangling-cross.json"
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
has "self_path suffix on same host not exempt" "ORPHAN-WT local acme/alpha/alpha-cm-1 (NONE)"
has "same self_path on other host not exempt" "ORPHAN-WT mac-1 acme/beta/alpha-cm-1 (NONE)"
has "never_touch prefix not exempt" "ORPHAN-WT local acme/alpha/exempt-wt-2 (NONE)"
has "unparented worktree flagged" "ORPHAN-WT local acme/alpha/unparented-task (NONE)"
has "custom path derived from CLI metadata flagged" "ORPHAN-WT local acme/alpha/custom-wt (NONE)"
has "broken parent chain flagged" "ORPHAN-WT local acme/alpha/broken-chain-child (BROKEN-CHAIN)"
has "dangling cross-store parent flagged" "ORPHAN-WT mac-1 acme/beta/dangling-cross (MISSING-PARENT)"
has "invalid show JSON prints UNKNOWN-WT (ERR)" "UNKNOWN-WT local acme/alpha/broken-show (ERR)"
has "ok:false show prints UNKNOWN-WT (ERR) not NONE" "UNKNOWN-WT local acme/alpha/ok-false-show (ERR)"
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
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null,"crossStoreLineage":{"parent":{"installationId":"inst-local","workspaceKey":"worktree:r1::/home/u/plugly/workspaces/alpha/dev-sweeper","instanceId":"inst-dev-1"}}}}}' > "$FX4B/show-r2___Users_u_plugly_workspaces_beta_worker-1.json"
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
[ "$rc" -eq 1 ] && has "hung worktree show timed out by cm_timeout -> UNKNOWN-WT (ERR)" "UNKNOWN-WT local acme/alpha/dev-sweeper (ERR)" || bad "timeout show" "rc=$rc out=$OUT"

echo "--- 6. unresolved/ambiguous root fails closed (exit 3, ROOT-UNRESOLVED, no ORPHAN-WT)"
FX6="$ROOT/fx6"; mkdir -p "$FX6"
cp "$FX2/hosts.json" "$FX6/hosts.json"
cp "$FX2/repos-local.json" "$FX6/repos-local.json"
cp "$FX2/repos-mac-1.json" "$FX6/repos-mac-1.json"
cat > "$FX6/wl-local.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-local","worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/missing-cm","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/missing-cm","isMainWorktree":false,"isArchived":true},
  {"id":"r1::/home/u/plugly/workspaces/alpha/unparented-task","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/unparented-task","isMainWorktree":false}
]}}
JSON
cat > "$FX6/wl-mac-1.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-mac-1","worktrees":[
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

FX6A="$ROOT/fx6a"; mkdir -p "$FX6A"
cp "$FX1/hosts.json" "$FX6A/hosts.json"
cp "$FX1/repos-local.json" "$FX6A/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX6A/repos-mac-1.json"
cat > "$FX6A/wl-local.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-local","worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/copy/alpha-cm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/copy/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/unparented-task","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/unparented-task","isMainWorktree":false}
]}}
JSON
echo '{"ok":true,"result":{"installationId":"inst-mac-1","worktrees":[]}}' > "$FX6A/wl-mac-1.json"
echo '{"ok":true,"result":{"terminals":[]}}' > "$FX6A/tl-local.json"
echo '{"ok":true,"result":{"terminals":[]}}' > "$FX6A/tl-mac-1.json"
OUT="$(CM_SELF_HOST=local CM_SELF_PATH="" CM_SELF_WORKTREE=alpha-cm-1 run_check "$FX6A")"; rc=$?
[ "$rc" -eq 3 ] && ok "ambiguous root exits 3" || bad "ambiguous root exit" "rc=$rc out=$OUT"
has "ambiguous root prints UNREACHABLE ambiguous-root-worktree" "UNREACHABLE local ambiguous-root-worktree"
has "ambiguous root prints ROOT-UNRESOLVED" "ROOT-UNRESOLVED local alpha-cm-1"
hasnt "ambiguous root prints no ORPHAN-WT" "ORPHAN-WT"

# self_host given by its fleet name resolves to `local` when this machine answers as that name (hostname stub below)
printf '#!/bin/sh\necho claude-hetzner\n' > "$BIN/hostname"; chmod +x "$BIN/hostname"
OUT="$(CM_SELF_HOST=claude-hetzner run_check "$FX1")"; rc=$?
[ "$rc" -eq 0 ] && ok "self_host named by hostname resolves to local (exit 0)" || bad "self_host hostname exit" "rc=$rc out=$OUT"
hasnt "self_host named by hostname prints no ROOT-UNRESOLVED" "ROOT-UNRESOLVED"
OUT="$(CM_SELF_HOST=other-host run_check "$FX1")"; rc=$?
[ "$rc" -eq 3 ] && ok "self_host naming a different machine still fails closed (exit 3)" || bad "other self_host exit" "rc=$rc out=$OUT"
# the name may come from hosts.per_host.<h>.hostname instead (the stub answers "claude", not the fleet name)
printf '#!/bin/sh\necho claude\n' > "$BIN/hostname"
sed 's/^hosts: { home: local }$/hosts: { home: local, per_host: { claude-hetzner: { hostname: claude } } }/' "$ROOT/config.yaml" > "$ROOT/config-ph.yaml"
OUT="$(TEST_CFG="$ROOT/config-ph.yaml" CM_SELF_HOST=claude-hetzner run_check "$FX1")"; rc=$?
[ "$rc" -eq 0 ] && ok "self_host named by hosts.per_host.<h>.hostname resolves to local (exit 0)" || bad "per_host hostname exit" "rc=$rc out=$OUT"
OUT="$(CM_SELF_HOST=claude-hetzner run_check "$FX1")"; rc=$?
[ "$rc" -eq 3 ] && ok "the same name with no per_host hostname still fails closed (exit 3)" || bad "unnamed per_host exit" "rc=$rc out=$OUT"
printf '#!/bin/sh\necho box\n' > "$BIN/hostname"

echo "--- 7. usage errors"
OUT="$(run_check "$FX1" --bogus)"; rc=$?
[ "$rc" -eq 2 ] && ok "unknown flag exits 2" || bad "unknown flag exit" "rc=$rc"

echo "--- 8. P1: canonical owner/repo scope + exclude_repo_patterns (foreign clones & excluded repos ignored)"
FX8="$ROOT/fx8"; mkdir -p "$FX8"
cp "$FX1/hosts.json" "$FX8/hosts.json"
cp "$FX1/repos-mac-1.json" "$FX8/repos-mac-1.json"
cp "$FX1/wl-mac-1.json" "$FX8/wl-mac-1.json"
cp "$FX1/tl-mac-1.json" "$FX8/tl-mac-1.json"
cp "$FX1/show-"* "$FX8/"
cat > "$FX8/repos-local.json" <<'JSON'
{"ok":true,"result":{"repos":[
  {"id":"r1","displayName":"alpha","path":"/home/u/code/alpha","gitRemoteIdentity":{"canonicalKey":"github.com/acme/alpha","remoteUrl":"https://github.com/acme/alpha.git"}},
  {"id":"r_foreign","displayName":"alpha","path":"/home/u/code/foreign-alpha","gitRemoteIdentity":{"canonicalKey":"github.com/other-owner/alpha","remoteUrl":"https://github.com/other-owner/alpha.git"}},
  {"id":"r_excl","displayName":"mirror-alpha","path":"/home/u/code/mirror-alpha","gitRemoteIdentity":{"canonicalKey":"github.com/acme/mirror-alpha","remoteUrl":"https://github.com/acme/mirror-alpha.git"}}
]}}
JSON
cat > "$FX8/wl-local.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-local","worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","instanceId":"inst-cm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/dev-sweeper","instanceId":"inst-dev-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/dev-sweeper","isMainWorktree":false,"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1"},
  {"id":"r_foreign::/home/u/plugly/workspaces/alpha/foreign-wt","instanceId":"inst-for-1","repo":"alpha","repoId":"r_foreign","path":"/home/u/plugly/workspaces/alpha/foreign-wt","isMainWorktree":false},
  {"id":"r_foreign::/home/u/code/foreign-alpha","instanceId":"inst-for-m","repo":"alpha","repoId":"r_foreign","path":"/home/u/code/foreign-alpha","isMainWorktree":true},
  {"id":"r_excl::/home/u/plugly/workspaces/mirror-alpha/excl-wt","instanceId":"inst-exc-1","repo":"mirror-alpha","repoId":"r_excl","path":"/home/u/plugly/workspaces/mirror-alpha/excl-wt","isMainWorktree":false}
]}}
JSON
cat > "$FX8/tl-local.json" <<'JSON'
{"ok":true,"result":{"terminals":[
  {"handle":"term_foreign_main","worktreeId":"r_foreign::/home/u/code/foreign-alpha","worktreePath":"/home/u/code/foreign-alpha","ptyId":"pty-fm","connected":true,"writable":true}
]}}
JSON
OUT="$(CM_ORPHAN_REPOS="alpha mirror-alpha" CM_EXCLUDE_REPOS="mirror-*" CM_PATH_MATCH="/workspaces/alpha/" run_check "$FX8")"; rc=$?
[ "$rc" -eq 0 ] && ok "foreign same-named repo and excluded repo ignored (exit 0)" || bad "canonical scope" "rc=$rc out=$OUT"
hasnt "foreign clone not flagged ORPHAN-WT" "foreign-wt"
hasnt "foreign main checkout not flagged ROOT-TERM" "term_foreign_main"
hasnt "excluded repo not flagged ORPHAN-WT" "excl-wt"

echo "--- 9. P1: cross-store parent matching requires unique (installationId, instanceId)"
FX9="$ROOT/fx9"; mkdir -p "$FX9"
cp "$FX1/hosts.json" "$FX9/hosts.json"
cp "$FX1/repos-local.json" "$FX9/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX9/repos-mac-1.json"
cp "$FX1/tl-local.json" "$FX9/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX9/tl-mac-1.json"
cp "$FX1/wl-mac-1.json" "$FX9/wl-mac-1.json"
cp "$FX1/show-"* "$FX9/"
# Parent recreated at the SAME workspaceKey / path with a NEW instanceId (inst-dev-v2 != inst-dev-1).
sed 's/"inst-dev-1"/"inst-dev-v2"/' "$FX1/wl-local.json" > "$FX9/wl-local.json"
OUT="$(run_check "$FX9")"; rc=$?
[ "$rc" -eq 1 ] && has "recreated parent (same key, new instanceId) rejected as MISSING-PARENT" "ORPHAN-WT mac-1 acme/beta/worker-1 (MISSING-PARENT)" || bad "stale instanceId" "rc=$rc out=$OUT"

# Same instanceId on a host with a DIFFERENT installationId must also fail.
FX9B="$ROOT/fx9b"; mkdir -p "$FX9B"
cp "$FX1/hosts.json" "$FX9B/hosts.json"
cp "$FX1/repos-local.json" "$FX9B/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX9B/repos-mac-1.json"
cp "$FX1/tl-local.json" "$FX9B/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX9B/tl-mac-1.json"
cp "$FX1/wl-mac-1.json" "$FX9B/wl-mac-1.json"
cp "$FX1/show-"* "$FX9B/"
sed 's/"inst-local"/"inst-local-reinstalled"/' "$FX1/wl-local.json" > "$FX9B/wl-local.json"
OUT="$(run_check "$FX9B")"; rc=$?
[ "$rc" -eq 1 ] && has "mismatched installationId (same instanceId) rejected as MISSING-PARENT" "ORPHAN-WT mac-1 acme/beta/worker-1 (MISSING-PARENT)" || bad "stale installationId" "rc=$rc out=$OUT"

echo "--- 10. P2: host list skips SSH targets and preserves environment names with spaces"
FX10="$ROOT/fx10"; mkdir -p "$FX10"
cat > "$FX10/hosts.json" <<'JSON'
{"ok":true,"result":{"hosts":[
  {"kind":"local","name":"this machine","id":"local"},
  {"kind":"ssh","name":"ssh box","id":"ssh-1"},
  {"kind":"environment","name":"Mac Studio","id":"env-mac-studio"}
]}}
JSON
cp "$FX1/repos-local.json" "$FX10/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX10/repos-Mac Studio.json"
cp "$FX1/wl-local.json" "$FX10/wl-local.json"
sed 's/"inst-mac-1"/"inst-mac-studio"/' "$FX1/wl-mac-1.json" > "$FX10/wl-Mac Studio.json"
cp "$FX1/tl-local.json" "$FX10/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX10/tl-Mac Studio.json"
cp "$FX1/show-"* "$FX10/"
OUT="$(run_check "$FX10")"; rc=$?
[ "$rc" -eq 0 ] && ok "SSH target skipped and spaced env name passes (exit 0)" || bad "hosts spaces/ssh" "rc=$rc out=$OUT"
if grep -qxF $'worktree ps\tMac Studio' "$FX10/env-calls.log" && ! grep -qF "ssh box" "$FX10/env-calls.log"; then
  ok "Mac Studio sent unsplit and ssh box never sent to --environment"
else
  bad "host list env calls" "$(cat "$FX10/env-calls.log")"
fi

echo "--- 11. P2: hostScope.omittedHostIds reports UNREACHABLE (exit 3)"
FX11="$ROOT/fx11"; mkdir -p "$FX11"
cp "$FX1/hosts.json" "$FX11/hosts.json"
cp "$FX1/repos-local.json" "$FX11/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX11/repos-mac-1.json"
cp "$FX1/wl-mac-1.json" "$FX11/wl-mac-1.json"
cp "$FX1/tl-local.json" "$FX11/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX11/tl-mac-1.json"
cp "$FX1/show-"* "$FX11/"
sed 's/"installationId":"inst-local",/"installationId":"inst-local","hostScope":{"hostIds":["local"],"omittedHostIds":["ssh:offline-box"]},/' "$FX1/wl-local.json" > "$FX11/wl-local.json"
OUT="$(run_check "$FX11")"; rc=$?
[ "$rc" -eq 3 ] && has "omitted ssh host in hostScope prints UNREACHABLE and exits 3" "UNREACHABLE local" || bad "omittedHostIds ssh" "rc=$rc out=$OUT"

# runtime:<known-env-id> in omittedHostIds (already queried directly) must NOT fail.
FX11B="$ROOT/fx11b"; mkdir -p "$FX11B"
cp "$FX1/hosts.json" "$FX11B/hosts.json"
cp "$FX1/repos-local.json" "$FX11B/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX11B/repos-mac-1.json"
cp "$FX1/wl-mac-1.json" "$FX11B/wl-mac-1.json"
cp "$FX1/tl-local.json" "$FX11B/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX11B/tl-mac-1.json"
cp "$FX1/show-"* "$FX11B/"
sed 's/"installationId":"inst-local",/"installationId":"inst-local","hostScope":{"hostIds":["local"],"omittedHostIds":["runtime:env-mac-1"]},/' "$FX1/wl-local.json" > "$FX11B/wl-local.json"
OUT="$(run_check "$FX11B")"; rc=$?
[ "$rc" -eq 0 ] && ok "runtime:<known-env-id> in hostScope.omittedHostIds does not false-fail" || bad "omittedHostIds runtime" "rc=$rc out=$OUT"

echo "--- 12. P2: folder workspaces (kind:folder / workspaceKind:folder-workspace / mergeRuntimeFolderWorkspace) not flagged"
FX12="$ROOT/fx12"; mkdir -p "$FX12"
cp "$FX1/hosts.json" "$FX12/hosts.json"
cp "$FX1/repos-mac-1.json" "$FX12/repos-mac-1.json"
cp "$FX1/wl-mac-1.json" "$FX12/wl-mac-1.json"
cp "$FX1/tl-mac-1.json" "$FX12/tl-mac-1.json"
cp "$FX1/show-"* "$FX12/"
cat > "$FX12/repos-local.json" <<'JSON'
{"ok":true,"result":{"repos":[
  {"id":"r1","displayName":"alpha","path":"/home/u/code/alpha","gitRemoteIdentity":{"canonicalKey":"github.com/acme/alpha","remoteUrl":"https://github.com/acme/alpha.git"}},
  {"id":"rf","displayName":"alpha","kind":"folder","path":"/home/u/notes/alpha-folder"}
]}}
JSON
cat > "$FX12/wl-local.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-local","worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","instanceId":"inst-cm-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/dev-sweeper","instanceId":"inst-dev-1","repoId":"r1","path":"/home/u/plugly/workspaces/alpha/dev-sweeper","isMainWorktree":false,"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1"},
  {"id":"rf::/home/u/notes/alpha-folder","instanceId":"inst-fld-1","repoId":"rf","path":"/home/u/notes/alpha-folder","branch":"","head":"","isMainWorktree":true},
  {"id":"folder:fw-1","instanceId":"fw-1","workspaceKind":"folder-workspace","repoId":"rf","path":"/home/u/notes/group-folder","branch":"","isMainWorktree":false}
]}}
JSON
cat > "$FX12/tl-local.json" <<'JSON'
{"ok":true,"result":{"terminals":[
  {"handle":"term_fld_1","worktreeId":"rf::/home/u/notes/alpha-folder","worktreePath":"/home/u/notes/alpha-folder","ptyId":"pty-f1","connected":true,"writable":true},
  {"handle":"term_fld_2","worktreeId":"folder:fw-1","worktreePath":"/home/u/notes/group-folder","ptyId":"pty-f2","connected":true,"writable":true}
]}}
JSON
OUT="$(run_check "$FX12")"; rc=$?
[ "$rc" -eq 0 ] && ok "folder workspaces never flagged ROOT-TERM or ORPHAN-WT (exit 0)" || bad "folder workspace" "rc=$rc out=$OUT"
hasnt "folder workspace not ROOT-TERM" "ROOT-TERM"
hasnt "folder workspace not ORPHAN-WT" "ORPHAN-WT"

echo "--- 13. P2: verdict:unverifiable terminal not counted live from stale connected/writable flags"
FX13="$ROOT/fx13"; mkdir -p "$FX13"
cp "$FX1/hosts.json" "$FX13/hosts.json"
cp "$FX1/repos-local.json" "$FX13/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX13/repos-mac-1.json"
cp "$FX1/wl-local.json" "$FX13/wl-local.json"
cp "$FX1/wl-mac-1.json" "$FX13/wl-mac-1.json"
cp "$FX1/tl-mac-1.json" "$FX13/tl-mac-1.json"
cp "$FX1/show-"* "$FX13/"
cat > "$FX13/tl-local.json" <<'JSON'
{"ok":true,"result":{"terminals":[
  {"handle":"term_unv","worktreeId":"r1::/home/u/code/alpha","worktreePath":"/home/u/code/alpha","ptyId":"pty-unv","verdict":"unverifiable","connected":true,"writable":true}
]}}
JSON
OUT="$(run_check "$FX13")"; rc=$?
[ "$rc" -eq 0 ] && ok "verdict:unverifiable terminal ignored (exit 0)" || bad "verdict unverifiable" "rc=$rc out=$OUT"
hasnt "verdict:unverifiable not flagged ROOT-TERM" "term_unv"

echo "--- 14. P2: multi-hop local edges walked before cross-store lookup"
FX14="$ROOT/fx14"; mkdir -p "$FX14"
cp "$FX1/hosts.json" "$FX14/hosts.json"
cp "$FX1/repos-local.json" "$FX14/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX14/repos-mac-1.json"
cp "$FX1/wl-local.json" "$FX14/wl-local.json"
cp "$FX1/tl-local.json" "$FX14/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX14/tl-mac-1.json"
cp "$FX1/show-"* "$FX14/"
# child -> (show) mid1 -> (list parentWorktreeId) mid2 -> (show crossStoreLineage) local/dev-sweeper -> alpha-cm-1
cat > "$FX14/wl-mac-1.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-mac-1","worktrees":[
  {"id":"r2::/Users/u/plugly/workspaces/beta/mid2","instanceId":"inst-mid2","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/mid2","isMainWorktree":false},
  {"id":"r2::/Users/u/plugly/workspaces/beta/mid1","instanceId":"inst-mid1","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/mid1","isMainWorktree":false,"parentWorktreeId":"r2::/Users/u/plugly/workspaces/beta/mid2"},
  {"id":"r2::/Users/u/plugly/workspaces/beta/child","instanceId":"inst-child","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/child","isMainWorktree":false}
]}}
JSON
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":"r2::/Users/u/plugly/workspaces/beta/mid1"}}}' > "$FX14/show-r2___Users_u_plugly_workspaces_beta_child.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":"r2::/Users/u/plugly/workspaces/beta/mid2"}}}' > "$FX14/show-r2___Users_u_plugly_workspaces_beta_mid1.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null,"crossStoreLineage":{"parent":{"installationId":"inst-local","workspaceKey":"worktree:r1::/home/u/plugly/workspaces/alpha/dev-sweeper","instanceId":"inst-dev-1"}}}}}' > "$FX14/show-r2___Users_u_plugly_workspaces_beta_mid2.json"
OUT="$(run_check "$FX14")"; rc=$?
[ "$rc" -eq 0 ] && ok "multi-hop local+cross-store chain resolves without BROKEN-CHAIN (exit 0)" || bad "multi-hop chain" "rc=$rc out=$OUT"

echo "--- 15. P2: CM_ORPHAN_BUDGET bounds overall runtime on hung shows (exit 3)"
FX15="$ROOT/fx15"; mkdir -p "$FX15"
cp "$FX1/hosts.json" "$FX15/hosts.json"
cp "$FX1/repos-local.json" "$FX15/repos-local.json"
cp "$FX1/repos-mac-1.json" "$FX15/repos-mac-1.json"
cp "$FX1/wl-local.json" "$FX15/wl-local.json"
cp "$FX1/tl-local.json" "$FX15/tl-local.json"
cp "$FX1/tl-mac-1.json" "$FX15/tl-mac-1.json"
cat > "$FX15/wl-mac-1.json" <<'JSON'
{"ok":true,"result":{"installationId":"inst-mac-1","worktrees":[
  {"id":"r2::/Users/u/plugly/workspaces/beta/w1","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/w1","isMainWorktree":false},
  {"id":"r2::/Users/u/plugly/workspaces/beta/w2","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/w2","isMainWorktree":false},
  {"id":"r2::/Users/u/plugly/workspaces/beta/w3","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/w3","isMainWorktree":false},
  {"id":"r2::/Users/u/plugly/workspaces/beta/w4","repoId":"r2","path":"/Users/u/plugly/workspaces/beta/w4","isMainWorktree":false}
]}}
JSON
t0=$(date +%s)
OUT="$(CM_ORPHAN_BUDGET=2 CM_HOST_TIMEOUT=1 STUB_SLEEP_SHOW_KEY="*" STUB_SLEEP_SHOW=2 run_check "$FX15")"; rc=$?
t1=$(date +%s)
[ "$rc" -eq 3 ] && has "overall budget expiry exits 3 with UNREACHABLE" "UNREACHABLE" || bad "budget exit" "rc=$rc out=$OUT"
[ "$((t1 - t0))" -le 6 ] && ok "overall budget bounded runtime ($((t1 - t0))s <= 6s)" || bad "budget runtime" "$((t1 - t0))s"

echo "--- 16. P1: remote spawn recipe in SKILL.md & lanes.md uses id:<id> + --parent-environment local, never active"
RECIPE="$(awk '/^## Spawn recipe/{f=1;next} f&&/^```bash/{g=1;next} g&&/^```/{exit} g{print}' "$SKILL/SKILL.md")"
if grep -q -- '--parent-environment local' <<<"$RECIPE" && grep -q -- '--parent-worktree "id:\$PARENT_ID"' <<<"$RECIPE" \
   && ! grep -E 'worktree create \$ENV' <<<"$RECIPE" | grep -q -- '--parent-worktree active'; then
  ok "SKILL.md Spawn recipe never passes --parent-worktree active on \$ENV and uses id:\$PARENT_ID + --parent-environment local"
else
  bad "SKILL.md Spawn recipe remote parent flags" "$RECIPE"
fi
if grep -q -- '--parent-environment local' "$SKILL/references/lanes.md"; then
  ok "references/lanes.md documents --parent-environment local for remote spawns"
else
  bad "references/lanes.md missing --parent-environment local"
fi

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
