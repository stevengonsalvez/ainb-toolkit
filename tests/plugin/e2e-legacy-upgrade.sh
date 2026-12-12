#!/usr/bin/env bash
# Sandbox-HOME proof of the marketplace rename upgrade with the REAL Claude CLI.
#
# Registers the pre-rename marketplace (`ainb-toolkit`, github source
# stevengonsalvez/ainb-toolkit) in a throwaway HOME, installs godmode from it,
# then publishes the renamed manifest (`plugly-toolkit`) with a newer godmode and
# runs the setup-external.sh that a full `node bootstrap.js` generated. Git
# traffic for the GitHub sources is rewritten to a local repository, so nothing
# touches the network or the real ~/.claude. Third-party plugin steps in the
# script are shimmed to no-ops; every call that names a toolkit marketplace, and
# `plugin list --json`, reaches the real CLI.
#
# Fails when the CLI is available and any scenario misbehaves. Skips only when
# claude, jq, git or node is not installed.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
for tool in claude jq git node; do
  command -v "$tool" >/dev/null 2>&1 || { echo "SKIP: $tool not available"; exit 0; }
done
REAL_CLAUDE="$(command -v claude)"

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
export GIT_CONFIG_NOSYSTEM=1
fail() { echo "FAIL: $*" >&2; exit 1; }

# --- local origin: legacy state, then renamed state with a newer godmode ---------
mkdir -p "$SB/src-legacy" "$SB/src-renamed"
git -C "$REPO_ROOT" archive HEAD | tar -x -C "$SB/src-legacy"
git -C "$REPO_ROOT" archive HEAD | tar -x -C "$SB/src-renamed"
jq '.name = "ainb-toolkit"' "$SB/src-legacy/.claude-plugin/marketplace.json" > "$SB/m.json" \
  && mv "$SB/m.json" "$SB/src-legacy/.claude-plugin/marketplace.json"
OLD_VER="$(jq -r .version "$SB/src-legacy/plugins/godmode/.claude-plugin/plugin.json")"
NEW_VER="9.9.9"
jq --arg v "$NEW_VER" '.version = $v' "$SB/src-renamed/plugins/godmode/.claude-plugin/plugin.json" > "$SB/p.json" \
  && mv "$SB/p.json" "$SB/src-renamed/plugins/godmode/.claude-plugin/plugin.json"

ORIGIN="$SB/origin.git"
git init -q --bare "$ORIGIN"
publish() { # publish <dir> <message>
  local work="$SB/work"; rm -rf "$work"; git clone -q "$ORIGIN" "$work" 2>/dev/null
  git -C "$work" checkout -q -B main
  find "$work" -mindepth 1 -maxdepth 1 -not -name .git -exec rm -rf {} +
  cp -R "$1"/. "$work"/
  git -C "$work" add -A
  git -C "$work" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q -m "$2"
  git -C "$work" push -q origin main:main
  git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
}

new_home() { # new_home <name>: fresh HOME whose GitHub sources resolve to the local origin
  export HOME="$SB/home-$1"; mkdir -p "$HOME"
  export CLAUDE_CONFIG_DIR="$HOME/.claude"
  for name in ainb-toolkit plugly-toolkit; do
    for url in "https://github.com/stevengonsalvez/$name.git" "https://github.com/stevengonsalvez/$name"; do
      git config --global --add "url.file://$ORIGIN.insteadOf" "$url"
    done
  done
}

make_shim() { # make_shim <mode>: ok | list-fails | update-fails
  mkdir -p "$SB/shim"
  cat > "$SB/shim/claude" <<SHIM
#!/usr/bin/env bash
case "\$*" in
  "plugin list --json") [ "$1" = list-fails ] && { echo "boom" >&2; exit 1; }; exec "$REAL_CLAUDE" "\$@" ;;
  *"plugin marketplace update"*toolkit*|*"plugin update"*toolkit*) [ "$1" = update-fails ] && { echo "boom" >&2; exit 1; }; exec "$REAL_CLAUDE" "\$@" ;;
  *toolkit*) exec "$REAL_CLAUDE" "\$@" ;;
  *) exit 0 ;;
esac
SHIM
  chmod +x "$SB/shim/claude"
}

generate_script() { # full bootstrap into $HOME, then keep the script through its plugin section
  (cd "$REPO_ROOT" && node bootstrap.js --tool=claude-code-4.5 --homeDir="$HOME" >/dev/null 2>&1) \
    || fail "bootstrap.js failed in sandbox HOME"
  local full="$HOME/.claude/setup-external.sh"
  [ -f "$full" ] || fail "bootstrap did not generate setup-external.sh"
  local marker; marker="$(grep -n 'Copying plugin skills' "$full" | head -1 | cut -d: -f1)"
  [ -n "$marker" ] || fail "plugin section marker missing"
  { head -n "$((marker - 1))" "$full"
    echo 'if [ "${PLUGIN_FAILURES:-0}" -ne 0 ]; then echo "ERROR: ${PLUGIN_FAILURES} plugin step(s) failed; rerun this script to retry" >&2; exit 1; fi'
  } > "$SB/setup-plugins.sh"
  grep -q 'PLUGIN_FAILURES' "$SB/setup-plugins.sh" || fail "failure gate missing from generated script"
}

