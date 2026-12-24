# GOALS.md canon

> **Goals and KR are suspended.** They are not working;
> no measured source exists after the move to Sortie, and work proceeds without them.
> They will be redesigned from scratch in 4.0.
> The text below is historical, not an active requirement.

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, together with its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

## Decision

The factory and each target project work from a goal, the goal expressed as a metric —
constant for the factory (anwisa: a target's development velocity, with its key results),
stage-dependent for a target project (changed only by an explicit owner decision on stage
change).

## Format

Every repository carries one `GOALS.md` at its root, in English (the repository language, AGENTS.md §Language),
with exactly six sections, each non-empty:

1. **Goal** — one sentence, the outcome the repository's work exists to move.
2. **Metric** — name, formula, and source of the number (a script, a file, or an issue —
   whichever actually produces it today; a metric with no computing script yet cites the
   issue that recorded the number by hand), and who computes it and when.
3. **Current value** — the number, its measurement date, and a link to the measurement
   (a CSV row, a digest issue, or the issue that recorded a manual baseline). Two extra lines
   in this section, both machine-read by `scripts/goals-check.ps1`:
   - `Date: <YYYY-MM-DD>` — the measurement date (required).
   - `Update cadence: <N> days` — how often this repository re-measures the metric
     (optional; omitting it defaults to 2 days — see "Freshness" below).
4. **Period target** — the number and date this period targets; for anwisa "higher than
   last week on every KR", for a game stage the stage's own target value.
5. **Revision** — who may change the metric (owner only) and when (a stage's stop condition
   for a game, the weekly review for a constant-metric project), with a link to that decision.
6. **What moves the metric now** — up to five open issues the PM judges as the current main
   drivers of the metric; everything else is backlog. Each line names the issue as `#<N>` (or
   `<repo>#<N>` for a cross-repository reference) — `scripts/goals-check.ps1` parses exactly
   this shape.

## Before editing

`GOALS.md` sits in more than one role's mandatory chain (`docs/roles/pm.md` and
`the retired model dispatcher role` both link it directly), and each role has its own, tighter
ceiling in `scripts/context-size.ps1`'s `$script:RoleCeilings` — the file's real writable
room is set by whichever of those roles is tightest, not by `GOALS.md`'s own size alone. A
number written here would go stale the moment either role document's own prose changes, so
this section names the check instead of a figure: before editing `GOALS.md`, run
`.\scripts\context-size.ps1` and read the margin it reports for `GOALS.md` in every role that
lists it. An over-ceiling run additionally spells out, per role, "shrink by N chars" plus
each shared file's margin in every other role that reads it, so a shared file's tightest
ceiling is visible before the edit instead of after a failed CI run.

## KR source of record

For anwisa, the shift-velocity CSV in the private archive is the source of measured KR values.
`GOALS.md` defines the relevant fields. The CSV
records one row per shift, while the weekly review compares the applicable rows for the current
and preceding week. A value recorded by a manual audit is evidence for reconciliation, not a
second source for KR reporting.

Parallelism fields ending in `_estimate` are not live-agent measurements: the legacy transcript
rule keeps unconfirmed background-agent intervals open through the transcript end. Those values
cannot establish the zero-agent or at-least-N KR. Keep the historical figures for auditability,
but mark them as estimates and do not compare them as measured KR values until there is independent
termination evidence.

`measurement_complete` records whether all required GitHub reads succeeded: `true` is a complete
row, `false` is an explicitly allowed partial row, and `legacy` means the old row predates this
marker. The retired shift-velocity freshness gate rejected `false` (tag `anwisa-2.x-final`);
a partial row is not a current measurement.

## Freshness (and why it is not a flat 2 days for every project)

AC-2's own wording is a flat "not older than 2 days". Applied literally
to a metric whose own declared measurement cadence is weekly (anwisa's a consumer velocity, reviewed
every Monday per the weekly batch review — `weekly-batch-review.md`, since deleted, tag `anwisa-2.x-final`), that flat
rule makes `GOALS.md` read as stale on every day but the review day itself, which would turn
`scripts/goals-check.ps1` red in `verify.ps1` for a reason that has nothing to do with this
PR's own change — the exact class of self-inflicted red gate this harness's `verify.ps1`
discipline exists to prevent (skill dev-process §1 — "red = hard blocker", not something to
tune around after the fact).

Resolution: freshness is judged against the metric's own declared cadence plus a fixed
2-day grace, not against a flat 2 days for every project — `Update cadence` states
that cadence; a file that omits the line gets the literal AC-2 default (2 days + 2 days grace
= 4 days), so a project that never declares a cadence still fails fast on genuine staleness,
matching AC-2's own fixture behavior. anwisa's own `GOALS.md` declares 7 days (its metric's
own weekly cadence).

## `scripts/goals-check.ps1`

Two check families, run by one script, kept apart the same way this repository already keeps
every other tracker-state check apart from its purely textual ones (see
`defect-triage-check.ps1`'s own headers, "MECHANISM (Historical reference: tag `anwisa-2.x-final`.)
CHOICE" — a check that reads live GitHub issue state is never wired into `verify.ps1`, only a
deterministic, source-text-only check is):

- **Structural + freshness** (no network call): the file exists, all six sections are
  present and non-empty, `Current value` carries a parseable `Date:` line, and that date is
  not older than its declared (or default) cadence + 2 days. Deterministic and offline —
  this is the part `scripts/verify.ps1` calls, with `-SkipMovers`.
- **Movers validity** (needs `gh`): every issue named under "What moves the metric now" is
  open and carries `status:next` or `status:in-progress`. Run with `-Repo`/live `gh`, from the
  dispatcher's digest tick — never from `verify.ps1`,
  for the same network-dependency reason stated in the defect-triage check header (not re-derived here — skill dev-process §Rule 3, "rationale lives once").

Exit code is 0 when every check that ran passed, non-zero otherwise (both families use real
exit-code semantics — this script is not the always-exit-0 advisory shape those triage
scripts use, because AC-2 itself needs a real pass/fail signal a Pester test can assert on).
A `gh`/network failure inside the movers check becomes `SKIPPED: <reason>` and does not by
itself flip the overall exit code — only a *real* answer from `gh` (issue is closed, or lacks
the label) does.

## Who reads this first

`docs/roles/pm.md` and `the retired model dispatcher role` each
name `GOALS.md` as the first file their role reads, ahead of everything else in their own
Required Reading Order.

## Pairing across repositories

A target project's own `GOALS.md` names this file (`docs/process/goals.md`) as its format's
canon.
