#!/usr/bin/env bash
# Sandbox-HOME proof of the marketplace rename upgrade with the REAL Claude CLI.
#
# Registers the pre-rename marketplace (`ainb-toolkit`, github source
# stevengonsalvez/ainb-toolkit) in a throwaway HOME, installs EVERY plugin the
# marketplace ships from it, publishes the renamed manifest (`plugly-toolkit`)
# with newer versions, then runs the setup-external.sh that a full
# `node bootstrap.js` generated, INTACT (its own failure gate included).
#
# Isolation: git traffic for the GitHub sources is rewritten to a local
# repository, HOME and CLAUDE_CONFIG_DIR are throwaway, so nothing touches the
# network or the real config. Unrelated steps of the shipped script (third-party
# plugins, npx skills, unrelated git clones) go through shims that no-op; every
# claude call naming a toolkit marketplace, `plugin list --json`, and every git
# call for a toolkit URL reaches the real tool. `brag` is shipped as an external
# GitHub source in the manifest; the sandbox substitutes a local stand-in so it
# can be seeded offline.
#
# Fails when the CLI is available and any scenario misbehaves. Skips only when
# claude, jq, git or node is not installed.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
for tool in claude jq git node; do
  command -v "$tool" >/dev/null 2>&1 || { echo "SKIP: $tool not available"; exit 0; }
done
REAL_CLAUDE="$(command -v claude)"
REAL_GIT="$(command -v git)"

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
export GIT_CONFIG_NOSYSTEM=1
fail() { echo "FAIL: $*" >&2; exit 1; }

# --- sources: the real pre-rename revision, the renamed tree, newer releases ------
# PIN is the last main commit before the rename merged (#265; the rename itself is #264): its manifest, plugin sources and
# external dependencies are exactly what shipped under the old name.
PIN=1d58c802fa7de5fb1b9b531a435c7ba2775f9840
SRC="$SB/src"; mkdir -p "$SRC/legacy" "$SRC/renamed"
git -C "$REPO_ROOT" archive HEAD | tar -x -C "$SRC/renamed"
if git -C "$REPO_ROOT" cat-file -e "$PIN^{commit}" 2>/dev/null; then
  git -C "$REPO_ROOT" archive "$PIN" | tar -x -C "$SRC/legacy"
  echo "legacy tree: pinned pre-rename revision ${PIN:0:12}"
else
  echo "NOTE: $PIN is not in this clone (shallow?); falling back to a legacy tree rewritten from HEAD. Run git fetch --unshallow for the pinned run."
  git -C "$REPO_ROOT" archive HEAD | tar -x -C "$SRC/legacy"
  jq '.name = "ainb-toolkit"' "$SRC/legacy/.claude-plugin/marketplace.json" > "$SB/m.json" \
    && mv "$SB/m.json" "$SRC/legacy/.claude-plugin/marketplace.json" || fail "legacy manifest rewrite"
fi
[ "$(jq -r .name "$SRC/legacy/.claude-plugin/marketplace.json")" = ainb-toolkit ] || fail "legacy marketplace is not named ainb-toolkit"
PLUGINS="$(jq -r '.plugins[].name' "$SRC/legacy/.claude-plugin/marketplace.json")" || fail "cannot list the legacy plugins"
[ "$(echo "$PLUGINS" | wc -l)" -ge 6 ] || fail "expected the six shipped plugins, got: $PLUGINS"

# brag ships from an external GitHub repo. Mirror the REAL one locally when it is reachable;
# otherwise substitute a stand-in (and say so) so the run still works offline.
BRAG_REAL=0
TIMEOUT="$(command -v timeout || command -v gtimeout || true)"
if ${TIMEOUT:+"$TIMEOUT" 90} git clone -q --mirror https://github.com/latent-spaces/brag.git "$SB/brag.git" 2>/dev/null; then
  BRAG_REAL=1
  echo "brag: mirroring the real external source"
else
  echo "NOTE: latent-spaces/brag is unreachable; using a local stand-in for brag"
  for tree in legacy renamed; do
    mkdir -p "$SRC/$tree/plugins/brag/.claude-plugin"
    echo '{"name":"brag","version":"0.3.0","description":"sandbox stand-in for the external brag plugin"}' \
      > "$SRC/$tree/plugins/brag/.claude-plugin/plugin.json" || fail "brag stand-in"
    manifest="$SRC/$tree/.claude-plugin/marketplace.json"
    # Slurped: exactly one top-level object, and exactly one brag entry inside it.
    jq -es 'length == 1 and (.[0] | type == "object") and ([.[0].plugins[] | select(.name == "brag")] | length == 1)' "$manifest" >/dev/null \
      || fail "the $tree manifest must be one object listing exactly one brag entry before the stand-in rewrite"
    jq '(.plugins[] | select(.name == "brag") | .source) = "./plugins/brag"' "$manifest" \
      > "$SB/m.json" && mv "$SB/m.json" "$manifest" || fail "brag manifest rewrite"
    jq -es 'length == 1 and ([.[0].plugins[] | select(.name == "brag") | .source] == ["./plugins/brag"])' "$manifest" >/dev/null \
      || fail "the $tree brag source was not rewritten to the stand-in"
  done
