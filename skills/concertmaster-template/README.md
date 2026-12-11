# concertmaster-template

A project-agnostic copy of the **concertmaster** fleet-orchestrator skill, the
runbook generalised from a production project's agent fleet. One Claude session (the
concertmaster) owns every worktree, agent session and PR for one GitHub org
across every Plugly host: it discovers and classifies sessions, spawns standing
lane leads and single-task workers, drives PRs through a strict merge gate,
ships in deploy windows, keeps hosts clean, and reports to one human owner. It
never writes code.

Everything that varied per project is now a key in `config.yaml`. The runbook
(`SKILL.md`), the lane briefs (`references/lanes.md`) and the scripts read
those keys; nothing in them names an org, repo, host, person or chat.

```text
┌──────────────┐ copy  ┌──────────────────────────────┐ fill  ┌─────────────┐
│ this template│──────▶│ <repo>/.agents/skills/       │──────▶│ config.yaml │
│              │       │   concertmaster/             │       │ (per proj)  │
└──────────────┘       └──────────────┬───────────────┘       └─────────────┘
                                      │ scripts/lib.sh reads config via yq
                                      ▼
                          discover, classify, teardown, resume, intake, ...
```

## Layout

| path | what |
|---|---|
| `SKILL.md` | the runbook: tick, state machine, lanes, merge gate, deploy windows, retire vs teardown, first boot, edge cases, messaging, reporting |
| `config.example.yaml` | every per-project key, commented; `[script]` marks keys the scripts read |
| `references/lanes.md` | brief templates with `{{placeholders}}` and a placeholder-to-config map |
| `references/overlay.md` | the project overlay contract: hook points, `references/project-local.md` format, overlay versus toolkit PR |
| `references/ledger.md` | ledger, roster and outbox schema |
| `references/input-contract.md` | the typed input boundary (`cm.input/v1`): roles, rules, field dictionary, decisions, numbers, migration manifest, what is not in it yet |
| `references/intake.md` | chat intake procedure; wacli is one adapter |
| `references/resume.md` | restart recovery |
| `references/hooks-install.md` | optional telemetry hooks |
| `references/boot-sweep.md`, `references/runtime-check.md`, `references/systemd/` | re-arm lanes after a host restart or a Plugly runtime restart; unit and timer files for the boot sweep, CI queue alert and credential check (`@USER@` and `@HOME@` tokens) |
| `references/ci-capacity.md` | CI queue alert, the GitHub API budget rule and the shared-token budget |
| `references/recovery.md` | off-host backup of the control plane (`scripts/backup-offhost.sh`), the stale-backup alarm, the nightly cron line and the restore onto a fresh host |
| `references/credentials.md`, `references/credentials-index.seed.json` | credential index (names only) and the weekly validity check |
| `references/prompt-stalls.md` | the never-run-`rm` rule, the pane scan (`pane-stalls.sh`), the rm-guard hook, the SendMessage guard hook and an optional allowlist |
| `references/lessons-log.md`, `references/lessons-rejected.md` | empty SEEDS of the lessons loop's merged log and blocklist; copy them to the project-owned paths (`lessons.log_file`, `lessons.rejected_file`, default `local/`) because a sync overwrites `references/` |
| `references/away-timeout.md` | the away timeout (hard rule 16) and `scripts/ask-timeout.sh`: which asks may get an independent verdict |
| `references/drive-ladder.md` | the drive ladder (`scripts/stall.sh`): nudge, restart, verdict for a lane, PR or ask with no progress; what never ladders and which ledger asks it may drive |
| `references/queue.md` | the work queue: add, grant under caps, mark, audit (`scripts/queue.sh`, `scripts/queue-audit.sh`) |
| `references/lane-health.md` | lane health: per host the live agent processes, panes and host events against the ledger, seven status words, stop causes, the one auto-resume, unknown-worker sleep, the four alerts, and lead sleep (`scripts/lane-health.sh`) |
| `references/account-switch.md` | weekly usage rule: record the figure per host every tick, switch the `role: general` hosts to an account under 75% by identity with one script that arms its cleanup before the token export is written, and the separate leftover check |
| `companions/dev-flow.md` | generic copy of the dev-flow skill the dev-sweeper runs |
| `companions/cm-status.md` | the `/cm-status` companion skill: the plain-words fleet view (`scripts/cm-status.sh`); link or copy to `.agents/skills/cm-status/SKILL.md` (a relative link keeps one text and loads in every worktree) |
| `scripts/` | bash + jq (+ yq) scripts, `lib.sh` holds the config loader. Fleet jobs: `boot-sweep.sh`, `runtime-check.sh`, `ci-queue-alert.sh`, `cred-check.sh`, `backup-offhost.sh` (nightly off-host copy of the ledger, after the secret scan), `backup-stale.sh` (tick check: alerts when no backup finished within `backup.max_age_hours`), `scan-secrets.sh`, `hooks/rm-guard-hook.sh` (denies an unguarded `rm -r` path and a raw `plugly worktree rm`; removal goes through `teardown.sh`). Ledger helpers: `asks.sh` (owner asks), `followups.sh` (follow-ups, child adoption, escalation of old ones to issues, `for-worktree` listing), `teardown.sh` (also lead mode with `--owner`: a cross-host rival-claim scan, and `--allow-no-pr` for a child with no PR on its own `cm:retire` request), `salv3.sh` (salvage on a remote host, also lists the worktree's open follow-ups), `ledger-guard.sh` (refuses a ledger of another project). Fleet census: `discover.sh` collects remote git state through Plugly then ssh, `classify.sh --census` prints the census line (`orphans N, unknown-git N, dirty N (target 0)`). It also lists running local database stacks that no live worktree names (`supabase-stacks: orphans N`), and `teardown.sh --apply` stops a worktree's leftover codex processes by exact pid and its own local database stack by project id. Lane health: `lane-health.sh` (every tick `--all --act`, every lead loop `--lead <id> --act --line`: one word per session, the cause of a stop, one verified auto-resume, unknown-worker sleep, alerts once per event, and `sleep` / `wake` for a lead; `references/lane-health.md`) and `cm-status.sh` (the read-only `/cm-status` view). Fleet state and self-improvement: `fleet-state.sh` (the shared `cm:state` freeze line and its check), `pane-stalls.sh` (agent panes sitting on a permission prompt), `stall.sh` (the drive ladder over lanes, PRs and asks with no progress; shares `ask-deny.sh` with `ask-timeout.sh`), `lessons-recon.sh` (the daily lessons recon over `cm:lesson` lines), `skill-sync.sh` (manual preview of the worktree sync). Ticket and capacity (hard rule 30): `spawn-guard.sh` (no ticket, no spawn: the first line of the spawn recipe), `unlinked-worktrees.sh` (live worktrees with no linked issue, every tick), `capacity-check.sh` (agent terminals per host against its cap; lists safe teardown candidates, removes nothing), `orphan-check.sh` (session hierarchy check: flags unparented worktrees and live shells in repo main checkouts), and `cm-worktree-sync.sh` (holds the concertmaster worktree level with its remote at boot and every tick, with a guarded stale-lock rule). Cross-host handoff: `handoff.sh` (`share` a file through Plugly's `artifacts share` and print the link, after a host-local path lint and a secret scan; `check` lints a brief for paths a reader on another host cannot open). Shared helpers: `secret-shape.sh`, `fleet-read.sh`, `comment-segs.jq`, `claims.jq` (the comment-claim reader of `classify.sh` and `teardown.sh`), `lesson-parse.jq`. `sync-from-toolkit.sh` updates a project's copy |
| `scripts/test/` | hermetic tests, run against `scripts/test/fixtures/config.test.yaml`. Census and guard: `census-line.sh`, `classify-other-project.sh`, `teardown-gates.sh`, `teardown-owner.sh` (lead mode: rival scan, no-PR retirement), `census-untracked.sh`, `census-remote-git.sh` (stubbed plugly and ssh, `fixtures/census-harness.sh`), `census-supabase.sh` (stubbed docker and ssh: orphan stacks, incomplete checks), `teardown-supabase.sh` and `teardown-codex-procs.sh` (stubbed docker, supabase and fake processes), `ledger-guard.sh`, `orphan-check.sh` (session hierarchy orphan and root-terminal checks). Lane health: `lane-health.sh` (stubbed plugly, ssh and host tools over a fake `/proc`: each status word, the stop causes, auto-resume once, settle, lead sleep and the teardown refusal, unknown-worker sleep, duplicates, alerts, cm-status, digest). Deploy guard: `deploy-migration-check.sh` (a throwaway fixture git repo per case: timeout values, the BEGIN/COMMIT shape, hidden timeout changes, the exception line, a run from a subdirectory; run it under each awk the host has). Fleet state and loop: `abrupt-duplicate.sh`, `fleet-state.sh`, `fleet-read.sh` (`repo_not_found` host proofs), `pane-stalls.sh`, `stall.sh`, `stall-fuzz.sh`, `ask-timeout-fuzz.sh`, `digest-report-shape.sh`, `digest-fuzz.sh` (mutation tests over the maximal bases `stall-base.sh`, `digest-base.sh` and `ask-timeout-base.sh`, with the field inventories in `fixtures/*-fields.tsv`), `field-reads.sh` (every field the stall, digest and ask-timeout programs read is in an inventory or an allowlist; every other script or `*.jq` that reads the ledger is listed in `fixtures/ledger-readers.tsv`, and each read of standing, freeze or a state, issue or project with a default is typed or on `fixtures/protective-read-allow.tsv`), `lessons-recon.sh`, `skill-sync.sh`, `spawn-guard.sh`, `unlinked-worktrees.sh`, `capacity-check.sh`, `cm-worktree-sync.sh` (real git in a temp dir: the lock, dirty, diverged and in-progress cases, an installed copy found by name), `wt-dedupe.sh`, `handoff.sh` (stubbed Plugly CLI: `share` and `check`), `no-bare-plugly.sh` (guard: every CLI call in a script goes through `cm_cli`; a bare `plugly`, `plugly-dev` or `plugly-ide` command fails it), `cli-argv.sh` (a stub CLI records the argv under `cli: plugly`; an unknown `cli` fails closed), `cli-schema.sh` (read-only check that the CLI answers with the JSON fields the scripts read), `tick-contract.sh` (a lint of SKILL.md), `input-dupkeys.sh` (the repeated-key scan `jdupkeys` and `cm_input_dupkeys`), `schema-version.sh` (`cm_ledger_schema_version`), `input-types.sh` (the worker state lists and the closed type table of a worker row in `lib.sh`), `input-view.sh`, `input-parity.sh` and `input-matrix.sh` (the typed view and its decisions, `scripts/input-view.jq`), `input-migrate.sh` (the dry-run manifest `scripts/input-migrate-manifest.sh`), `input-gate.sh` (the hard cases of the view, the decisions and the manifest). Gates and state: `parity.sh` (names only, no value in the output), `ready-gate.sh` (a red check or a missing receipt refuses), `ready-gate-hook.sh`, `go-line-hook.sh`, `state.sh` (rotation, a missing path refused), `rules-lint.sh`, `env-reviewer-check.sh` (fixtures for both answers). Owner asks and posting: `owner-ask.sh` (recorded, paged through a stub, overdue listed), `no-menu-hook.sh`, `review-round.sh` (round 3 passes, round 4 refused), `cm-post.sh` (a banned character refuses before any post), `comment-watch.sh` (own posts skipped), `brief-limits.sh` (text lint of the brief rules). Test hygiene: `keep-tmp.sh` (every test with an `rm -rf` EXIT trap carries the `# cm-test: rm-cleanup` marker and keeps its temp dir under `CM_TEST_KEEP_TMP=1`) |

## Dependencies

Tools: `bash` (3.2+), `jq`, `yq` (mikefarah v4), `python3` (the `jsanitize` and `jstrings` Plugly JSON helpers), `git`, `gh`, `curl`, the Plugly
CLI (`plugly`), `bd` (beads), Claude Code with `/loop` and
ScheduleWakeup. Optional: `wacli` (chat intake and digest), `codex`, `agy`, `bws` (credential check), `systemd` (boot sweep, CI queue alert and credential check timers), `shellcheck` (lint).

Skills the runbook calls. These live in the source project's repo
(`.agents/skills/<name>`) or in the global toolkit skills, NOT in this template:
copy them into the new project or replace them with equivalents.

| skill | used for | where it lives today |
|---|---|---|
| `pr-sweep` | pr-sweeper orchestration, `verbs/ship.md` (deploy), `adapters/plugly.md`, `scripts/verdict-at-head.sh`, `scripts/verify-merge.sh` | source project repo `.agents/skills/pr-sweep` |
| `ready-to-ship` | drives one PR to merge-ready with evidence (the project CI evidence script); an author lane drives it only to ready on everything except `review=`, because the pr-sweeper runs the review of record (`references/lanes.md` § Review of record) | source project repo |
| `dev-flow` | dev-sweeper's per-item flow | source project repo; generic copy in `companions/dev-flow.md` |
| `plugly-cli` | every Plugly call (worktree, terminal, host) | global skill |
| beads (`bd`) | epics, the beads gate | CLI + global `beads` skill |
| `gh` | PRs, issues, repo list | CLI |
| `/commit`, `/research`, `/interview`, `/codex:rescue` | worker and lead steps | global skills / plugins |
| `/review`, `/codex:review` | the merging lane's review of record only (`references/lanes.md` § Review of record) | global skills / plugins |
| ops route skills (`cfg.ops.route`) | ops-sweeper routing | project-specific; null routes mean "investigate yourself" |

## Update a project (public engine, private config)

The engine lives here; each project keeps its own `config.yaml` (and any other
`config.*.yaml`) and its overlay, `references/project-local.md`, in its own repo.
Project rules go in the overlay, never in an engine file: a sync overwrites the
`SKILL.md` body, `scripts/`, `references/` and `companions/`, so an edit made there
in place is lost on the next update (`references/overlay.md`). To pull a newer
engine into a project's copy:

```bash
# from a toolkit checkout (or any copy of this tree):
scripts/sync-from-toolkit.sh --dry-run <repo>/.agents/skills/concertmaster   # what would change
scripts/sync-from-toolkit.sh           <repo>/.agents/skills/concertmaster   # do it
# or straight from GitHub, no checkout:
scripts/sync-from-toolkit.sh --fetch   <repo>/.agents/skills/concertmaster
```

It never writes `config.yaml`, keeps the project's `SKILL.md` frontmatter, leaves
project-only files alone (`--prune` removes engine files the toolkit dropped), and
prints the config keys that `config.example.yaml` now documents but the project's
`config.yaml` does not set. `references/project-local.md` is created as a stub
(one empty section per hook point) when missing and never written or pruned after
that. Update checklist:

1. `--dry-run` first; it lists `references/project-local.md` as `create` or `keep`.
2. Sync, then read the overlay report: hook points with no section yet (new places
   you can add to) and sections that match no hook point (no longer applied: move
   them to the right hook or delete them).
3. Add the reported config keys you need to `config.yaml`.
4. Re-copy the installed hook scripts on each host (`references/hooks-install.md`).
5. Run the tests (`scripts/test/*.sh`). A fix you need in the engine goes to the
   toolkit as a PR, not into the synced copy (`references/overlay.md` § Fixing
   the engine upstream).

Telemetry needs two required
config values, `telemetry.base_url` and `telemetry.tenant_id`: there is no default
for either, and nothing is sent until both are set. A project-bound sink token also
needs `telemetry.project_id` (a `p_<owner>` id), else the sink refuses every event.

## Adopt in a new project

1. **Copy.** `cp -r {{HOME_TOOL_DIR}}/skills/concertmaster-template <repo>/.agents/skills/concertmaster`;
   set the frontmatter `name:` to `concertmaster` and rewrite the
   `description:` triggers for the project.
2. **Configure.** `cp config.example.yaml config.yaml` and fill every key:
   org, main repo, exclude globs, owner, hosts and caps, timezone and deploy
   windows, deploy rails, merge command and gate scripts, lanes and models,
   beads epics, messaging recipients, outward-message policy, terminology,
   state dir. Decide whether `config.yaml` is committed (it holds no secrets)
   or kept in `$CM_HOME`.
3. **Bring the dependencies.** Copy or replace `pr-sweep`, `ready-to-ship`
   and `dev-flow` (start from `companions/dev-flow.md`), and point
   `cfg.merge.gates.*` and `cfg.deploy.ship_verb` at real scripts. A gate with
   no script means a weaker merge gate: write it down in `open_questions`.
4. **Fill the briefs.** Read `references/lanes.md`; every `{{placeholder}}`
   maps to a config key or to the handed item.
5. **Write the overlay.** From the toolkit checkout, run
   `scripts/sync-from-toolkit.sh <repo>/.agents/skills/concertmaster` once to
   create the `references/project-local.md` stub, then put project rules there, never in an engine file: database, secrets and
   copy rules under `## brief-footer`, per-lane addenda under `## lane: <label>`,
   extra tick steps under `## tick-extra`. `references/overlay.md` lists every hook
   point and what must be a toolkit PR instead. Commit the overlay with the project.
6. **Test.** `scripts/config-check.sh` (the config doctor), then `for t in scripts/test/*.sh; do bash "$t" || echo "FAIL $t"; done`
   and `shellcheck -x scripts/*.sh scripts/hooks/*.sh scripts/test/*.sh`. Then a
   read-only dry run with the real config: `scripts/discover.sh --no-prs | scripts/classify.sh --table`.
7. **Boot.** In a Plugly terminal on `cfg.hosts.home`, in the
   `cfg.worktrees.self_name` worktree, run `/concertmaster`. First boot shows
   the kill list once; after that it runs on `/loop`.