run_setup() { # run_setup <mode>; echoes exit code, output in $SB/out.log
  make_shim "$1"
  set +e; PATH="$SB/shim:$PATH" bash "$SB/setup-plugins.sh" > "$SB/out.log" 2>&1; RC=$?; set -e
}

ids() { claude plugin list --json | jq -r '.[] | select(.scope != "session") | .id' ; }
version_of() { claude plugin list --json | jq -r --arg id "$1" '.[] | select(.id == $id) | .version'; }

# --- 1. legacy machine: godmode registered under ainb-toolkit -------------------
echo "== legacy machine upgrades in place =="
publish "$SB/src-legacy" "legacy manifest"
new_home legacy
claude plugin marketplace add stevengonsalvez/ainb-toolkit >/dev/null || fail "legacy marketplace add"
claude plugin install godmode@ainb-toolkit >/dev/null || fail "legacy install"
[ "$(version_of godmode@ainb-toolkit)" = "$OLD_VER" ] || fail "legacy version not $OLD_VER"
publish "$SB/src-renamed" "rename + newer godmode"
generate_script
run_setup ok
[ "$RC" = 0 ] || { cat "$SB/out.log"; fail "legacy upgrade exited $RC"; }
[ "$(version_of godmode@ainb-toolkit)" = "$NEW_VER" ] || fail "godmode did not update to $NEW_VER"
[ "$(ids | grep -c '^godmode@')" = 1 ] || { ids; fail "expected exactly one godmode registration"; }
ids | grep -qx 'godmode@plugly-toolkit' && fail "godmode registered a second time under plugly-toolkit"
ids | grep -qx 'illustration@plugly-toolkit' || fail "fresh plugin did not install under plugly-toolkit"
echo "PASS: godmode $OLD_VER -> $NEW_VER under ainb-toolkit, exactly one copy, new plugins under plugly-toolkit"

# --- 2. rerun is a no-op success -------------------------------------------------
run_setup ok
[ "$RC" = 0 ] || { cat "$SB/out.log"; fail "rerun exited $RC"; }
[ "$(ids | grep -c '^godmode@')" = 1 ] || fail "rerun duplicated godmode"
echo "PASS: rerun is idempotent"

# --- 3. fresh machine installs under the new id ---------------------------------
echo "== fresh machine =="
new_home fresh
generate_script
run_setup ok
[ "$RC" = 0 ] || { cat "$SB/out.log"; fail "fresh install exited $RC"; }
[ "$(version_of godmode@plugly-toolkit)" = "$NEW_VER" ] || fail "fresh godmode not installed under plugly-toolkit"
ids | grep -q '@ainb-toolkit' && fail "fresh machine got a legacy registration"
echo "PASS: fresh machine installs godmode@plugly-toolkit $NEW_VER"

# --- 4. unreadable registry is a failure, not a fresh install --------------------
echo "== unreadable registry =="
new_home blind
generate_script
run_setup list-fails
[ "$RC" != 0 ] || fail "unreadable registry exited 0"
grep -q 'cannot read the Claude plugin registry' "$SB/out.log" || fail "no registry error message"
[ -z "$(ids | grep '^godmode@' || true)" ] || fail "plugins installed despite unreadable registry"
echo "PASS: unreadable registry fails loudly and installs nothing"

# --- 5. a failed update is reported and a rerun repairs it -----------------------
echo "== failed update then retry =="
new_home retry
publish "$SB/src-legacy" "legacy manifest again"
claude plugin marketplace add stevengonsalvez/ainb-toolkit >/dev/null || fail "legacy marketplace add (retry)"
claude plugin install godmode@ainb-toolkit >/dev/null || fail "legacy install (retry)"
publish "$SB/src-renamed" "rename + newer godmode again"
generate_script
run_setup update-fails
[ "$RC" != 0 ] || fail "failed update exited 0"
grep -q 'did not update' "$SB/out.log" || fail "no update error message"
[ "$(version_of godmode@ainb-toolkit)" = "$OLD_VER" ] || fail "failed update changed the version"
run_setup ok
[ "$RC" = 0 ] || { cat "$SB/out.log"; fail "retry exited $RC"; }
[ "$(version_of godmode@ainb-toolkit)" = "$NEW_VER" ] || fail "retry did not update godmode"
echo "PASS: failure is reported (exit non-zero) and the rerun repairs it"

echo "E2E legacy upgrade: all green"