fi

set_versions() { # set_versions <tree> <version>: every locally shipped plugin manifest
  local plugin file
  for plugin in $PLUGINS; do
    for file in "$1/plugins/$plugin/.claude-plugin/plugin.json" "$1/plugins/$plugin/plugin.json"; do
      if [ -f "$file" ]; then
        jq --arg v "$2" '.version = $v' "$file" > "$SB/p.json" && mv "$SB/p.json" "$file" || return 1
      fi
    done
  done
  return 0   # an optional manifest being absent is not a failure
}
set_versions "$SRC/renamed" 9.9.9 || fail "version rewrite"
# the version a plugin must report after the upgrade: the real brag is not versioned by this repo
expected_version() { if [ "$1" = brag ] && [ "$BRAG_REAL" = 1 ]; then cat "$SB/oldver/brag"; else echo "${2:-9.9.9}"; fi; }

ORIGIN="$SB/origin.git"
git init -q --bare "$ORIGIN"
publish() { # publish <tree> <message>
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
  local name url
  # the local mirrors must serve a pinned commit by SHA, like github.com does
  git config --global uploadpack.allowAnySHA1InWant true
  if [ "$BRAG_REAL" = 1 ]; then
    for url in https://github.com/latent-spaces/brag.git https://github.com/latent-spaces/brag; do
      git config --global --add "url.file://$SB/brag.git.insteadOf" "$url"
    done
  fi
  for name in ainb-toolkit plugly-toolkit; do
    for url in "https://github.com/stevengonsalvez/$name.git" "https://github.com/stevengonsalvez/$name"; do
      git config --global --add "url.file://$ORIGIN.insteadOf" "$url"
    done
  done
}

make_shims() { # make_shims <mode>: ok | list-fails | list-malformed | list-empty | list-badscope | list-blankid | probe-fails | probe-exit3 | probe-silent | refresh-fails | update-fails
  mkdir -p "$SB/shim"
  cat > "$SB/shim/claude" <<SHIM
#!/usr/bin/env bash
mode="$1"
case "\$*" in
  "plugin list --json")
    [ "\$mode" = list-fails ] && { echo "boom" >&2; exit 1; }
    [ "\$mode" = list-malformed ] && { echo '[{"name":"godmode","scope":"user"}]'; exit 0; }
    [ "\$mode" = list-empty ] && { echo '[{"id":"","scope":""}]'; exit 0; }
    [ "\$mode" = list-badscope ] && { echo '[{"id":"godmode@plugly-toolkit","scope":"weird"}]'; exit 0; }
    [ "\$mode" = list-blankid ] && { echo '[{"id":" ","scope":"user"}]'; exit 0; }
    exec "$REAL_CLAUDE" "\$@" ;;
  *"plugin marketplace update"*toolkit*)
    [ "\$mode" = refresh-fails ] && { echo "boom" >&2; exit 1; }
    exec "$REAL_CLAUDE" "\$@" ;;
  *"plugin update"*toolkit*)
    [ "\$mode" = update-fails ] && { echo "boom" >&2; exit 1; }
    exec "$REAL_CLAUDE" "\$@" ;;
  *toolkit*) exec "$REAL_CLAUDE" "\$@" ;;
  *) exit 0 ;;
esac
SHIM
  cat > "$SB/shim/npx" <<'SHIM'
#!/usr/bin/env bash
exit 0
SHIM
  cat > "$SB/shim/git" <<SHIM
#!/usr/bin/env bash
case " \$* " in *" clone "*) case "\$*" in *toolkit*|*latent-spaces/brag*) ;; *) exit 0 ;; esac ;; esac   # toolkit and brag clones are real; unrelated ones no-op
exec "$REAL_GIT" "\$@"
SHIM
  # the registry probe is the only inline `node -e` in the script; make it crash
  REAL_NODE="$(command -v node)"
  cat > "$SB/shim/node" <<SHIM
#!/usr/bin/env bash
if [ "\${1:-}" = "-e" ]; then
  case "$1" in
    probe-fails) exit 1 ;;     # the probe crashes
    probe-exit3) exit 3 ;;     # a launcher that reports "absent" without running the probe
    probe-silent) exit 0 ;;    # exits cleanly but prints nothing
  esac
