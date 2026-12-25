# ADR-014. How anwisa opens

**Status:** accepted (owner answers to Q1–Q4 of the 3.1 plan)
**Decision owner:** owner; the evidence and the mirror deletion are recorded by the implementer
**Scope:** anwisa 3.1; item O1 of the 3.1 plan

## Context

Anwisa opens in 3.1. The 3.1 plan asked four questions about opening; they are settled as
follows:

- **Q1, what "open" means.** Development is public; the owner sets the backlog; outside
  issues and PRs are closed to submissions.
- **Q2, license.** Apache-2.0 from the start.
- **Q3, where.** A new repository, `usov-andrey/anwisa`, in the owner's personal account. This
  answer changed on 2026-12-24; see [Changed answer to Q3](#changed-answer-to-q3).
- **Q4, history.** A new clean repository; the old repository stays as a private read-only
  archive.

## Decision

**Option C: a new public repository with fresh history; development moves there.**

- **Repository:** `usov-andrey/anwisa`. The earlier private repository held this name; it is
  renamed to an archive name, and the new repository takes the name over.
- **History:** one initial commit of the cleaned tree, then new work. The full history stays in
  the archive, unchanged (standing rule: history is not rewritten).
- **License:** Apache-2.0 (Q2). It replaces FSL-1.1-ALv2 of the earlier mirror decision.
  The Sortie patches in `scripts/anwisa/mac/` modify Apache-2.0 upstream code, so anwisa
  and its patches share one license. `LICENSE` and `NOTICE` land with the README work (plan O9).
- **Contributions:** outside issues and PRs are not taken (Q1); Sortie acts only on the owner's
  tasks.

## Changed answer to Q3

**Decision, 2026-12-24.** The public repository belongs to the owner's personal account, not to a
separate organization, because the owner wants the project to be seen as his own. The first
answer was a new repository in the organization that owns the two GitHub Apps. It rejected
renaming the earlier repository and reusing its name; that rename is now chosen. The organization
still owns the Apps and the rehearsal repository.

**Cost.** GitHub redirects a renamed repository's old address only until another repository takes
the name. From that moment every old commit pin, install and link that uses `usov-andrey/anwisa`
for the earlier repository reaches the new one, which has none of the old commits, issues or pull
requests. Until every consumer pins a commit of the new repository, its old pins and the old links
stop resolving. Q1, Q2 and Q4 are unchanged.

## Amendment, 2026-12-25: no automatically filed issues

**Decision, 2026-12-25.** Nothing automated opens an issue in this repository: no workflow, no
script run by CI or on a schedule, and no agent or hook of an install. A comment that the
execution layer makes in the course of work on an issue the owner opened or approved, or on a
pull request, stays allowed: it is part of that work. A pull request comment always counts as
part of the work. What used to arrive as a new issue, or as an automated report comment on an
issue, goes to the run log and the job summary (`scripts/verify-findings-report.ps1` for
`verify-main` and `verify-daily`) or into the pull request body. A consumer repository that runs
the same scripts for itself keeps filing into its own repository.

**What refuses here.** Each path that would open an issue in this repository refuses before any
GitHub call: the intake (`scripts/lib/issue-intake.ps1`, `scripts/issue-intake.ps1`), with its
repeat comment on an open finding and every script built on it; `scripts/daily-red-to-issue.ps1`;
`scripts/interactive-submit.ps1`; `-OpenIssue` of `scripts/verify-profile.ps1`; and the install's
`queue-child.py`. The automated report comments stop too: `-PostComment` of
`scripts/verify-frequency-audit.ps1` refuses, and `scripts/triage-apply.ps1` prints the signal of a second stale-claim
release in its own output instead of commenting in another issue. The repository is matched as
owner/name in any case and spelling (`github.com/owner/name`, an https or ssh URL, a trailing
`.git`).

**Pull request comments.** Kept, as part of the work: `scripts/lib/blind_read.py` posts its
`Blind-Read:` comment on the pull request it read; `outside-pr-close.yml` closes an outside pull
request with a comment; `scripts/pr-mergeable.ps1` only reads the pull request. When review
rounds stop converging, the install's `hooks/reaction-triage.sh` opens no decision issue here: it
posts the same decision request as a comment on the pull request, once per rejected round,
takes the original issue out of the queue, and the owner decides there. A `split` outcome files no child: the unmet
criteria go into the `Risks and what is left` section of the pull request body under the heading
`Unmet criteria for the owner`, for the owner to decide. Suppressed although allowed:
`scripts/expedite.ps1` posts neither its reason on the expedited issue and pull request nor its
preempt log on a preempted pull request; both go to the run log and the job summary, and only
the labels change.

**Cost.** A red `main` here no longer opens a `main-red` task; the merge hold stays, through the
failure status of `verify-main-hourly`, and the failed items are in that run's log and job
summary. Flaky tests and non-code findings are no longer deduplicated into one open issue each:
they live only as long as the run logs and artifacts are kept, and a repeat shows only by
reading the runs. `scripts/interactive-submit.ps1` is unavailable in this repository: an
interactive document goes up as an ordinary pull request.

## Options considered

| | A. Flip the earlier repository to public | B. Clean mirror to a separate public repository | **C. New public repository, fresh history (chosen)** |
|---|---|---|---|
| What becomes public | The whole history: every commit, branch and PR ref, every issue, comment, PR and review, and the workflow-run logs | One snapshot commit per publication, built by a drop/redact manifest | One initial commit of the cleaned tree, then new work |
| Where development happens | Public | Private; the public repository is a dead drop | Public |
| Docs make sense to a reader | No: references to a tracker they cannot see | No: the same references, now dangling | Yes, after the plan's O8 |
| Ongoing cost | — | Manifest and pipeline forever, two sources of truth | One cut-over (plan O10) |

**A is rejected: history and tracker cannot be cleaned in place.** Scans of every text blob on
all refs found no live secret, but the history carries private data: personal and work e-mail
identities, an employer's name, local workspace paths, server addresses and a snapshot of a
private game's working tree. The tracker holds the same kinds of data, plus session IDs and owner
quotes, mostly in Russian. A rewrite would change most commits and every SHA that game pins and
links point to, and GitHub keeps the old objects reachable through read-only `refs/pull/*`. A
fresh history publishes only the cleaned tree, leaves no reference a reader cannot follow, and
needs no redaction pipeline to maintain; the full history stays in the archive.

**B is rejected: it shows the code but does not open the project.** A snapshot mirror leaves
development and issue tracking private, so a reader gets code whose links point into a tracker
they cannot see, and every path move breaks the built copy again. Q1 asks for the project itself
to be open, which a mirror cannot give.

**C is the only option where outsiders see a working project without the private history and
tracker.** The tree is cleaned once and a gate keeps it clean (below).

## What stays private

- **The archive:** the earlier repository, renamed and read-only after the cut-over, with its
  history, tags (`anwisa-2.x-final`, `factory-v1.7`), branches and PR refs.
- **Its tracker:** issues, PRs, comments, reviews, labels, milestones and workflow-run logs. None
  move. Amended 2026-12-25, owner decision: none is re-filed either. The archive's open issues
  were closed there, and an issue in this repository is opened only with the owner's consent.
- **Plans, metrics, journals and operational receipts:** these stay in the private archive's
  history. Before the cut-over, remove the records from `main` and empty the `archive` list in
  `scripts/standalone-docs.json`. The cut-over copies the resulting `main` tree as-is. That tree
  must read without the tracker:
  `scripts/standalone-docs-check.ps1` is red on a tracker reference, and on an owner quote
  outside `docs/decisions/`.
- **Private ops data:** host addresses, SSH users and ports, `ciHosts` of a consumer's
  `.anwisa/factory.json`, runner registrations, branch protection snapshots, install paths and
  accounts, and where secrets live. Operations data describes where anwisa runs, not what it is,
  so it stays out of this tree. Amended 2026-12-25, owner decisions "the repository must be one"
  and "the VPS must be reachable from every device": there is no separate ops repository. The
  CI host tooling (`scripts/vps/` with its runbook, and `scripts/ci-host-diagnose.ps1`) is in this
  tree and names hosts only by SSH alias. Every device keeps the host addresses, SSH users and
  ports in its own SSH configuration, with its own key. The reviewer repository list and the
  protection canons live in a local directory of the machine that runs the installs (the
  install receipt's `repository_inputs`), outside this tree and outside any repository. This repository runs
  on GitHub-hosted runners only; no self-hosted runner is registered to it.
- **Consuming repositories:** each one owns its visibility, runners and delivery of its own code.
  The public tree names none of them.

## Changes made by this decision

- **The mirror pipeline is deleted:** the export script, its tests, `publish/manifest.json` (the
  drop/redact manifest) and the `publish/public/` overlay (FSL `LICENSE.md`, `NOTICE`, a README
  describing the retired loop, `CONTRIBUTING.md`, `SECURITY.md`). They remain in the archive's
  history and in tag `anwisa-2.x-final`. This re-checks row 13 of
  [ADR-013](ADR-013-sortie-execution-layer.md).
- **`scripts/publish-scan.ps1` stays** as the scanner for the public tree. Its allowlists
  (`allowedNetworks`, `scanAllowlist`, `markerExceptions`) move from the deleted manifest to
  [`scripts/publish-scan.json`](../../scripts/publish-scan.json), minus the exception for the
  deleted test. Plan O5 makes it a required PR gate over the whole tree. Until then no PR check
  scans the whole tree: the deleted export test was the only one, and it scanned the
  manifest-filtered copy, not the tree that will be published.

## Secrets, identity and settings checklist

Plan O4. The owner applies it; `scripts/repo-protection-audit-check.ps1` checks the
repository parts against a versioned canon. A deliberate settings change lands with a PR that
edits the canon.

**The archive, the renamed earlier repository** (plan §4.3):

- [ ] Delete all six Actions secrets once nothing uses them: `CLAUDE_CODE_OAUTH_TOKEN`,
  `ROUTINE_FIRE_URL`, `ROUTINE_FIRE_TOKEN`, `REVIEWER_GH_TOKEN`, `CODEX_AUTH_JSON` and
  `SORTIE_GH_TOKEN`. Deleting a secret does not revoke it: also revoke each token at its issuer
  and sign out the ChatGPT session that `CODEX_AUTH_JSON` holds.
- [ ] Check: `pwsh -NoProfile -File scripts/repo-protection-audit-check.ps1 -CanonPath <private-archive-canon> -Repo <owner/archive>`.

**The owner's GitHub account** (Settings → Emails; no API, so the audit cannot see these):

- [ ] "Keep my email addresses private".
- [ ] "Block command line pushes that expose my email". Local `git config user.email` for anwisa
  work becomes the account's `@users.noreply.github.com` address, or pushes are refused.

**The new repository**, first as the private rehearsal (O10). The
[public baseline](../../scripts/repo-protection-canon.json) goes in the private input directory with the reviewer App publisher filled in.

- [ ] Code security: secret scanning and push protection on.
- [ ] Dependabot alerts on.
- [ ] Private vulnerability reporting on.
- [ ] Actions → General → fork pull request workflows: "Require approval for all external
  contributors".
- [ ] Actions → General → workflow permissions: read repository contents only; "Allow GitHub
  Actions to create and approve pull requests" off.
- [ ] No Actions secrets.
- [ ] Branch protection on `main`: required status checks are every `required: true` context of
  [`scripts/required-checks-manifest.json`](../../scripts/required-checks-manifest.json) with
  GitHub Actions as the source, plus `anwisa/review-required` with the reviewer App
  (`anwisa-reviewer`, O13) as its only source, so no other publisher can satisfy it; the App id
  is the `publisherAppId` in the private canon; include administrators; no force pushes;
  no deletions; no code-owner review (O13).
- [ ] Tag ruleset: all tags with no exclude patterns, enforcement active, restrict deletions,
  restrict updates, block force pushes, no bypass list. A pinned release tag cannot be moved or deleted without editing the
  ruleset.
- [ ] Check, with a token that has admin access to the repository:
  `pwsh -NoProfile -File scripts/repo-protection-audit-check.ps1 -RepositoryInputs <absolute-path> -Repo <owner/name>`.
  Exit 0 is green; 1 lists each drift; 2 means a setting could not be read, which is not green.
  O10 records the run on the rehearsal repository and again at the cut-over.

## Consequences and re-check

- The rest of 3.1 builds on this record: public CI on GitHub-hosted runners (O2), Sortie acting
  only on trusted authors' text (O3), secrets and settings (O4), the tree gate (O5), the optional
  game profile (O6), English (O7), standalone docs (O8), README and install path (O9), the
  cut-over (O10), the visibility flip by the owner (O11), and the implementer and reviewer as
  GitHub Apps (O12, O13).
- Apache-2.0 lets anyone use, change and sell the code; a released version cannot be taken back
  (plan §9, risk 8).
- Re-check if the owner reverses Q1–Q4, or if `usov-andrey/anwisa` cannot be used. Revocation
  follows [the decision log rules](README.md).
