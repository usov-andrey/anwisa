# Context budget: admission principles for mandatory reading

Model dispatcher session references below are historical. Sortie
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, together with its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

Mandatory role reading grows one reasonable sentence at a time unless each addition must pay for itself; these principles keep it from growing back after a cut. This
document is NOT mandatory reading — it is the review criterion for any PR that edits a
file in a role's required-reading chain (`AGENTS.md`, `docs/roles/*.md`,
`.claude/skills/dev-process/SKILL.md`, `docs/factory.md`,
`docs/factory-version-chain.md`).

## General rules — any mandatory file

1. **Contract, not chronicle.** A rule is one imperative plus its issue id as provenance.
   Incident narratives, superseded text, "how it used to work", and rationale beyond one
   clause live in the issue/PR/git history — never in the file. Deleting history from a
   mandatory file requires no sign-off; adding it back does.
2. **One fact, one place.** If a script prints it, computes it, or gates on it, the file
   does not restate it — it names the script and what to do with its output. A mandatory
   rule that a script could express is a script, not prose. Live state (runner
   fleet, current counts, issue numbers that rotate) is never hardcoded — the file says
   how to look it up.
3. **Admission = replacement.** New mandatory prose either fits under the role's ceiling
   (`scripts/context-size.ps1`) or explicitly deletes/replaces existing prose in the same
   PR. Ceilings are never raised to admit text; text is cut to fit the ceiling. A temporary ceiling bump is debt
   with a named closing PR, nothing else. **Net-zero:** a PR that adds a
   line to any file in a role's required-reading chain removes at least as much from that
   same chain in the same PR, or states in its own body why the addition is necessary and
   what shrank elsewhere in the chain instead — otherwise the pool refills within a week of
   the previous cut, as it did after the first cut.
4. **Point-of-use references.** A large reference doc never enters the chain; the role
   file links it at the step where it is needed, to be read on demand. Decision history
   lives in issues; the file carries the compressed rule and the pointer.
5. **Test anchors are part of the budget.** A section a test asserts must stay — or the
   test moves in the same PR. Never grow a file to satisfy an anchor a table row would
   satisfy.

## What each file admits

- **`AGENTS.md` (router):** the role table, language rule, verification entry point.
  Nothing role-specific.
- **`CLAUDE.md`:** a generated `@AGENTS.md` pointer, capped at 100 characters; it is
  intentionally outside `requiredReadingChain` because it admits no independent policy.
- **`docs/roles/<role>.md`:** only that role's contract — boundaries, startup, the cycle,
  and tracker conventions whose violation has already cost an incident. Not: other roles'
  duties, script output walkthroughs, history.
- **`.claude/skills/dev-process/SKILL.md`:** only what every role shares — principles,
  role boundaries, task contract shape, the forbidden-without-owner list, definition of
  done. Not: any single role's step-by-step detail (that is the role file's job). Not every
  role's required reading either: a role that never implements or
  reviews by its own Boundaries section (dispatcher) restates the one sentence it needs
  locally instead of pulling in the whole skill.
- **`docs/factory.md`:** the version chain, read whole by `docs/roles/pm.md`. Not: process
  rules.
- **`docs/factory-version-chain.md`:** the same version chain's own section only, split out
  so `the retired model dispatcher role` — which needs just "which milestone is
  current" — is not billed for the rest of `factory.md`'s compatibility-entry prose. Kept in
  sync with `factory.md`'s own copy by `scripts/factory-version-chain-sync-check.ps1`,
  not by hand.
- **Everything else under `docs/`:** discover-on-demand, never linked from a
  Required Reading Order section (`context-size.ps1` walks those links and bills them).

## Enforcement

`scripts/context-size.ps1` enforces the size. The reviewer App uses `review-policy.json`
to require independent review for changes to mandatory files and reports the verdict
through `anwisa/review-required`. The reviewer applies this document's criteria to the
changed files.
When in doubt: delete, point to the issue, keep the imperative.
