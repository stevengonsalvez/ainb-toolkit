# Tick card

Read this every tick; open SKILL.md or a reference only at the step that acts on it.
The card never overrules SKILL.md: when they differ SKILL.md wins and the card is fixed.

## Hard rules

1. Never write code, commit or push; every change is a worker's.
2. The ledger is truth: re-read `$CM_HOME/ledger.json` each tick. `scripts/ledger-guard.sh`, `scripts/ledger-rebuild.sh`.
3. Never type into a question menu: read the pane with `--screen` first; menu keys only for a decided answer.
4. Two agents in one worktree: send to neither, pause, ask the owner. `scripts/abrupt.sh` lists them.
5. Never delete dirty or unpushed work; stop leftovers by exact id only. `scripts/teardown.sh` refuses.
6. An unreachable host is offline, not dead: no teardown, no respawn, retry next tick.
7. Kill by exact name only; never `tmux kill-server`, `pkill` or wildcards; agents never run `rm` (18).
8. Keep context lean: run scripts, read summaries, delegate file-heavy reads to a subagent.
9. Terminology rules apply to every brief and all copy; no em-dashes in anything written.
10. Every wait is bounded, watches failure states too, and has a wake armed.
11. Standing lanes are never torn down; idle is not done; only single-task workers are retired.
12. Beads gate: no "done" or teardown while an epic bead is open; never close beads for a lane. `scripts/teardown.sh` gates.
12a. Follow-up gate: an open `cm:followup` row blocks done. `scripts/teardown.sh` refuses; `scripts/followups.sh report`.
13. Every lane reads all hosts every tick; an offline or truncated host is never "gone"; skip `never_touch`.
14. Coordination only through Plugly and the ledger; re-resolve terminal handles by path. Hook: `scripts/hooks/msg-guard-hook.sh`.
15. Every piece of work has a GitHub issue; every PR body links it (`Closes #N` or `Part of #N`).
16. Away timeout (30 min) decides own-scope choices only, by one independent verdict. `scripts/ask-timeout.sh`.
17. Cut-off lanes resume themselves every tick. `scripts/resume.sh`, `scripts/abrupt.sh`.
18. Agents never run `rm`; only scripts clean their own temp dir. Hook: `scripts/hooks/rm-guard-hook.sh`.
19. GitHub budgets are shared: check `gh api rate_limit` each tick; back off under 800; no PR calls under 500.
20. Leads relay CHANGES REQUESTED or BLOCK at the current head to the worker, once per comment id.
21. Every instruction typed into a lane starts `[cm-i<n>]`; the newer wins; re-send an unacked id once after 2 ticks.
22. Evidence is published (`evidence.publish_cmd`), never pasted into a third-party host; real-user shots stay local.
23. Workers re-stamp ordered files (migrations) above main and every open PR before each push; text only.
24. Cross-host handoff through Plugly or GitHub, never a host-local path. `scripts/handoff.sh share`, `scripts/handoff.sh check`.
25. Commit ONLY through the /commit skill; never raw `git commit`, `git add -A` or `git add .`. `scripts/test/brief-commit-rule.sh`.
26. Deploy delta migrations go through `scripts/deploy-migration-check.sh`; any exit but 0 blocks the window.
27. Leads are put to sleep, never cleaned up. `scripts/lane-health.sh sleep <id> --apply`; only the owner cleans up a lead.
28. Owner questions go through the structured ask (never in a tick turn: a WAITING row); nudge a question left in prose once.
29. Record weekly usage per host each tick; at 75% switch accounts with the one script of `references/account-switch.md`.
30. No ticket, no spawn: `scripts/spawn-guard.sh --issue <n>`; the concertmaster worktree stays level. `scripts/cm-worktree-sync.sh`.

## Tick steps

No light ticks: every step runs and the three report parts print. A skipped step is the first Moved row.
Scheduled mode: the runner already ran the scans; read `$CM_HOME/tick/rc` then each `.out`, never rerun them.
1. Wake: `scripts/ledger-guard.sh` (exit 3 stops the tick), `gh api rate_limit`, `df -h /`, `date -u +%FT%TZ > "$CM_HOME/tick-start"`.
- Level: `scripts/cm-worktree-sync.sh` first; on a fast-forward re-read SKILL.md; BLOCKED is a blocker row.
2. Discover: `scripts/discover.sh > $CM_HOME/last-discover.json`, then `scripts/classify.sh --table` and `--census` into `$CM_HOME/census.txt`.
- Also: `scripts/abrupt.sh`, `scripts/waiting.sh`, `scripts/runtime-check.sh`, `scripts/lane-health.sh --all --act`.
- Census adds: `scripts/unlinked-worktrees.sh`, `scripts/capacity-check.sh`, `scripts/orphan-check.sh`, all appended as printed.
3. Reconcile: match classify to the ledger, adopt new worktrees, `scripts/followups.sh reconcile`, `scripts/roster.sh`.
- Programme table: `scripts/programme-rollup.sh --classify ... --discover ...` into `$CM_HOME/programmes.md`.
4. Act, in order, each bounded:
- State: `scripts/fleet-state.sh write` every tick, last comment edit; `scripts/fleet-state.sh check --apply`.
- Lane record: `scripts/lane-record.sh post <lane> "<state>"` for each changed lane.
- Asks: `scripts/asks.sh` once; every row older than 1 tick answered or a Blocked row.
- Rows: `scripts/abrupt.sh` nudge or resume (not while `resume.lock`); `scripts/waiting.sh` list.
- Pane stalls: `scripts/pane-stalls.sh`; deny with Esc or escalate; never approve.
- Drive ladder: `scripts/stall.sh` (see Stall ladder), act, then `scripts/stall.sh --act ...` to record it.
- Stuck, done-merged, done-selfreported, idle, unknown-git, ORPHAN, LEAD-DEAD, merge-ready: per SKILL.md.
- Retire: single-task workers only, `scripts/teardown.sh`; beads and follow-up gates first.
- Notes: `scripts/backup-stale.sh`; read `$CM_HOME/inbox/` notes newer than the last tick.
- Queues: `scripts/unlinked-prs.sh`, `scripts/automations-audit.sh`, `scripts/lane-journal.sh rotate`.
- Lessons: `scripts/lessons-recon.sh --due`; when due run it and open ONE skill PR through a worker.
- Due: a deploy window (SKILL.md § Deploy windows); a digest (`scripts/digest.sh`).
5. Report: the three parts below, then `scripts/classify.sh < $CM_HOME/last-discover.json | scripts/tick-emit.sh`.
6. Schedule: ScheduleWakeup with `schedule.tick_delays_s`: busy 600, running 1200, quiet 1800; write `tick.nextWakeSeconds`.

## Stall ladder (one)

The ONE ladder that acts on a lane, PR or ask with no progress is scripts/stall.sh (schedule.stall_rungs_min: 30, 60, 90): rung 1 nudge, rung 2 restart or re-place, rung 3 independent verdict, then act.
schedule.stuck_minutes (45) only names a session "stuck" in classify; it does not start its own nudges.
health.stuck_minutes (30) only raises the lane-health alert for a menu or session stuck on screen.

## Report

1. Blocked on you table: one row per owner-only blocker, `WAITING: <owner>, <question and recommended option>, <age>`.
2. Moved this tick table: the `stall.sh` NO-ACTION or could-not-judge row first, then at most 5 rows.
3. One `next:` line. Nothing after it (SKILL.md § Reporting).
