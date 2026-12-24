# Empty scan: which gates may report zero, and which may not

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, together with its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

Not required reading (same rule as `docs/process/gate-canon.md`, `worklogs/`, `reviews/`,
`proposals/` — skill dev-process, Documentation Discipline). The mechanism lives in
`scripts/lib/gate-scan.ps1`'s own header; this file is the register of per-gate decisions the
mechanism is applied under.

## The rule

A gate that scanned **zero** items must not report the same thing as a gate that scanned
everything and found no violation. Every path-scanning gate therefore emits one canonical line:

```
[gate-scan] gate=<name> what=<what it counts> candidates=<from the file list> scanned=<actually read>
```

and then either asserts the count is non-zero (`Assert-GateScanNonEmpty`, exit 2 with a named
reason) or does not (`Write-GateScanCount`). Which of the two applies is a decision per gate,
recorded below — never inferred by whoever reads the script next.

`candidates` and `scanned` are deliberately separate numbers. They diverge exactly in the
failure this exists for: a file list whose entries none resolve prints "Scanning N file(s)"
and reads none.

## Why this was ordered before the repository split

Splitting this repository into a game repo and a Dark Factory repo moves every file at once and
gives the new repository a different root — the precise condition under which a gate that looks
files up by path stops finding any. Until an empty scan is red, that move can silence this whole
class of gate while every check on the PR page stays green.

## Gates and what they count

Compare `candidates` and `scanned` across platforms only at the **same commit**: the counts track
the contents of the tree, not the platform, so a later commit with one more tracked `.ps1` file
moves every `.ps1` count by one. On one commit, Windows and Linux report the same numbers.

| Gate | what it counts | reports `candidates` | empty ⇒ |
|---|---|---|---|
| `link-check` | in-scope markdown files | no | **red** |
| `pin-reachability-check` | `*.ps1` under `scripts/tests` | no | **red** |
| `mojibake-check` | tracked text files | yes | **red** |
| `ps1-bom-check` | tracked `.ps1` files | yes | **red** |
| `windows-only-calls-check` | tracked `scripts/tests/**/*.ps1` | yes | **red** |
| `comment-language-check` | tracked `.ps1`/`.lua` files | yes | **red** |
| `adr-status-check` | `ADR-*.md` under `docs/decisions` | no | **red** |
| `verify-stage-id-map` | `Invoke-Step` calls parsed out of the verify runner | no | **red** |
| `declared-paths` | declared paths across the rule-file list and `.gitattributes` | no | **red** |

`pin-reachability-check` and `adr-status-check` enumerate a directory rather than consuming a file
list, and `link-check`'s `-Scope` is a list of entries (mostly directory globs) rather than of
files; reporting entries against scanned files would break the one thing the paired numbers are
for, which is comparing like with like across gates.

A backslash in a joined path is not by itself a reason for a gate to read zero files on Linux:
`Join-Path '/tmp/x' 'scripts\verify.ps1'` returns `/tmp/x/scripts/verify.ps1`, and the PowerShell
FileSystem provider normalises the alternate separator on Unix for `Test-Path -LiteralPath`. A
`-replace '/', '\'` on a path is still a fragility worth removing. What matters is the reporting
property: without `candidates` and `scanned`, nothing in a gate's output tells a gate that read
nothing from a gate that read everything and found nothing.

## AC-2 — decision per gate

### Empty is a defect (assertion, exit 2)

