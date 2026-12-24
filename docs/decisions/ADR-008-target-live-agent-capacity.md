# ADR-008. Dispatcher capacity is a target live-agent load, not an active-task count

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, and with it its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

**Status:** accepted
**Decision owner:** owner

---

## Context

The goal of the capacity rule is to keep paid agent capacity busy: tokens are spent efficiently
only while agents run. Host CPU load is secondary.

## Finding

The canon measured the wrong quantity. `the retired model dispatcher role` (the line
"Capacity is `< 4 active tasks (claims + open PRs) per dispatcher`") and
`capacity-check.ps1` (deleted since, tag `anwisa-2.x-final`) counted occupied slots by labels
(claims) and open PRs, not live agents. A PR blocked by an external resource (CI, evidence,
review) occupied a slot exactly like a worker that was actually running.

A PR waits on CI, evidence or review without any agent working on it, yet it still counts against
the cap. A few such PRs fill the cap, so the dispatcher reads itself as "full" while no agent, or
only one, is running, and reports the idle time as a deliberate decision; the planned work does
not get done. An earlier
finding ("capacity full with zero live agents") is the same problem from the other side: there
the label lied about liveness; here the cap's definition itself makes idling legitimate.

---

## Decision

Replace the "active tasks" cap with a **target load of N live agents**:

1. **N is the live sessions per `ListAgents`** (workers + reviewers), not claims and not open PRs.
   An open PR waiting for CI, evidence or merge does **not** occupy a slot.
2. **The owner sets N in the morning**, as one number in the shift's start prompt ("N=8 today"); if
   no number is given, N defaults to 6 for the rest of the shift.
3. **Host load (CPU, PwshCount) is never a reason to lower N silently**, because idle agents
   waste the capacity this rule exists to use: under saturation the
   dispatcher still aims for N and writes "hit the limit of resource X" in the digest; a temporary
   ceiling below N is allowed only with a recorded condition for lifting it.
4. **Mechanics**: `capacity-check.ps1` (deleted since, tag `anwisa-2.x-final`;
   `-Target N -Live M`) prints
   `LAUNCH K` (`K = max(0, N - M)`); `next-tasks.ps1` (also historical, same tag; `-Count K`,
   optionally `-ExcludeLabel <label>` for a busy resource, for example `needs:preview`) returns up to K
   eligible candidates and prints `SHORTFALL X` when there are fewer than K candidates — in the same tick
   the dispatcher reports this to the [PM](../roles/pm.md) via `SendMessage`, without deferring it to
   the next tick. Reviewers are counted and launched on a par with workers: if there are fewer live agents
   than N, all eligible reviews are launched in parallel, not one at a time.

Implemented in `the retired model dispatcher role` ("Boundaries" and "Each tick" sections),
`role-lifecycle-inventory.md`, `worker-brief-templates.md` (section "0. Dispatcher shift
start"), `shift-digest.md` (§7, shortfall/PM notice trend), `capacity-check.ps1`
(`-Target`/`-Live`, additive/back-compat mode) and `next-tasks.ps1`
(`-Count`/`-ExcludeLabel`/`SHORTFALL`). All of these are historical; see tag `anwisa-2.x-final`.

## Consequence

The old "active tasks" line in `capacity-check.ps1` (removed since; tag `anwisa-2.x-final`) stays computed and printed for
diagnostic value, but is informational only in `-Live` mode — it never gates `LAUNCH K`.
Callers that omit `-Live` keep the earlier active-task gate unchanged (back-compat, not a
second live policy).