fi
exec "$REAL_NODE" "\$@"
SHIM
  chmod +x "$SB/shim/claude" "$SB/shim/npx" "$SB/shim/git" "$SB/shim/node"
}

generate_script() { # a full bootstrap into the sandbox HOME; the shipped script is used unmodified
  (cd "$REPO_ROOT" && node bootstrap.js --tool=claude-code-4.5 --homeDir="$HOME" >/dev/null 2>&1) \
    || fail "bootstrap.js failed in sandbox HOME"
  SCRIPT="$HOME/.claude/setup-external.sh"
  [ -f "$SCRIPT" ] || fail "bootstrap did not generate setup-external.sh"
  grep -q 'PLUGIN_FAILURES' "$SCRIPT" || fail "shipped script has no failure gate"
}

run_setup() { # run_setup <mode>; sets RC, output in $SB/out.log
  make_shims "$1"
  set +e; PATH="$SB/shim:$PATH" bash "$SCRIPT" > "$SB/out.log" 2>&1; RC=$?; set -e
}

registry() { REG="$(claude plugin list --json)" || fail "claude plugin list --json failed"; }
count_of() { registry; jq -r --arg p "$1" '[.[] | select((.id | split("@")[0]) == $p and .scope != "session")] | length' <<<"$REG"; }
field_of() { registry; jq -r --arg id "$1" --arg f "$2" '.[] | select(.id == $id) | .[$f]' <<<"$REG"; }

# --- 1. legacy machine: every shipped plugin registered under ainb-toolkit -------
echo "== legacy machine: all shipped plugins upgrade in place =="
publish "$SRC/legacy" "legacy manifest"
new_home legacy
claude plugin marketplace add stevengonsalvez/ainb-toolkit >/dev/null || fail "legacy marketplace add"
mkdir -p "$SB/oldver"   # no associative arrays: macOS ships Bash 3.2
for plugin in $PLUGINS; do
  claude plugin install "$plugin@ainb-toolkit" >/dev/null || fail "legacy install of $plugin"
  field_of "$plugin@ainb-toolkit" version > "$SB/oldver/$plugin"
  [ "$(cat "$SB/oldver/$plugin")" != 9.9.9 ] || fail "$plugin legacy version is already the new one"
