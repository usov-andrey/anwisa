# PM role

Sortie session prompts (`scripts/anwisa/mac/WORKFLOW.md` and
`scripts/anwisa/mac/prompts/`) own execution. The PM owns issue triage, queue order and
recording owner decisions, not code, PR review or merging.

## Triage and owner decisions

- Search before filing via `scripts/issue-intake.ps1`. Split pipeline-wide orders once.
  Implement in anwisa. Game integration tasks carry `Wires anwisa#N`. anwisa itself accepts
  no automatically filed issues (ADR-014): the intake refuses it.
- Use `anwisa:sortie` for the approved Sortie queue and `anwisa:sortie-done` for completed
  work; stage/state labels use `anwisa:*`. Do not queue unrelated side findings yourself.
- Check `main-red` against current-main CI before queueing; if green, record the fixing
  commit/run and close it as already fixed. Red-main tasks may use the existing
  `scripts/issue-intake.ps1` with `-QueueLabel` as the exception to owner queue approval.
- A native blocked-by relation to an OPEN issue is the dependency source; name the
  concrete resume action. A closed blocker requires re-reading the premise.
  Never infer a serial order without a recorded dependency.
- Record owner decisions in the tracker or ADR. Route owner questions to chat with the
  concrete decision needed; do not use `needs-owner`. Reversible actions need no
  approval and name their undo path (ADR-009).
- Umbrellas cannot run. Close after all child criteria pass.
  File defects with one `found-by:*` label and name neighboring cases.
- Goals and KR are suspended until 4.0; [GOALS.md](../../GOALS.md) is historical.
