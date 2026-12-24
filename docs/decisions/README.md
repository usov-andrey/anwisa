# Decision log format (docs/decisions/)

**Not required reading** — not linked from any role's Required Reading Order on purpose: the
per-role context-size budgets already stay tight without it
(`scripts/context-size.ps1`). Read this when writing, revoking, or superseding an ADR here.

**Format.** Decisions are files in this repository, in its own free-text format, with the status
vocabulary below. MADR and GitHub Discussions were considered and not used.

## Status vocabulary (AC-6)

An ADR's `**Status:**` line uses one of these five. (A later task's verdict label, e.g.
"confirmed"/"changed", is a check layered on top of one of these — not a sixth status.)

- **proposed** — drafted, owner has not confirmed it yet. Do not build against it.
- **accepted** — owner confirmed. Default active state.
- **rejected** — owner considered and turned it down. Kept for history, never active.
- **revoked** — was accepted, stopped holding (owner reversed it, or the code diverged and the
  owner ruled which side wins). Pairs with the revocation section below.
- **superseded by ADR-N** — a specific later ADR explicitly supersedes this one; both files stay.

## Revocation rule (AC-7)

1. The public tree keeps its ADRs, rewritten neutrally, under the same numbers. The full original
   text and history of every ADR are in the history of the archive repository, the private
   repository this one was opened from ([ADR-014](ADR-014-how-anwisa-opens.md)).
2. A number is never reused, even for a revoked or superseded ADR.
3. Revocation or supersession is recorded in the ADR itself, as an appended section
   (`## Revocation of ADR-N`) stating the decision and the checkable discovery below. The
   decision text above it is not rewritten to match.

## Revocation reason format (AC-9)

Two separate sentences, not one blended clause:

- **Decision** — the decision that changed the status, and its reason. What changed the status.
- **Discovery** — a separate sentence naming the checkable fact that made it necessary: a
  command (`git grep ...`) or a `file:line` reference. Why it was necessary.

Never write "ADR-N revoked because the code doesn't have it" as the sole reason: that collapses
the two and reads as though the file itself is now false. It isn't — it is a correct record of a
past decision; only the decision's match to today's code changed.

## Index of recent ADRs

- [ADR-014](ADR-014-how-anwisa-opens.md) — anwisa opens as a new public repository `usov-andrey/anwisa` with fresh history under Apache-2.0; the earlier repository of that name is renamed and becomes the private archive; the mirror pipeline is deleted (accepted).
- [ADR-013](ADR-013-sortie-execution-layer.md) — Sortie is anwisa's execution layer; disposition of the legacy loop and retained safety/delivery mechanisms (accepted).
- [ADR-012](ADR-012-library-code-delivery-to-game-repos.md) — library code reaches game repositories by an `anwisa@pin` checkout, locally and in CI; no copies, no lock sync (accepted).
