---
name: plugly-models
description: "List every Claude session across all Plugly hosts with its current model (opus, sonnet, haiku or fable), filter by model, host, worktree or state, and export JSON. Use this whenever the user asks which sessions run Opus, whether anything is on Opus or Fable, what model a lane or worktree is running, wants a model audit or spend check across Plugly, or suspects sessions drifted back to Opus after a restart, even if they never say 'plugly-models'. Read-only. For switching a session's model, see the end of this file."
argument-hint: "[--model opus|sonnet|haiku|fable] [--host NAME] [--worktree GLOB] [--state idle|busy|dialog] [--counts|--json|--all]"
---

# plugly-models

`plugly terminal list` shows only the model a session was launched with (`agentModel`). After a `/model`
switch that value is stale, while Claude Code's footer (`opus-5.5 · eff high`) shows the current model. So this
skill reads each Claude terminal's screen and parses the last footer line, on this machine and on every saved
Plugly environment, in parallel. It changes nothing.

## Run it

```bash
python3 -I <skill-dir>/scripts/plugly-models.py            # all sessions, Opus first, with counts
python3 -I <skill-dir>/scripts/plugly-models.py --model opus
python3 -I <skill-dir>/scripts/plugly-models.py --model opus --host claude-gcp --json
python3 -I <skill-dir>/scripts/plugly-models.py --worktree 'sporthead-*' --state idle
python3 -I <skill-dir>/scripts/plugly-models.py --counts   # just the per-model totals
```

A full scan of about 300 terminals takes roughly 40 to 80 seconds; a single `--host` is much faster.
Needs only `python3` and the `plugly` CLI on PATH.

## Reading the output

- First line: counts per model family, then any host that could not be read (a host whose list was cut short
  shows as `(partial)`) and the number of screens that could not be read.
- Each row: family, host, worktree, model, effort, state, title.
- `state`: `idle` (at the prompt), `busy` (mid-turn), `dialog` (a menu, limit notice or switch prompt is open).
- `unread` means the screen read failed or timed out; the model is unknown. These rows are always shown.
- A pane with no footer shows as `none` and is hidden unless you pass `--all`. That means a shell, a
  non-Claude agent, or a Claude pane showing a menu or dialog instead of its footer. No model is guessed
  without a footer. Codex, Copilot and
  Antigravity panes are skipped.
- An unknown `--host` name exits with code 2 and lists the known names; `this machine` and `local` both mean this machine.
- **A host listed under "not read" is blind, not clean.** Say so when reporting; never read it as "no Opus".

## Answering common questions

| the user asks | run |
|---|---|
| "what is on Opus?" | `--model opus` |
| "is anything on Fable?" | `--model fable` |
| "what model is lane X running?" | `--worktree X` |
| "did the restart put workers back on Opus?" | `--model opus --host <vm>` and compare with the lanes that should be Opus |
| "give me a list I can diff or chart" | `--json` |

## Caveats

- The status line shows the model of the next turn. A session mid-switch can show the old model for a few seconds.
- Subagents have their own model and are not sessions: a Sonnet session can spawn Opus subagents. This skill
  does not see them; look at the transcripts or a usage tool such as codeburn for that.
- Titles are shortened. A title cut in the middle of an emoji gets a replacement character, so the row still prints.

## Changing a model (not done by this skill)

Switching is a write, so confirm first. Send `/model <id>` to an idle session with
`plugly terminal send --terminal <handle> --text '/model claude-sonnet-5-5' --enter` (add
`--environment <host>` for a remote one), and read the footer again to verify. A bare `/model` is not
recorded until the session has run a turn, so a session resumed after a restart can come back on its
old model; the resume command should pass `--model` explicitly.
