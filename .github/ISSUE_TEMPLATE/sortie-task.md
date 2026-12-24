---
name: Sortie queue task
about: A task one Sortie session implements in one PR. Fill every section; run the checklist before the PM queues it.
title: ""
labels: ["type:task", "status:backlog"]
---

<!--
Rules for the author. The implementer and the reviewer see only this text:
- Criteria and numbers are written here, not as a link to a document or a table.
- No new mechanics: what this text does not ask for is not in the PR.
- Expected diff is at most ~800 lines. A plan for several PRs is never queued under one
  number: file one issue per PR.
- Acceptance names the number of live runs, at most 4.
- Every flag, scenario and place named in acceptance is checked on main when the task is filed.
- A baseline ("no worse than before") is a number written here, measured on a green main.
- A measuring bench is its own PR, merged before the feature it measures.
- A threshold on a noisy measurement keeps a margin of at least the daily spread.
Do not add the queue label: the PM queues the task.
-->

## Goal

<!-- What is true when the task is closed. One paragraph. -->

## Acceptance criteria

<!-- Numbered, each checkable. Every number (damage, price, timing, threshold) is written
here, not referenced. Example: "AC-2: a chest gives 40-60 gold (economy §8.8: 40-60)". -->

- **AC-1:**
- **AC-2:**

## Acceptance

<!-- Required in a repository with `acceptance/checks.json` (post-publication acceptance);
delete this whole section otherwise. Intake validates it and freezes it when the task is
queued; the frozen copy, not later edits, is what acceptance checks. Replace the example:
one item per criterion above, with the same id. Levels and checks (that repository's
`docs/acceptance.md`): `pr` - `ci` or a consumer-defined live check, proved before merge;
`test-place` - a check name from `acceptance/checks.json`, proved after `publish-test`;
`release` - `players:s5`, `owner` or `compare:<set>`. Quote a value that contains `: `
or ` #`; double quotes and multiline values are rejected. -->

```yaml
acceptance:
  - id: AC-1
    text: The required CI checks pass on the PR head.
    level: pr
    check: ci
  - id: AC-2
    text: Published animations load successfully.
    level: test-place
    check: anim-perms
  - id: AC-3
    text: The five-session player observation meets the agreed target.
    level: release
    check: players:s5
```

## Baseline

<!-- The number "no worse than before" is compared with, the main SHA it was measured on and
the daily spread, e.g. "load 251 s on main abc1234, daily spread 237-265 s; threshold
290 s". Write "not applicable" when no criterion compares with before. -->

## Live checks

<!-- How many live runs acceptance needs (0-4) and which scenario each one covers.
The flags and places they use exist on main as of the filing date. -->

## Player loop

<!-- Where the player comes into this window or moment from, where they go after it, and
what stays on screen meanwhile. Required for visible behaviour; otherwise "not applicable". -->

## What the player understands

<!-- For each new window or moment, one sentence the player must understand without a hint.
The reviewer checks it against the Blind-Read answer. Required for visible behaviour;
otherwise "not applicable". -->

## Do not change

<!-- Files, modules and behaviour the task does not touch. -->

## Out of scope

<!-- What is deliberately left out; name the follow-up issue when there is one. -->

## Filing checklist

- [ ] Anwisa: no consumer named, no proof on a real install.

- [ ] Criteria and numbers are in this text, not behind a link.
- [ ] Acceptance: with `acceptance/checks.json`, every criterion has its level and check; without it, the section is deleted.
- [ ] Nothing the PR should do is missing from this text.
- [ ] Expected diff is at most ~800 lines; this is one PR, not a plan.
- [ ] Live checks named: at most 4 runs.
- [ ] Flags, scenarios and places from acceptance checked on main on the filing date.
- [ ] Baseline is a number in this text, or "not applicable".
- [ ] No measuring bench in this PR; any bench it needs is already merged.
- [ ] Thresholds on noisy measurements keep a margin of at least the daily spread.
- [ ] Player loop and What the player understands are filled, or "not applicable".
