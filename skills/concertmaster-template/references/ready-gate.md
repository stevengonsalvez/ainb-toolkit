# The ready gate

Owner rule: no ready call without a clean pre-flight and a staging versus production parity diff. A hard gate, not a
reminder. A ready call is any act that tells a lane, a reviewer or the owner that a pull request or a step is ready:
the `cm-post.sh ready` comment, `gh pr ready`, a `cm:merge-ready` line.

```text
┌───────────────┐  every check green   ┌──────────┐  fresh, clean   ┌──────────────────┐
│ preflight/    │─────────────────────▶│ receipt  │────────────────▶│ cm-post.sh ready │
│ <step>.yaml   │                      │ (json)   │                 │ gh pr ready hook │
├───────────────┤  no key in A         │          │  red, stale or  ├──────────────────┤
│ parity.sh     │  missing from B ────▶│          │  missing ──────▶│ REFUSED          │
└───────────────┘                      └──────────┘                 └──────────────────┘
```

## Run it

```bash
scripts/ready-gate.sh <step> --repo <repo> --pr <number>           # runs preflight/<step>.yaml and scripts/parity.sh, writes the receipt
scripts/ready-gate.sh --check <step> --repo <repo> --pr <number>   # read only: fresh and clean, for this pull request at its current head?
scripts/cm-post.sh ready <repo> <number> --step <step> "<text>"
```

`preflight/<step>.yaml` lists `checks`. Each check is a READ-ONLY command and the output it must print (`expect`, exact
after trimming, or `expect_re`). Start from `preflight/example.yaml`. A check never writes, deploys or sends; a check
that must change something is not a pre-flight check. Nothing a check prints is kept: the receipt holds the check name
and a pass or fail.

`scripts/parity.sh` compares each pair in `parity.pairs` and lists, by name only, what environment A sets that B does
not. Any difference, an unreadable side, or no pair configured is red.

## The receipt

`$CM_HOME/receipts/<step>.<org>_<repo>_<number>.json`. A receipt is bound to its subject: the repository, the pull request number and
the pull request's CURRENT head commit, which `ready-gate.sh` reads from `gh` itself (a caller never supplies it). A receipt for
another pull request, or for an older head, does not pass. A run removes the earlier receipt first, so a failed or interrupted
run can never leave an older green one in place, and a head that moves during a run refuses the run. A receipt passes only in its
strict shape: a fixed set of keys, a non-empty list of checks that are all ok, parity ok, and clean true; a hand-written or edited
one does not. It is fresh for `ready_gate.max_age_min` minutes (default 60); run the gate again after
that, and again after any push that could change what a check reads.

## Who checks it

- `scripts/cm-post.sh ready`: refuses (exit 2, nothing posted) without a fresh clean receipt for `--step`.
- `scripts/hooks/ready-gate-hook.sh`: refuses a raw `gh pr ready` in a session of this project when there is no fresh
  clean receipt (any step, or the step in `ready_gate.hook_step`). Install: `references/hooks-install.md`.

## When a check is red

Fix the cause and run the gate again. Do not edit the receipt, do not lower `max_age_min` to hide a stale one, and do
not remove a check to turn the gate green. A check that is wrong goes through a reviewed change to its file.
