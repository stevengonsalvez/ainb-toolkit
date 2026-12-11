# Practice rules

These are rules about how the concertmaster and its lanes behave that no script can fully enforce.
Each is one line plus its provenance (who set it, when, and a link), checked by `scripts/rules-lint.sh`.
A rule that CAN be checked mechanically moves to a hook or a script, not into a longer line here.

## Rules

1. [P-R1] A number goes in a report only with its source (the script or command that printed it); two sources that disagree are reported as a conflict, never as one number; an estimate lists the steps and owners it rests on.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
2. [P-R2] Before accepting "waiting on X", open X; a lane that shows no movement for two ticks gets its pane and its process read, never only its comment.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
3. [P-R3] When you cite a rule, quote its file and line; if you are not sure it is written down, say so and ask the lane what it saw.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
4. [P-R5] After every key sent to a menu or a dialog, read the screen again before the next key; never confirm a screen you did not just read.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
5. [P-R6] Before any tag or release, read every workflow the tag triggers; a job that uploads to a store or deploys makes the tag an owner decision. The only exceptions are the SKILL.md § Autonomy and guardrails rows as written: a deploy inside an open deploy window with every rail clear, and one drive-ladder answer for a class listed in `drive.delegated_classes`, which still waits for the window, the rails and the native-release gates (`references/drive-ladder.md`).
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
6. [P-R7] Shared host state (an active account, a global config) has one owner; on the second time it changes back under you, stop, find the other actor and report it, never fight it.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
7. [P-R8] Before moving a lane to another agent or account, check that agent's quota headroom and expected burn, and give it a scope limit for its first hour.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
8. [W-R10] Relay a "ready" or a go request from another lane or fleet only after every precondition it names is posted as passed.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
9. [W-R13] A direct question to the fleet from a collaborator (`messaging.collaborators`) or a member of a channel the owner named gets a draft answer within 30 minutes, as a Blocked on you row or an `asks[]` entry for the owner to send; the digest text rules still bind anything sent to a channel.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
10. [I-R11] A memory entry (the agent's own notes, never the lessons log) that is superseded is updated or deleted, and one with an expiry date is removed on that date; a lessons-log entry is never edited after it merges (`references/lessons-log.md`: a bad one is rolled back through the blocklist).
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
11. [E-R15, D-R18] Each tick, the concertmaster sets every idle lane it owns (a top-level lane, or its own single-task worker) against the independent work that lane's intake would take (§ Lanes) and hands it that work; a lead does the same for its own children in its lead loop, and the concertmaster steps in there only when the lead is stuck or blocked. Otherwise the lane stays idle with the reason in its lane journal. Never park a lane (parked is an owner state) and never move work across lane ownership.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
12. [E-R16] Probe and test messages go only to the test room named in the `test-room` hook of `references/project-local.md` (`references/overlay.md`), after the outward-message approval in § Messaging; with no test room named, no probe is sent anywhere. A probe that lands elsewhere is reported and its clean-up proposed.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
13. [D-R15] No build ruling on a diagnosis that has not been reproduced: a diagnosis is labelled hypothesis, with what would falsify it.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
14. [D-R16] Read an issue's checklist and its open rows before closing it.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
15. [D-T30] The concertmaster's own live work files (prompts, verdicts in flight, briefs) live under `$CM_HOME`, never only in a session temp folder (a lane is never told to read `$CM_HOME`: hard rule 24).
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
16. [P-T9] An owner-away window changes no row of § Autonomy and guardrails: every row applies as written, ASK, NEVER and STOP rows included; the window adds no permission and removes none (hard rule 16 decides own-scope choices only).
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136

## Enforcement

| rule | enforced by | gap |
|------|-------------|-----|
| 1 [P-R1] | text only | no script or hook checks it |
| 2 [P-R2] | text only | no script or hook checks it |
| 3 [P-R3] | text only | no script or hook checks it |
| 4 [P-R5] | text only, beside hard rule 3 (read before a send) | no hook reads the screen after each key |
| 5 [P-R6] | text only | no script or hook checks it |
| 6 [P-R7] | text only | no script or hook checks it |
| 7 [P-R8] | text only | no script or hook checks it |
| 8 [W-R10] | partly: `scripts/hooks/ready-gate-hook.sh` and `scripts/cm-post.sh ready` refuse a ready call without a fresh clean receipt | a peer fleet's ready is not checked |
| 9 [W-R13] | text only | no script or hook checks it |
| 10 [I-R11] | text only | no script or hook checks it |
| 11 [E-R15, D-R18] | text only | no script or hook checks it |
| 12 [E-R16] | text only | no script or hook checks it |
| 13 [D-R15] | text only | no script or hook checks it |
| 14 [D-R16] | text only | no script or hook checks it |
| 15 [D-T30] | text only | no script or hook checks it |
| 16 [P-T9] | hard rule 16 and the drive ladder (scripts/stall.sh) | no script or hook checks the window itself |