The seven gates in the table. Each scans a permanent structure of this repository — the tracked
`.ps1` files, the tracked text files, `scripts/tests/`, `docs/decisions/` — none of which can
legitimately be empty here. Two of them previously had an explicit green early-exit on an
absent directory (`pin-reachability-check`: "nothing to scan"; `adr-status-check`: "does not
exist, nothing to scan"); both are now the assertion instead, and both gates' own tests were
rewritten from asserting exit 0 to asserting exit 2.

### Empty is a legitimate result (count only, no assertion)

Recorded so the absence of an assertion is a decision, not an oversight:

- **Diff-driven gates** — `worklog-format-check`, `pr-size-check`,
  `roadmap-link-check`, `linked-issue-check`, `rule-answer-check`,
  `gate-removal-notice-check`. Their input is one PR's changed files. A PR that touches no
  guarded file is the normal case, not a broken scan.
  (`review-required-check` was on this list too; since deleted, tag `anwisa-2.x-final`.)
  (`worklog-existence-check` was on this
  list too; deleted along with `scripts/worklog-existence-check.ps1` — it was never wired into any tier, so its own legitimate-zero classification never had a live gate to
  attach to.) `worklog-format-check` itself narrowed to `reviews/`, `proposals/` the same
  change: `worklogs/` moved from "this diff happens not to touch it" (the legitimate-zero case
  this section is about) to "no diff will ever touch it again" (this repo does not write
  worklogs/ files) — a third case this document's taxonomy did not have a name for,
  resolved by dropping the directory from the gate's scope rather than asserting on it.
- **Tracker-driven sweeps** — `stale-review-check`, `finmodel-staleness-check`. "No open
  PR matches" is the kind of result these exist to report.
  The retired sweeps are archived at tag `anwisa-2.x-final`.
  (`stalled-claim-check` was on this list too; since deleted, tag `anwisa-2.x-final`.)
- **Content-level zero inside a non-empty file set** — `mesh-initial-size-check` (zero
  `MeshPart` nodes across project files that it already refuses to run without),
  `pin-reachability-check`'s pin count (zero SHA pins is fine; zero *files* is not — that is the
  assertion above).
- **Manifest-driven gates** — `hook-gates-check`, `pester-gate-check`, `pwsh7-requires-check`,
  `gate-scan-usage-check`. These already fail loudly on an empty or
  missing manifest; no change needed.
- **Already asserting before this issue** — `exec-bit-check` ("returned no tracked files …
  which means the check is looking at the wrong thing") and `test-shim-selection-check` ("the
  gate has nothing to look at, which is a failure, not a pass"). They are the precedent this
  issue generalises, not new work.
- **Loud on a missing scope already** — `place-leak-check` (its own header explains why it
  refuses to treat a missing mount as zero) and `the project-specific comparison`.

## AC-3 — proof by mutation

`scripts/tests/gate-scan.tests.ps1` runs every one of the seven gates against a deliberately
unresolvable path and asserts exit 2 plus `scanned=0` in the output — an empty `-RepoRoot` for
the directory-scanning gates, a `-Files` entry that resolves nowhere for the list-scanning ones.
Before this change every one of those invocations exited 0 with an "ok" line. The test runs
inside `scripts/tests/`, so `verify.ps1` re-proves it on every run rather than it being a
transcript pasted into a PR.

## Known gaps, tracked

- **Scan line in future gates was prose-only — closed.** That a *future* scanning gate emits the `[gate-scan]` line used to be
  enforced by this document's last section and nothing else — prose-only rules have failed here
  before. Each gate marked `scanUsage` now has its call checked as described below.

## Adding a scanning gate later

Emit the `[gate-scan]` line — that part is not optional, it is what makes the count visible at
all. Then pick a side and add a row above. Removing an assertion is a decision to record here
with a reason, not an edit to make quietly in the gate.

**Machine-checked, not prose-only.** Set `"scanUsage": true` on the gate's
entry in `scripts/gates.json` in the same change (ADR-007 Decision item 8 - this
manifest folds in what used to be the separate `scripts/gate-scan-declared.json`, deleted).
`scripts/gate-scan-usage-check.ps1` reads that flag and fails (exit 1, named by file) any
flagged script that does not call `Write-GateScanCount` or `Assert-GateScanNonEmpty` — a gate
declared here but left without `scanUsage: true` in `scripts/gates.json` is invisible to the
check, so both edits land together, not just this table.