done
# A fresh claude session (a zero-cost local command) reports which plugins it actually loaded.
loaded_plugins() { # one "source|version" line per plugin the session loaded; non-zero if the session fails
  local out lines
  # The claude status is checked on its own: a pipe would hide it behind jq's.
  out="$(cd "$HOME" && ${TIMEOUT:+"$TIMEOUT" 60} claude -p "/reload-plugins" --output-format stream-json --verbose 2>/dev/null)" \
    || { echo "FAIL: a fresh claude session exited non-zero" >&2; return 1; }
  lines="$(printf '%s\n' "$out" | jq -r 'select(.type == "system" and .subtype == "init") | .plugins[] | "\(.source)|\(.version // "")"')" \
    || { echo "FAIL: the fresh session's output could not be parsed" >&2; return 1; }
  [ -n "$lines" ] || { echo "FAIL: the fresh session reported no loaded plugins" >&2; return 1; }
  printf '%s\n' "$lines"
}
BEFORE="$(loaded_plugins)" || fail "a fresh claude session did not report its loaded plugins before the upgrade"
for plugin in $PLUGINS; do
  grep -Fqx "$plugin@ainb-toolkit|$(cat "$SB/oldver/$plugin")" <<<"$BEFORE" || fail "$plugin is not loaded by a fresh session before the upgrade"
done
publish "$SRC/renamed" "rename + newer plugins"
generate_script
run_setup ok
[ "$RC" = 0 ] || { cat "$SB/out.log"; fail "legacy upgrade exited $RC"; }
LOADED="$(loaded_plugins)" || fail "a fresh claude session did not report its loaded plugins after the upgrade"
for plugin in $PLUGINS; do
  WANT="$(expected_version "$plugin")"
  [ "$(field_of "$plugin@ainb-toolkit" version)" = "$WANT" ] || fail "$plugin did not update from $(cat "$SB/oldver/$plugin") to $WANT"
  [ "$(field_of "$plugin@ainb-toolkit" enabled)" = true ] || fail "$plugin is not enabled after the upgrade"
  [ "$(count_of "$plugin")" = 1 ] || { echo "$REG" | jq -c '.[].id'; fail "$plugin is registered $(count_of "$plugin") times"; }
  claude plugin details "$plugin@ainb-toolkit" >/dev/null 2>&1 || fail "$plugin does not load after the upgrade"
  grep -Fqx "$plugin@ainb-toolkit|$WANT" <<<"$LOADED" || { echo "$LOADED"; fail "a fresh session did not load $plugin $WANT"; }
  echo "  ok $plugin $(cat "$SB/oldver/$plugin") -> $WANT, enabled, loaded by a fresh session, one registration"
done
echo "PASS: all $(echo "$PLUGINS" | wc -l | tr -d ' ') shipped plugins upgraded under ainb-toolkit"

# --- 2. rerun is a no-op success -------------------------------------------------
run_setup ok
[ "$RC" = 0 ] || { cat "$SB/out.log"; fail "rerun exited $RC"; }
for plugin in $PLUGINS; do [ "$(count_of "$plugin")" = 1 ] || fail "rerun duplicated $plugin"; done
echo "PASS: rerun is idempotent"

# --- 3. fresh machine installs the listed plugins under the new id ----------------
echo "== fresh machine =="
new_home fresh
generate_script
run_setup ok
[ "$RC" = 0 ] || { cat "$SB/out.log"; fail "fresh install exited $RC"; }
for plugin in godmode caveman-stats illustration; do
  [ "$(field_of "$plugin@plugly-toolkit" version)" = 9.9.9 ] || fail "$plugin not installed under plugly-toolkit"
done
for plugin in orchestrate demo brag; do
  [ "$(count_of "$plugin")" = 0 ] || fail "$plugin was installed by a script that only updates it"
done
registry; jq -e 'any(.[]; .id | endswith("@ainb-toolkit"))' <<<"$REG" >/dev/null && fail "fresh machine got a legacy registration"
echo "PASS: fresh machine installs godmode, caveman-stats, illustration under plugly-toolkit only"

# --- 4. already-migrated machine receives a second release -------------------------
echo "== second release under the new id =="
set_versions "$SRC/renamed" 9.9.10
publish "$SRC/renamed" "second release"
run_setup ok
[ "$RC" = 0 ] || { cat "$SB/out.log"; fail "second release run exited $RC"; }
for plugin in godmode caveman-stats illustration; do
  [ "$(field_of "$plugin@plugly-toolkit" version)" = 9.9.10 ] || fail "$plugin did not receive the second release"
  [ "$(count_of "$plugin")" = 1 ] || fail "$plugin duplicated by the second release"
done
echo "PASS: an already-migrated machine updates to the next release"
set_versions "$SRC/renamed" 9.9.9; publish "$SRC/renamed" "back to the first renamed release"

# --- 5. registry failures are failures, not fresh installs -------------------------
for mode in list-fails list-malformed list-empty list-badscope list-blankid probe-fails probe-exit3 probe-silent; do
  echo "== registry $mode =="
  new_home "blind-$mode"
  generate_script
  run_setup "$mode"
  [ "$RC" != 0 ] || fail "$mode exited 0"
  grep -q 'cannot read the Claude plugin registry\|cannot tell whether' "$SB/out.log" || { cat "$SB/out.log"; fail "$mode: no registry error message"; }
  [ "$(count_of godmode)" = 0 ] || fail "$mode: godmode installed despite an unusable registry"
  echo "PASS: $mode fails loudly and installs nothing"
done

# --- 6. a failed refresh, then a failed update after a successful refresh, then a repair
echo "== failed refresh, failed update, then retry =="
new_home retry
publish "$SRC/legacy" "legacy manifest again"
claude plugin marketplace add stevengonsalvez/ainb-toolkit >/dev/null || fail "legacy marketplace add (retry)"
claude plugin install godmode@ainb-toolkit >/dev/null || fail "legacy install (retry)"
OLD="$(field_of godmode@ainb-toolkit version)"
publish "$SRC/renamed" "renamed again"
generate_script
for mode in refresh-fails update-fails; do
  run_setup "$mode"
  [ "$RC" != 0 ] || fail "$mode exited 0"
  case "$mode" in
    refresh-fails) grep -q 'did not refresh' "$SB/out.log" || { cat "$SB/out.log"; fail "no refresh error message"; } ;;
    update-fails)  grep -q 'did not update' "$SB/out.log" || { cat "$SB/out.log"; fail "no update error message"; } ;;
  esac
  grep -q 'claude plugin uninstall' "$SB/out.log" && fail "recovery advice still tells users to uninstall first"
  [ "$(field_of godmode@ainb-toolkit version)" = "$OLD" ] || fail "$mode changed the version"
  echo "PASS: $mode is reported (exit non-zero) and the old copy is untouched"
done
run_setup ok
[ "$RC" = 0 ] || { cat "$SB/out.log"; fail "retry exited $RC"; }
[ "$(field_of godmode@ainb-toolkit version)" = 9.9.9 ] || fail "retry did not update godmode"
echo "PASS: the rerun repairs it"

echo "E2E legacy upgrade: all green"
