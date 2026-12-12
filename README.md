# plugly-toolkit: Portable AI-Agent Skills & Configs

One canonical source. Many AI tools. Write a skill once, install it into
Claude Code, Codex, Copilot, Gemini, Hermes, nanoclaw, Amazon Q, Cursor,
Cline, Roo, or Clawdhub.

This repository is the **sole canonical home** for the skills, the legacy
`bootstrap.js` installer, and the catalog. It is consumed as an external
source by [`ainb`](https://github.com/stevengonsalvez/agents-in-a-box)
(the Rust unit manager) and is installable directly by any SKILL.md-aware
agent harness.

## Renamed from ainb-toolkit

This repository was `stevengonsalvez/ainb-toolkit`. GitHub redirects the old
URL, and the old names keep working:

| Old | New | What keeps working |
|---|---|---|
| `stevengonsalvez/ainb-toolkit` | `stevengonsalvez/plugly-toolkit` | old clone, apm and raw URLs redirect |
| marketplace id `ainb-toolkit` | `plugly-toolkit` | `bootstrap.js` keeps updating plugins already registered as `<plugin>@ainb-toolkit`; fresh machines install `<plugin>@plugly-toolkit` |
| `AINB_TOOLKIT_DIR` | `PLUGLY_TOOLKIT_DIR` | the old variable is still read; the checkout probe also tries `~/d/git/ainb-toolkit` |

`bootstrap.js` needs no action: a plugin registered as `<plugin>@ainb-toolkit` is
refreshed (`claude plugin marketplace update ainb-toolkit`) and updated in place,
and a failure exits non-zero so a rerun retries it. The script reads the plugin
registry first; one malformed registry entry (an odd id or scope) makes that read
fail, so the script cannot tell what is installed, installs and updates nothing,
and exits non-zero.
That fails safe: fix or remove the entry and rerun. To move a machine to the new
marketplace id yourself, keep the working copy until the new one is confirmed:

Run it as one chain, so a failure stops before anything is removed:

```bash
claude plugin marketplace add stevengonsalvez/plugly-toolkit \
  && claude plugin install godmode@plugly-toolkit \
  && LIST="$(claude plugin list --json)" \
  && printf '%s' "$LIST" | jq -es 'length == 1 and (.[0] | type == "array") and (.[0] | any(.[]; .id == "godmode@plugly-toolkit" and .enabled == true and .scope == "user"))' >/dev/null \
  && claude plugin uninstall godmode@ainb-toolkit
```

The old copy is only uninstalled after the new marketplace is registered, the new
plugin is installed, and the parsed registry shows that exact id enabled in the
user scope. The listing is captured first, so a call that prints valid output and then fails
does not pass either. Needs `jq`. If any step fails, the old
`godmode@ainb-toolkit` is still installed and keeps working: nothing was removed,
so fix the cause and rerun the chain, or keep using the old id with
`claude plugin marketplace update ainb-toolkit && claude plugin update godmode@ainb-toolkit`.
Never run the uninstall on its own first: a fresh
`claude plugin marketplace add stevengonsalvez/ainb-toolkit` now registers the
renamed manifest as `plugly-toolkit`, so the old id cannot be recreated once the
old copy is gone.

The `ainb` CLI, its `AINB_*` variables and the `test-ainb` skill belong to
[agents-in-a-box](https://github.com/stevengonsalvez/agents-in-a-box) and are
not renamed.

## Status

Active and experimental. The repository contains installable agent skills,
plugins, utilities, and a generated catalogue. Pin revisions for production
use, review external dependencies before installation, and run the checks
listed in [CONTRIBUTING.md](CONTRIBUTING.md) before submitting a change.

## Related repositories

| Repo | What it holds |
|---|---|
| **stevengonsalvez/plugly-toolkit** (this repo) | Canonical skills (`skills/`), agents (`agents/`), workflows, utilities, the `external-dependencies.yaml` manifest, the `bootstrap.js` legacy installer, and the generated `catalog.yaml`. |
| [stevengonsalvez/agents-in-a-box](https://github.com/stevengonsalvez/agents-in-a-box) | The `ainb` TUI/CLI unit manager (Rust). Installs/browses skills from this repo as a pinned external source, generates the enriched `catalog-index.json` release asset, and ships the `reflect` plugin + `reflect-kb` retrieval CLI. |

---

## Install with `ainb` (recommended)

`ainb` (from the agents-in-a-box repo) treats this repo as an external
skill provider and handles install / update / sync / drift across tool
home dirs:

```bash
# Browse this repo's curated catalog
ainb skill browse "" --catalog ainb

# Add this repo as a source, then install any skill
ainb source add gh:stevengonsalvez/plugly-toolkit
ainb skill install gh:stevengonsalvez/plugly-toolkit@main/skills/<name> --targets claude --yes

# Verify + sync changes back to this repo
ainb skill check
ainb skill sync --to-repo
```

See the agents-in-a-box repo for `ainb` install (homebrew tap or
`cargo install`).

---

## Install with `apm` (fleet hosts)

```bash
scripts/fleet-install.sh                  # skills + MCP via apm, plugins via native `claude plugin install`
scripts/fleet-install.sh --plugins apm    # everything through apm, one tool
scripts/fleet-install.sh --dry-run        # print what would run
```

Third-party entries in `apm/apm.yml` are pinned to a commit (`scripts/apm-pin.py` refreshes the pins from
`~/.apm/apm.lock.yaml` after an `apm install -g`); pinned is not reviewed, so read a skill before trusting it
with credentials (the Google Workspace, gogcli and cookie skills do touch them).

Skills deliberately not installed by apm, so a diff against a long-lived host shows them as extra: the NanoClaw
and OpenClaw sets (handled separately), plugin-owned skills (caveman, beads, higgsfield, cloudflare,
browser-harness; Orca's own skills ship with Orca), the plugly project skills, and the machine-local
`concertmaster`, `review-this` and `orca-model-fleet`. The fpl skills live in `stevengonsalvez/fpl`.

`apm/apm.yml` holds the skills and MCP servers for Claude and Codex; `apm/plugins.apm.yml` is the apm
alternative to the native plugin installs listed in `external-dependencies.yaml`. Use one plugin path per
host. apm can only relocate a hook written as `"${CLAUDE_PLUGIN_ROOT}/path"`, so a plugin whose hooks build
the root another way ships a generated `hooks/claude-codex-hooks.json` for apm (see
`plugins/godmode/scripts/gen-claude-codex-hooks.cjs`); the native runtimes keep reading `hooks/hooks.json`.

---

## Nix

The flattened `skills/` and `agents/` trees are exposed as Nix packages:

```nix
inputs.plugly-toolkit.url = "github:stevengonsalvez/plugly-toolkit";
# ...
skillsPkg = plugly-toolkit.packages.${system}.skills;   # $out/skills/<name>/...
agentsPkg = plugly-toolkit.packages.${system}.agents;   # $out/agents/<cat>/...
```

```bash
nix build github:stevengonsalvez/plugly-toolkit#skills
```

---

## Quick start (legacy `bootstrap.js`)

The node installer still works and deploys the full tree to a tool home:

```bash
npm install

# Interactive (picks tool from menu)
node bootstrap.js

# Non-interactive (one tool)
node bootstrap.js --tool=claude-code-4.5
node bootstrap.js --tool=codex
node bootstrap.js --tool=copilot
node bootstrap.js --tool=gemini

# Verify everything landed (read-only)
node bootstrap.js --tool=claude-code-4.5 --verify

# Install external deps (git-cloned skills, npx-skills, claude plugins)
bash ~/.claude/setup-external.sh
```

**Repeat for each target tool.** Each tool gets its own home directory
population (`~/.claude/`, `~/.codex/`, …). Hermes is special: it reads
from `~/.claude/skills/` via `skills.external_dirs`, so installing for
Claude transitively covers Hermes.

---

## Plugins (in-repo marketplace)

This repo is also a Claude Code plugin **marketplace**
(`.claude-plugin/marketplace.json`). Plugins live under `plugins/<name>/` and
install via the plugin CLI instead of the bootstrap skill sync (strangler
pattern: `skills/` stays bootstrap-synced; families migrate to plugins when
touched):

```bash
claude plugin marketplace add stevengonsalvez/plugly-toolkit
claude plugin install godmode@plugly-toolkit
```

First migrant: **godmode** (hook-enforced status publishing, cross-machine
sidecar sync on `refs/godmode/<slug>`, single-driver lease). Details:
`docs/godmode-plugin.md`. Updating own plugins: edit here, bump the version
(all three provider manifests together; `claude plugin update` delivers ONLY
on a version change, observed 2026-07-16), push, then
`claude plugin marketplace update <id>` then `claude plugin update <name>@<id>` on each machine, where `<id>` is the marketplace id you registered (`plugly-toolkit`, or `ainb-toolkit` on a machine not yet migrated).

## Repository layout

This repo is **flattened**: the canonical source trees live directly at
the repo root (there is no `packages/` wrapper). Everything here gets
distributed to tool home dirs on `bootstrap` (or installed individually
by `ainb`).

```
skills/                 91 skills: agent-invokable SKILL.md bundles
agents/                 16 agents across 5 categories
├── (root)              distinguished-engineer, web-search-researcher
├── engineering/        code-archaeologist, code-reviewer, docs, perf, security, test-engineer
├── meta/               agentmaker (create new agents)
├── swarm/              leader/worker primitives for multi-agent work
└── universal/          backend, frontend, superstar, deep-reasoner, fast-worker
utilities/
├── config/             Shared tool config templates
├── hooks/              Event hooks (session-start, pre-commit, etc.)
├── output-styles/      Custom output formatters
├── reflections/        Session reflection templates
└── utils/              Shell utility libraries
workflows/
├── single-agent/       Guided plan → implement → validate flows
└── multi-agent/        Swarm/DAG orchestration commands
knowledge/
└── docs-solutions-template/
```

Per-tool config trees (`claude-code-4.5/`, `codex/`, `copilot/`,
`gemini/`, `amazonq/`, `cursor/`, `cline/`, `roo/`, `clawdhub/`, …) and
the shared `general-rules/` also live at the repo root.

> The **reflect** Claude Code plugin and the **reflect-kb** retrieval CLI
> are NOT in this repo: they live in the
> [agents-in-a-box](https://github.com/stevengonsalvez/agents-in-a-box)
> monorepo (`plugins/reflect/` and `reflect-kb/`). `bootstrap.js` installs
> reflect-kb via `uv tool install` by cloning that monorepo; see the
> `installReflectKb()` function for details.

### Skills at a glance (91 total, grouped by purpose)

<details>
<summary><b>Planning & Workflow</b> (15)</summary>

`plan` · `plan-gh` · `plan-tdd` · `implement` · `validate` · `workflow` · `discuss` · `brainstorm` · `interview` · `critique` · `research` · `handover` · `prime` · `recover-sessions` · `make-a-goal`
</details>

<details>
<summary><b>Coding & GitHub</b> (13)</summary>

`coding-agent` · `spawn-agent` · `attach-agent-worktree` · `list-agent-worktrees` · `cleanup-agent-worktree` · `merge-agent-work` · `do-issues` · `gh-issue` · `make-github-issues` · `find-missing-tests` · `commit` · `sync-learnings` · `git-history-surgery`
</details>

<details>
<summary><b>Multi-agent / Swarm</b> (7)</summary>

`swarm-create` · `swarm-join` · `swarm-status` · `swarm-inbox` · `swarm-shutdown` · `swarm-orchestration` · `swarm-agent-troubleshooting`

> Read more: [Progressive subagents](https://stevengonsalvez.com/tools-tips/progressive-subagents), chaining agents without blowing the context budget.
</details>

<details>
<summary><b>Session & Learning</b> (8)</summary>

`session-info` · `session-metrics` · `session-summary` · `health-check` · `instincts` · `reflect` · `compound-docs` · `research-cache`
</details>

<details>
<summary><b>Testing</b> (5)</summary>

`expect-test` · `webapp-testing` · `browser-verify` · `test-driven-development` · `mobile-e2e-mcp`
</details>

<details>
<summary><b>Design & UI</b> (13)</summary>

`frontend-design` · `frontend-slides` · `liquid-glass` · `tui-style-guide` · `ui-ux-pro-max` · `react-components` · `stitch-design` · `stitch-loop` · `shadcn-ui` · `design-md` · `enhance-prompt` · `remotion` · `remotion-best-practices`
</details>

<details>
<summary><b>Dev infra & tooling</b> (12)</summary>

`tmux-monitor` · `tmux-status` · `start-local` · `start-ios` · `start-android` · `expose` · `plugins` · `oracle` · `debug-bridge` · `media-processing` · `standup` · `tmux-message`

> Read more: [oracle](https://stevengonsalvez.com/tools-tips/oracle), reaching for a second-opinion reasoning pass mid-task.
</details>

<details>
<summary><b>Security & Observability</b> (6)</summary>

`security-audit` (external, Cloudflare) · `security-scan` · `sentry-cli` · `posthog-replay-analysis` · `claude-langfuse` · `langfuse-setup`
</details>

<details>
<summary><b>Research & Knowledge</b> (4)</summary>

`crypto-research` · `nano-banana-pro` · `notebooklm` · `explain-to-me`
</details>

<details>
<summary><b>Productivity</b> (5)</summary>

`resume-formatter` · `ats-resume-matcher` · `retro-pdf` · `skill-creator` · `token-usage`
</details>

<details>
<summary><b>Meta / autonomous patterns</b> (5)</summary>

`autonomous-loops` · `agent-ops` · `cost-aware-pipeline` · `scrapling-official` · `fireworks-tech-graph`

> Read more: [The Token Optimisation Playbook](https://stevengonsalvez.com/blog/token-optimisation-playbook) and [Token Optimisation 101](https://stevengonsalvez.com/tools-tips/token-optimisation-101), the thinking behind `cost-aware-pipeline` and the token/burndown skills.
</details>

---

## External dependencies (`external-dependencies.yaml`)

Skills and plugins authored elsewhere, installed by bootstrap into each
tool's home dir. Sections in the manifest:

| Section | Install mechanism | Target |
|---|---|---|
| `bundled-skills` | (included in `skills/`) | copied by bootstrap |
| `agent-skills` | `git clone <repo>` | `~/.TOOL/skills/<name>/` |
| `claude-plugins` | `claude plugin marketplace install` | Claude plugin cache |
| `npx-skills` | `npx skills add <pkg> --yes` | `~/.agents/skills/` (then symlinked into tool dirs) |
| `nanoclaw-skills` | Synced from `stevengonsalvez/nanoclaw` container/skills/ | `~/.claude/skills/` (shared with claude-code-4.5) |
| `security-skills` | Installed into security-focused agents | tool-specific |
| `mcp-servers` | `claude mcp add` (user scope) | `~/.claude.json` |
| `mcporter-servers` | `mcporter.json` | `~/.mcporter/` |
| `marketplaces` | `claude plugin marketplace add` | Claude plugin cache |

> On why we lean on `mcporter` rather than piling on raw MCP servers, see [Why MCP is mostly the wrong abstraction](https://stevengonsalvez.com/blog/death-of-mcp).

### Key manifest flags

- **`applies-to: [claude, codex, copilot, gemini, hermes-agent, nanoclaw]`**: controls which tools install this entry
- **`catalog-only: true`**: listed for discoverability, never installed (useful for documenting alternatives)
- **`subpath: <dir>`**: repo has `SKILL.md` under a subdirectory; bootstrap extracts just that
- **`multi-subpath: <dir>`**: repo bundles multiple skills under `<dir>/<name>/SKILL.md`; bootstrap flattens each as a sibling install

### How bootstrap uses it

1. `node bootstrap.js --tool=X`: writes tool-specific files to `~/.TOOL/` and generates `~/.TOOL/setup-external.sh`
2. `bash ~/.TOOL/setup-external.sh`: executes the external-install commands (git clones, npx installs, plugin marketplace adds)
3. `--verify`: checks every applicable manifest entry has its `SKILL.md` at the expected path, reports per-tool parity and orphans

### Migrating `security-audit` (bundled to external)

`security-audit` is no longer bundled in `skills/`. It is Cloudflare's [security-audit-skill](https://github.com/cloudflare/security-audit-skill), pinned to one commit and installed through `external-dependencies.yaml` and `apm/apm.yml`. The `/security-audit` trigger is unchanged; the old single-file red/blue/auditor behaviour is not.

| Removed | Now |
|---|---|
| `--quick` (secrets + OWASP top 10) | Ask for the `quick` profile in the request (`standard` unless you ask otherwise; `deep` is available) |
| `--scope auth\|api\|data\|infra` | Name the paths or area in the request (recorded as `scope_paths`) |
| `--report` (report from last audit) | Every full run writes `REPORT.md`, `FINDINGS-DETAIL.md`, `NEEDS-VALIDATION.md` and `findings.json`; read those |
| `fix`, `fix critical` (apply verified patches) | No equivalent: source inspection is read-only. Apply fixes yourself from the report |

Machines that still have the old real directory at `~/.claude/skills/security-audit/` (a plain directory, not a symlink) keep running the old skill until it is replaced, and the install replaces it with no backup of its own. Do not rerun the full `node bootstrap.js` for this: on a home install it rewrites `~/.claude/CLAUDE.md` and can overwrite custom instructions. The blocks below need bash or zsh (process substitution) and GNU `find` (`-printf`) and `diff` (`--no-dereference`).

**1. Back up once, outside `skills/`** (a copy inside `skills/` would load as a second `security-audit`):

```bash
SK=~/.claude/skills/security-audit
BK=~/security-audit.old-$(date +%Y%m%d-%H%M%S)
meta() { find "$1" -printf '%m %u %g %y %l %P\n' | sort; }
if [ -d "$SK" ] && [ ! -L "$SK" ]; then
  cp -a "$SK" "$BK" \
    && diff -r --no-dereference "$SK" "$BK" \
    && diff <(meta "$SK") <(meta "$BK") \
    && touch "$BK.verified" && echo "backup OK: $BK" || echo "backup FAILED: stop here"
else
  echo "no real old directory at $SK (absent, or already a symlink): skip the backup"
fi
```

Continue only after `backup OK` or the skip message. `diff -r` proves file contents match; `meta` proves relative paths, modes, owners, types and link targets match (no sizes, totals or times). It does not prove ACLs or extended attributes.

**2. Install the pinned skill** (the `security-audit` `install:` line in `external-dependencies.yaml`, commit `c1c8a8c1471069fb0e188eeaff69b8e8db6564a8`):

```bash
npx skills add 'https://github.com/cloudflare/security-audit-skill#c1c8a8c1471069fb0e188eeaff69b8e8db6564a8' --skill security-audit -g -y -a claude-code codex github-copilot antigravity gemini-cli
```

**apm instead of npx:** plain `apm install` is project scope and does not restore a global skill. After step 1, move the old directory aside with `mv "$SK" ~/security-audit.moved-$(date +%Y%m%d-%H%M%S)`, then run `scripts/fleet-install.sh --plugins none` from the root of this checkout (it needs `apm`, `yq` and `jq`, copies `apm/apm.yml` to `~/.apm/apm.yml` and runs `apm install -g`). If it fails, fix the cause and rerun only `scripts/fleet-install.sh --plugins none`, never the step 1 block. That script can exit 0 even when `apm install -g` failed, so the next check is required.

**3. Check the new skill before calling the migration done.** It needs `SKILL.md` and the shipped `validate-findings.cjs` to be regular files (symlinks to regular files pass; a FIFO or other special file fails before `grep` can block on it), then looks for two markers from the pinned upstream `SKILL.md` that the old bundled skill lacks. A missing file or any `grep` error counts as failure:

```bash
if [ -f "${SK:?set SK as in step 1}/SKILL.md" ] && [ -f "$SK/validate-findings.cjs" ] && grep -qF 'validate-findings.cjs' "$SK/SKILL.md" && grep -qF 'validate-coverage-ledger.cjs' "$SK/SKILL.md"; then
  echo "new skill in place"
else
  echo "new skill NOT in place (missing, unreadable or still the old skill)"
fi
```

**Recovery:** if step 3 does not print `new skill in place`, restore the backup. Set `SK` and `BK` as in step 1 (the backup path from then). Nothing is moved unless a non-empty backup with its `$BK.verified` stamp (written by step 1, next to the backup) exists. The `mv` moves any existing path aside, including a dangling symlink; `cp -a` runs only once the path is absent, so a failed `mv` never nests the backup inside a leftover directory, and a failed copy is reported separately:

```bash
SK=${SK:?set SK as in step 1}; BK=${BK:?set BK to the step 1 backup path}
if [ -d "$BK" ] && [ -n "$(ls -A "$BK")" ] && [ -f "$BK.verified" ]; then
  { [ ! -e "$SK" ] && [ ! -L "$SK" ]; } || mv "$SK" ~/security-audit.failed-$(date +%Y%m%d-%H%M%S)
  { [ ! -e "$SK" ] && [ ! -L "$SK" ]; } && { cp -a "$BK" "$SK" || echo "restore copy FAILED"; } || echo "path still present: not restoring"
else
  echo "no verified backup at $BK (needs a non-empty directory and $BK.verified): nothing moved"
fi
```

---

## Supported tools

Run `bootstrap.js` with `--tool=<X>`:

| Tool key | Home dir | Notes |
|---|---|---|
| `claude-code-4.5` | `~/.claude/` | Primary. Plugins + npx-skills + agent-skills |
| `codex` | `~/.codex/` | AGENTS.md symlinked to claude-code-4.5/CLAUDE.md |
| `copilot` | `~/.copilot/` | GitHub Copilot CLI |
| `gemini` | `~/.gemini/` | Gemini CLI, project-scoped |
| `nanoclaw` | `~/.claude/` (shared) | Successor to OpenClaw, uses same Claude dir |
| `amazonq` | `PROJECT/.amazonq/rules/` | Project-scoped |
| `cursor` `cline` `roo` | `PROJECT/.<tool>/rules/` | Project-scoped rule files |
| `clawdhub` | workspace/skills/ | Clawdhub skill format |

---

## Workflow: add a new skill end-to-end

1. **Author**: create `skills/<name>/SKILL.md` with frontmatter `name`, `description`, and a matching body.
2. **Test locally**: copy to `~/.claude/skills/<name>/` and invoke via the skill harness. (Or just run `node bootstrap.js --tool=claude-code-4.5 --homeDir=$HOME` to reinstall.)
3. **Propagate**: `node bootstrap.js --tool=<each-target>` for every tool you care about. Or use `ainb skill install` per tool.
4. **Verify**: `node bootstrap.js --tool=<X> --verify` should report the skill present on every tool in its applies-to.
5. **Regenerate the catalog**: `bash bin/generate-catalog.sh` to refresh `catalog.yaml`.
6. **Commit**: canonical changes go in `skills/<name>/`.

For **externally-authored** skills (git clones), add an entry to
`external-dependencies.yaml` under `agent-skills:` and set `applies-to`
appropriately. Bootstrap will generate the `git clone` in each tool's
`setup-external.sh`.

---

## Spec-Driven Development (SDD)

Spec Kit integration drives a spec → plan → tasks workflow via slash
commands in Claude Code.

```bash
# Install SDD assets into a project (clones Spec Kit to a temp folder)
node bootstrap.js --sdd --targetFolder=<project>

# Then in Claude Code within the project:
/specify "Your feature"
/plan
/tasks
```

- `SPEC_KIT_REPO` / `SPEC_KIT_REF` env vars point to a fork/branch
- Artifacts land under `specs/<feature-branch>/` (spec.md, plan.md, research.md, data-model.md, contracts/, quickstart.md, tasks.md)
- Works on any `^[0-9]{3}-` feature branch

---

## References

- **Manifest**: [`external-dependencies.yaml`](external-dependencies.yaml)
- **Internal catalog**: [`catalog.yaml`](catalog.yaml), auto-generated filesystem-derived manifest of every skill, agent, workflow, and utility this repo owns (the "internal" set; anything installed but not listed here is external). Regenerate with `bash bin/generate-catalog.sh`.
- **Bootstrap source**: [`bootstrap.js`](bootstrap.js)
- **Unit manager (`ainb`)**: [stevengonsalvez/agents-in-a-box](https://github.com/stevengonsalvez/agents-in-a-box)
