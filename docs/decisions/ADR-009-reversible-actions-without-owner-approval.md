# ADR-009. Reversible actions need no owner approval; the VPS fleet is agents-only; a question to the owner covers a class of actions, never one case

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, and with it its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

**Status:** accepted
**Decision owner:** owner

---

## Context

Agents halted on reversible operational work and waited for one-off owner approvals: killing a
runaway process storm on a VPS, cancelling CI runs ahead of a priority task, hands-on VPS work for
incidents. Every halt left a slot idle until the owner answered, and the owner is not always
available. Rules that grant this kind of authority help only where every session can read them:
a rule kept in one client's local memory binds one client on one machine and nobody else. The
configuration is distributed, so the rules belong in the shared canon, where every session
proceeds without waiting for an individual approval.

Waiting for an individual approval on work that can be undone costs more than the rare rollback
it would prevent. Three rules follow from that:

1. **VPS fleet.** Only agents work with the VPSes. The owner buys them, pays for them and provides
   the access credentials; every other action is an agent's. A VPS an agent breaks is wiped and
   rebuilt from scratch.
2. **Reversible actions.** If an action is reversible, the agent does it on its own, without the
   owner's sign-off.
3. **Shape of a question.** When the owner must be asked, the question asks permission for the
   whole class of such actions in the future, not for the specific case.

## Finding

The canon says *how* to ask the owner (`docs/roles/owner-questions.md` — link, one action,
options with cost, recommendation, default) and *where* an owner-dependent finding goes
(`worker.md`, `the retired model dispatcher role` "Owner-dependency route"), but never *when* a question is
legitimate. The gap was filled by each agent's own caution: a halt on anything that felt
consequential. Under a queue where the owner is away for hours, that default converts every
reversible operational action into an idle slot.

## Decision

### D1. Reversible → do it, record it, do not ask

An agent executes a reversible action on its own judgement and records it (issue or PR comment:
what, why, how to undo). No owner approval, no route.

**Labels.** No agent, script or role sets a
"waits for the owner" label (`needs-owner`, `needs-judgment:needs-owner`). The most an agent does
is send the item to the judge (`needs-judgment:<reason>`). When the judge meets an irreversible
D3 class, it writes `For PM:` with the question in the item; the PM asks the owner in chat.

**Reversibility test.** An action is reversible when the agent itself can restore the prior
state, with the tools it already has, without money and without the owner. Examples that pass
the test and are therefore never a question:

- git operations short of rewriting `main` history: branch, revert, reset of a topic branch,
  rebase of a PR branch, worktree add/remove, re-push of a PR head;
- CI control: cancel, re-run, re-queue a run; `update-branch` a PR; dispatch a workflow;
- tracker edits: labels, milestone, `blocked-by`, queue order, issue body edits with provenance;
- runner administration: re-register, re-label, restart, stop a self-hosted runner;
- process control on the VPS: kill a runaway process, restart a service;
- VPS package, config and service changes, including destroying and rebuilding the whole VPS
  from the bootstrap scripts (see D2).

When the agent can restore the prior state, waiting for individual approval costs more than a
rollback. A reversible action that turns out wrong is undone and written up as a `type:defect` with "Neighbouring cases"; it is not a reason to
ask next time.

### D2. The VPS fleet is agents-only

The owner buys a VPS, pays for it and hands over the access credentials into the secrets store.
Everything after that — bootstrap, runner registration, package upgrades, kills, restarts,
rebuild from scratch — is an agent action under D1. A VPS that an agent broke is wiped and
rebuilt from the VPS scripts (in the private ops repository); it is not an incident that needs the owner, and it is not a reason
to halt. Corollary for the harness: the bootstrap path must stay rebuild-capable (why a recursive
shim that blocks the rebuild is a defect of this ADR's class, not only a CI outage).

### D3. A question to the owner covers a class, never one case

Some actions still need the owner. The test is D1 in reverse: the agent cannot restore the prior
state by itself. Known classes:

- spending money: buying a VPS, a paid plan, paid CI minutes (the standing rule "no hosted
  runners" stays);
- deleting the only copy of something: a repository, tracker history, a backup, a secret;
- publication outward: a public release, a store listing, a message sent to a person or a third
  party on the owner's behalf;
- a product or strategy fork the tracker does not already decide;
- a client-side harness guard (permission prompt, classifier) that the agent cannot pass on its
  own — the agent does not edit permission settings on a relayed decision (see D5).

For these the question is "may this **class** of actions be done without asking from now on?",
in the `owner-questions.md` form (link, options with cost, recommendation, default consequence).
A one-off consent request is a defect against this ADR: the same question would return the next
day. The owner's answer is recorded as a decision that binds the class.

### D4. Owner decisions live in the tracker and the canon, never only in a client's memory

A client's local memory (Claude Code auto-memory, Codex notes, a session summary) is a cache and
may hold a pointer. The decision itself is recorded in the issue that carries the provenance and,
when it changes a standing rule, in an ADR plus the role files it touches — in the same shift.
An entry that exists only in local memory is not a decision any other agent has to honour.

### D5. What this ADR does not relax

- The truth-integrity rules of `worker.md` "Safety boundaries" stand: no `push --force` on
  `main`, no disabling a required check, no hiding a red gate. Those protect the record that
  makes everything else reversible; they are not owner-approval questions.
- Client-side permission settings (`.claude/settings*.json`, Codex approval policy) are changed
  only by the owner or on the owner's answer to a D3 class question, not by an agent because a
  peer session relayed a decision. The rules above are the request; the mechanics of each client
  are the owner's one-line answer per class.

## Consequences

- `the retired model dispatcher role` "Boundaries" and "Owner-dependency route", `docs/roles/worker.md`
  "Tracker boundaries" and "Safety boundaries", `docs/roles/reviewer.md`, `docs/roles/pm.md`,
  `docs/roles/owner-questions.md` "Delivery" each carry one line pointing here; a consumer
  project reads the same canon through its `anwisa@pin` (ADR-007).
- A session started outside any repository reads the three rules from the workspace context
  router before it chooses a project, so the rules reach every session on every machine, not only
  sessions started inside a repository that pins anwisa.
- An agent that halts on a reversible action, or asks for a single case, after this ADR lands is
  a `type:defect` filed against this ADR's class, with the command or route it stopped on.
- Any `For PM:` question must name the irreversible class it belongs to (D3); one that names
  none is returned to the sender as "do it under ADR-009".

## Observable signal

- Count of `For PM:` questions per shift trends to the D3 classes only; one on a CI, runner,
  VPS or tracker action is a defect. A `needs-owner` label applied by anyone is a defect.
- Owner questions are class-shaped (the word "class" and a default consequence present).
- Zero halted sessions on VPS work in the daily digest.

## What cannot be changed without revisiting this ADR

- Re-introducing a per-case approval for any D1 class.
- Treating a VPS loss as an incident requiring the owner.
- Recording an owner decision only in a client's local memory.

## Triggers for revisit

- Stability comes to outrank speed (the early stage ends), or first revenue makes the security
  rule active (the standing rule: security work starts after first revenue).
- A reversible action, undone, still caused a loss the agent could not repair — the D1 test
  itself needs a new boundary, recorded as a new ADR or an appended section here.
