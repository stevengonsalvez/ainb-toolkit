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
5. [P-R6] Before any tag or release, read every workflow the tag triggers; a job that uploads to a store or deploys makes the tag an owner decision.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
6. [P-R7] Shared host state (an active account, a global config) has one owner; on the second time it changes back under you, stop, find the other actor and report it, never fight it.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
7. [P-R8] Before moving a lane to another agent or account, check that agent's quota headroom and expected burn, and give it a scope limit for its first hour.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
8. [W-R10] Relay a "ready" or a go request from another lane or fleet only after every precondition it names is posted as passed.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
9. [W-R13] A direct question from a stakeholder gets a draft answer to the owner within 30 minutes, whatever the channel's digest rule says.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
10. [I-R11] A memory or lessons edit replaces or deletes the entry it supersedes; an entry with an expiry date is removed on that date.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
11. [E-R15, D-R18] Each tick, set every idle lane against the independent work in the queue and assign it, or park the lane with a reason; never let one lane carry work another idle lane could take.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
12. [E-R16] Probe and test messages go only to a test room or channel named in the overlay; a probe that lands elsewhere is reported and its clean-up proposed.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
13. [D-R15] No build ruling on a diagnosis that has not been reproduced: a diagnosis is labelled hypothesis, with what would falsify it.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
14. [D-R16] Read an issue's checklist and its open rows before closing it.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
15. [D-T30] Live work files (prompts, verdicts in flight, briefs) live under `$CM_HOME`, never only in a session temp folder.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136
16. [P-T9] An owner-away window changes no row of § Autonomy and guardrails: merges under the gate go on; a waiver, a deploy outside `drive.delegated_classes`, anything with no rollback, spend, deletes and store submissions still wait for the owner.
   Provenance: who: #247 triage (lead, from the fleet reflections); when: 2026-12-11; link: https://github.com/stevengonsalvez/ainb-toolkit/issues/247#issuecomment-7604383136

## Enforcement

| rule | enforced by | gap |
|------|-------------|-----|
| 1 [P-R1] | text only | no script or hook checks it |
| 2 [P-R2] | text only | no script or hook checks it |
| 3 [P-R3] | text only | no script or hook checks it |
| 4 [P-R5] | hard rule 3 (read before send) | no hook reads after each key |
| 5 [P-R6] | text only | no script or hook checks it |
| 6 [P-R7] | text only | no script or hook checks it |
| 7 [P-R8] | text only | no script or hook checks it |
| 8 [W-R10] | text only | no script or hook checks it |
| 9 [W-R13] | none | no script or hook checks it |
| 10 [I-R11] | text only | no script or hook checks it |
| 11 [E-R15, D-R18] | text only | no script or hook checks it |
| 12 [E-R16] | text only | no script or hook checks it |
| 13 [D-R15] | text only | no script or hook checks it |
| 14 [D-R16] | text only | no script or hook checks it |
| 15 [D-T30] | text only | no script or hook checks it |
| 16 [P-T9] | rule 16 and the drive ladder (scripts/stall.sh) | no script or hook checks the window itself |
