Not required reading (same rule as `docs/local-ci.md`, `docs/process/gate-canon.md`,

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, together with its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).
`worklogs/`, `reviews/`, `proposals/` — skill dev-process, Documentation Discipline). Read
this when you author or review a PR that adds a new entry to branch protection's
required-contexts list (equivalently: flips an entry in
`scripts/required-checks-manifest.json` from `required: false`/absent to `required: true`).

# Adding a required context without blocking every open PR

## The mechanism this rule closes

Branch protection's required-contexts list is global: the moment a new entry is added,
GitHub starts demanding it on the head of **every** open PR, including one whose last
`pull_request`-triggered run predates the merge that added it. That PR's head then carries
no entry at all for the new context — neither a commit-status nor a check-run — and GitHub
holds it `mergeStateStatus=BLOCKED` regardless of how green everything else is.

The incident: a PR added `light-gates` to the required list. Every
open PR whose last CI run predated that merge sat `red=none` (per
`pr-lane-status.ps1`'s read at the time; script since deleted, tag `anwisa-2.x-final`) yet `mergeStateStatus=BLOCKED`, with nothing
in the harness noticing until a human read the raw GitHub state by hand. The mechanical side
(`missing=` reporting) was fixed separately — this document is the process rule for the PR that CAUSES a new required context to
appear, so the same class of incident is caught before merge rather than unstuck after it.

## The rule

A PR that adds a new required context (branch protection, or flips a
`scripts/required-checks-manifest.json` entry to `required: true`) must include, in its own
body, a section naming:

1. Every open PR that will need a fresh `pull_request`-triggered run once this PR merges
   (in practice: every open PR whose last such run predates this PR's merge — `gh pr list
   --state open --json number,headRefOid` plus a look at each PR's own run history is enough
   to enumerate them at review time).
2. Who re-runs them: no automatic recovery check is provided. The PR author or dispatcher
   names the person who will request fresh runs; a context sourced from `verify.yml`, or added
   to branch protection without going through the manifest, must say so explicitly (a
   worker/dispatcher does it by hand, or a follow-up issue is filed).

`required-context-addition-notice-check.ps1` is the advisory, (Historical reference: tag `anwisa-2.x-final`.)
non-blocking check for this: given a PR's base/head SHA and
`scripts/required-checks-manifest.json` at both, it flags a PR whose head gained a
`required: true` entry the base did not have, when the PR's own body carries no such
section. It is deliberately **not** wired into `.github/workflows/pr-gates.yml` as a required
context in this same change (adding a new REQUIRED context is exactly the class of event this
document is about — wiring the very check this document exists to introduce as required in
the same PR would immediately create a fresh instance of the `light-gates` incident for every open PR
that predates it). Promoting it to required is a separate, later decision, taken only once
the current queue of open PRs has been rerun past this exact change.

## What this does not cover

Removing a required context (covered by `scripts/gate-removal-notice-check.ps1`); a context that goes red for an ordinary code-defect reason (that stays the worker's
diagnosis, per `docs/roles/worker.md`).
