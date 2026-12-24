# ADR-006. Two-layer architecture: Jira is the owner's interface, GitHub Issues is the agents' contract

**Status:** accepted
**Decision owner:** owner
**Basis:** replaces the "Target architecture" section of an earlier, closed Jira-only proposal
(see "Relation to the Jira-only proposal" below)

---

## Context

Work spans several repositories. GitHub does not show a single list across several
repositories — each has its own set of tasks and its own milestones — so the owner has no one
place to see the work. Jira is needed as a
coarse-grained layer on top of them.

The owner works in two roles. As the owner, they mostly look at Jira. As Architect or Lead
engineer, they also work through GitHub issues when a specific implementation needs it; that need
is expected to shrink over time. The question this ADR answers is how to split tasks between the
two systems without creating two sources of truth.

---

## Decision

### 1. Jira is the owner's interface

Jira holds what the owner needs: decisions, large results ("outcomes"), roadmap,
priority. **One Jira object corresponds to several GitHub tasks** — this is a different
level of granularity, not a copy of the same fact in another system. A single repository
does not have to be the only source of the owner's work list — Jira aggregates, across several
repositories, what GitHub structurally cannot show.

### 2. GitHub Issues is the contract for agents

GitHub Issues holds the implementation: goal, acceptance criteria, boundaries, status, order
(`wave:*`), holder (claim), link to the PR and the review verdict. **Task pickup, the queue and its
mechanics stay here too, next to the code** — `status:*`, `wave:*`,
`task-claim.ps1` (deleted since, see tag `anwisa-2.x-final`), and next-task
selection are not changed by this decision.

This decision **does not change** the format or level of detail of GitHub Issues for the owner — it is an
engineering contract. The owner enters issues in the role of Architect/Lead engineer when
working through a specific implementation; this need is expected to shrink over time,
but the issues contract itself is not simplified or rewritten for lower
involvement as a result.

The owner's main viewing frequency is Jira; engineering visits to issues are rarer and made as
needed, not by default for every task.

### 3. Status flows one way: GitHub → Jira

The source of status is GitHub. Status reaches Jira by copying **after** a change in
GitHub. There is no reverse direction: **status entered by hand in Jira is forbidden** — this
is exactly the mechanism that keeps the two layers from turning into two sources of truth for one fact (see
"Relation to two sources of truth" below).

### 4. Not everything goes into Jira

Technical defects — gates, encodings, a hung sweep, red environment tests — **have
no Jira object at all**. The rule "every GitHub task has a Jira card" **is not
introduced**: it would create a second backlog and exactly the noise the owner is leaving behind
by choosing Jira as a coarser-grained layer.

---

## Relation to two sources of truth

The split above is not the same as "two sources of truth", even though both layers hold
information about tasks. The difference lies in three points: first, the objects in Jira and in GitHub Issues
are of different granularity (one Jira object covers several issues; this is aggregation, not a
duplicate of a specific task); second, the link between the layers is one-way — status flows
only GitHub → Jira, and writing back is forbidden by the decision above, so there are no two
independent points of change for one fact; third, no fact is entered in two
places — technical defects are not filed in Jira at all, and the implementation itself (AC, boundaries,
holder, PR) exists only in GitHub. Two systems of truth do not arise precisely because
each fact has exactly one place where it changes.

---

## Relation to the Jira-only proposal

An earlier, closed proposal
described the opposite target architecture: Jira Cloud Free becomes the only
carrier of backlog, status, order, holder, lane and roadmap, and GitHub Issues stop
being used as the working tracker. The "Target architecture" section in the body of that proposal is **replaced** by
this ADR — its body is not rewritten (decision history is not falsified); the replacement
is recorded as a comment on it linking here.

What is kept from that proposal unchanged: the queue itself (`status:*`, `wave:*`,
`task-claim.ps1`, deleted since, see tag `anwisa-2.x-final`) stays in GitHub — this ADR describes it too, and it was true regardless of the
outcome of the proposal. What is cancelled: the queue is not migrated to Jira Cloud Free as the state
carrier; GitHub Issues remain the working task tracker for agents.

---

## What cannot be changed without revisiting this ADR

- The direction of status copying (GitHub → Jira, not the reverse).
- The statement "GitHub Issues is the working task tracker for agents" (it cancels the Jira-only
  proposal, not this ADR).
- The rule "not every GitHub task has a Jira card".

## Triggers for revisit

- The whole queue moves to Jira, split into separate product and development projects — then
  not only this ADR is
  revisited, but the Jira-only proposal also returns to work as the technical specification for
  the move.
- A case of two-way status sync is found (someone changes status in Jira
  by hand, and it affects GitHub) — a signal that the rule of point 3 is broken in practice, not
  a reason to change the rule.
