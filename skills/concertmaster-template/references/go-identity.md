# Go identity: who approves a production run

Owner decision: the owner is the required reviewer on the production environment. No agent approves. The go line on the
approval thread is the owner's act, typed by the owner.

```text
┌──────────────┐  deploy job waits   ┌─────────────────────────┐  approve   ┌────────────┐
│ agent opens  │────────────────────▶│ environment: production │◀───────────│ owner      │
│ the run      │                     │ required reviewer: owner│  (the only │ (a human)  │
└──────────────┘                     └─────────────────────────┘   approver)└────────────┘
        agent token: could approve = NO     go line typed by an agent = refused
```

## Check it (read only)

```bash
scripts/env-reviewer-check.sh [--env production] [--repo <name>]
```

It reads the environment's protection rules, the login of the token in use, and the membership of any required team. It
prints whether a human is a required reviewer, whether the agent's token could approve a run, and a verdict. Exit 0: a
human is a required reviewer and the agent could not approve. Exit 1: not ok (no required reviewer, only a bot, the
agent's login is a reviewer or in a reviewer team, or that could not be ruled out). Exit 3: the environment could not be
read. It changes nothing.

`go_identity.environment` in the config names the environment (default `production`).

## The switch is the owner's act

The script reports; it never edits a setting, and no agent edits it. When the owner is ready to switch (after the running
cutover closes, never in the middle of one), they do it in the repository settings:

1. Settings, Environments, `production`: under required reviewers, add the owner's own account.
2. Remove the agent's account, and any team the agent's account belongs to, from the required reviewers.
3. Optionally turn on "prevent self-review" so the person who started a run cannot approve it.
4. Run `scripts/env-reviewer-check.sh` and read the verdict. It must say `ok`.

## The go line

`go_line.thread` and `go_line.pattern` in the config name the approval thread and what a go line looks like. With both
set, `scripts/cm-post.sh` refuses a matching text on that thread and `scripts/hooks/go-line-hook.sh` refuses the same in a
raw `gh` command (`references/hooks-install.md`). The agent's job on that thread is to post status and ask for the go, then
wait.
