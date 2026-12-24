# Anwisa Roadmap

**Status:** canonical durable sequencing. GitHub milestones, issues, PRs and checks own live state.
**Architecture:** [ARCHITECTURE.md](ARCHITECTURE.md).
**Execution decision:** [ADR-013](docs/decisions/ADR-013-sortie-execution-layer.md).

Sortie on the maintainer's Mac is the execution layer. Mechanism-by-mechanism decisions
live only in ADR-013.

## Releases

| Release | State | Boundary |
|---|---|---|
| 3.0 — Sortie as the execution layer | Delivered | Sortie dispatches work, review and CI reactions; anwisa's own execution loop is removed. |
| 3.1 — The public repository | Delivered | Development happens in `usov-andrey/anwisa` with fresh history; the earlier repository is a private archive ([ADR-014](docs/decisions/ADR-014-how-anwisa-opens.md)). |
| 4.0 — Future features | Candidates | Features admitted by consumer need. WSJF is one candidate, not the definition of the release. |

Earlier 1.x–2.x lines are historical groupings, not prerequisites that force obsolete
queue, telemetry, memory or learning subsystems into existence.

## 3.0 — Sortie as the execution layer

Delivered:

1. ADR-013 records the decision and the disposition of every mechanism of the earlier loop.
2. Sortie is built from a pinned upstream release with Anwisa's patches in one command.
   Installations render from the template and an input manifest; drift is detected, and CI
   validates the template, hooks and reaction handoffs.
3. Sessions read roles and shared scripts from the installation's pinned clone. Roles follow
   Sortie's stages, review keeps an independent reviewer identity, and PR body requirements
   are checked locally before publication and enforced in CI.
4. The factory loop, claims and Consul coordination, the old PR routing and the periodic PM
   loop were removed. The tag `anwisa-2.x-final` holds the last tree that contained them.

Consumers keep their manifest, commands and generated files. Their Anwisa version moves when
the operator runs `anwisa-update`, after supplier and consumer required CI
([ADR-007](docs/decisions/ADR-007-zero-copy-gate-execution.md)). Runtime and domain semantics
remain consumer-owned; kit keeps its own delivery mechanism.

## 3.1 — The public repository

Delivered:

1. ADR-014 records how Anwisa opens: a new public repository, fresh history, Apache-2.0,
   and no outside issues or pull requests ([CONTRIBUTING.md](CONTRIBUTING.md)).
2. The tree reads without the private tracker: `standalone-docs-check` rejects tracker
   references and `publish-scan` rejects private data in every tracked file.
3. The README install recipe runs end to end in CI (`readme-install`).

`GOALS.md` metric redesign is outside 3.x and belongs to 4.0.

## 4.0 — Future features

Candidates include WSJF prioritization, acceptance, a second implementer, self-improvement,
owner reporting, metrics from Sortie, and needed unfinished ADR-012 work. A candidate is
admitted only when a current consumer needs it. Do not connect dormant PM helpers merely
because code exists.

Native/platform capability first, then a ready-made solution, then the smallest custom
residual capability. Minimal contracts remain frozen until an actual consumer needs a change.
Telemetry, memory and learning have no mandatory implementation ladder.

For each proposed feature, the issue records:

```text
Observed/reproduced gap and current consumer:
Authoritative source:
Native capability attempted:
Ready-made/OSS alternative checked:
Remaining gap and smallest implementation:
Success measure:
Deletion trigger:
```

## Update rule

Issues and milestones own current counts, priorities, detailed AC and evidence. Update this
file when durable sequencing changes; update ARCHITECTURE when the system boundary changes.
Historical proposals remain provenance. Keep decision tables in ADRs rather than copying
them into the roadmap or mandatory role context.
