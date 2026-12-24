# ADR-007. Zero-copy, zero-knowledge gate execution: every gate runs inside the consumer's own CI, from an `anwisa@pin` checkout

**Status:** accepted
**Decision owner:** owner
**Basis:** the credential facts in "Established fact" below

---

## Context

`anwisa` supplies gates to other repositories (consumers). This ADR decides how those gates run
there, under these constraints:

1. **Zero knowledge of the consumer.** The project knows about `anwisa`; `anwisa` knows nothing
   about the projects that use it, carries no dependency on them and keeps no registry of them. A
   dependency from the supplier toward its consumers is what this mechanism must not create.
2. **Zero copies.** A gate's logic lives in one place; copies in consumers diverge fast
   (Alternative B).
3. **Cross-repo read access** for a consumer's checkout of `anwisa` is a fine-grained PAT,
   read-only on `anwisa`, stored as a secret in the consumer.
4. **One-command onboarding.** One command must connect a new repository to the factory.
5. **No pipeline latency regression** ("Cost" explains the expected saving; measurement is open).
6. **A GitHub organization is deferred** until a third project onboards.
7. **`anwisa`'s own gate list is in scope.** Gate lists kept by hand in several places drift apart,
   and this mechanism would ship that duplication to every consumer (Decision item 8).
8. **Thin kernel.** `anwisa` is a constitution, a safety kernel, adapters and tests; anything that
   is not a contract, gate, verification, adapter or test is a candidate to not build or to delete
   (formula in `docs/factory.md`). Two standing rules bind every core integration, this one
   included: access to code is limited to OpenAI, Anthropic and Google (which constrains any
   credential or App vendor, Alternative E included); and no consumption-billed or per-token
   billed tooling (which is why `anwisa`'s workflows run on a self-hosted runner).

Before deriving an operational answer, check whether this repository already runs one: the
`permissions:` block this mechanism needs was already in `.github/workflows/pr-gates.yml`, and the
status carrying `main`'s greenness was already in `.github/workflows/verify-main.yml`. Reasoning
from first principles got both wrong in earlier drafts; it is for questions with no live answer,
such as the credential facts below.

---

## Decision

Adopt the **consumer-driven, registry-free** mechanism over a **witness** (Alternative A).
`anwisa` never runs a job whose subject is a foreign repository's PR; the foreign repository runs
`anwisa`'s gates against itself.

### 1. Manifest lives in the consumer, not in `anwisa`

Each onboarded project carries `.anwisa/factory.json`: the pinned `anwisa` commit (a SHA, not a
branch, because branches move under you), a maximum pin age past which the pin itself counts as
stale (Decision item 3), the enabled gate sets, the label-dictionary mapping, and a project
identifier that namespaces runtime state. This is the project's own "line in a registry"; it lives
in the project because a registry inside `anwisa` is forbidden (Context, point 1).

### 2. A thin workflow in the consumer runs every gate, against itself

On each PR the consumer's workflow checks out `anwisa@<pinned-sha>` with the read PAT, invokes
`anwisa`'s gate scripts from that checkout with `-Repo` pointed at itself and `-PRNumber` from its
own event, and publishes every required status to its own commit. One checkout and one credential
cover both the PR-level gates (`linked-issue`, `roadmap-link`, `pr-overlap`, `rule-answer-check`,
`gate-removal-notice`, `review-required`, `review-required-recompute`; the last two since deleted,
tag `anwisa-2.x-final`) and the tree-reading gates (`link-check`, `mojibake`, `ps1-bom`,
`comment-language`, `exec-bit`, `adr-status`, `context-size`, etc.). No witness, no `anwisa`-side
job about a foreign PR, no `anwisa`-side runner load from consumer traffic. **`context-size` is the
one exception**: excluded for a consumer without local `docs/roles/<id>.md` ("Left open,
deliberately").

### 3. Operator-owned version changes through anwisa-update

Versions move only when the operator runs `anwisa-update --version <sha|latest>` with explicitly
selected install directories. This supersedes an earlier hourly pin channel with an independent
pin-review session. The watchdog reports available versions but never opens or merges pin PRs.
There is no supplier-side consumer registry.

`latest` selects the newest `anwisa` main commit with a successful `verify-main-hourly` status and
a completed successful `verify-main` Actions check (app 15368). Cancelled no-op supplier runs do
not hide a successful push; queued, running, missing or failed verification cannot supply a
version. An explicit SHA must identify a green main commit.

For each caller-selected games install, the command uses its existing gh/git identity and renders
from the target pin on consumer main, in disposable clones. Allowed changes are
`.anwisa/factory.json`, generated workflows, exact pin replacements in declared consumer-owned
workflows, and paths declared by `scripts/migrations/pin.json`. Migrations are idempotent scripts
taking `-TargetPath`; each declares its complete file list. A reused PR's entire tree must equal
fresh generation on its own base. Foreign update PRs and edited trees are refused. The branch is
`anwisa-update/<full-sha>` with `no-issue`.

The command requests `gh pr merge --auto --squash --match-head-commit <head>`. GitHub merges only
after the consumer's required checks pass. Enable repository Allow auto-merge. Pin/generated-file
paths use mode `auto` in the consumer's `review-policy.json`; other paths retain their policy.
Remove pin-only CODEOWNERS requirements that would block this explicit update. No review session
or watchdog merge participates. Required CI and protection stay enforced; a newer requested
version supersedes an older update PR only after its replacement has auto-merge enabled.

The same selected version updates the caller-selected Mac installs through the installed
admission/drain boundary. Existing sessions finish naturally before replacement; failure leaves an
explicit result and the command can be rerun. A pin-only PR does not establish live install
health: check each install's drift and running version separately.

**Rollback.** Run `anwisa-update --version <previous-green-main-sha>` with the same explicit
directories. Historical pins use their own generator through the legacy adapter. The command and
consumer CI enforce the same generation and verification rules.

No pin may go stale unnoticed: the manifest's maximum pin age (Decision item 1) is checked by the
consumer's own onboarding conformance check, which reds an old pin.

### 4. Onboarding is one idempotent command, run by a human, from the consumer's own checkout

`pwsh <anwisa-checkout>/scripts/onboard.ps1`, run from a checkout of the **target** repository,
writes the manifest with the current pin, adds the thin workflow and removes the legacy Actions pin
schedule, creates the label dictionary, configures branch protection with the required contexts,
checks for the PAT secret (walking a person through creating it if missing; the token value is
entered by a person, never handled by an agent), runs the conformance check, and prints a "done /
still manual" report. Re-running converges toward conformance without duplicating anything. Later
artifact refreshes belong to the consumer installation. A person invokes it from the consumer's
checkout; `anwisa` never reaches out to a list on a schedule ("Invariant: the arrow never
reverses").

### 5. Dispatcher project resolution

A session resolves a task's project from the workspace's root router (`<workspace>\AGENTS.md`),
as the worker and dispatcher roles already do. The project then self-describes through its
manifest; `anwisa` is never asked "which projects do you serve," because it has no answer.

### 6. `anwisa`'s own obligations

A pin target that is always a commit SHA; a tag cut for readability is a label resolved to a SHA
once, at bump time ("Tag vs. SHA"). A stable manifest contract: a schema change breaks every
consumer, known or not. A conformance script that runs against "whatever repository I was checked
out into" without a list of expected callers. And the duties in "Supplier obligations". `anwisa`
carries no list of who points at it, permanently.

### 7. Credential lifecycle: expiry, rotation, and detection all live at the consumer

The read PAT is provisioned once, at onboarding. Its shape costs "O(N) secrets to create/rotate as
target-project count N grows... and a leak has a blast radius across every repo it was pasted
into."

- **Onboarding**: a person creates the secret once.
- **Expiry is scheduled and silent.** Tokens minted by one person in one sitting tend to expire
  together, with no announcement to either side; the likelier way a credential dies.
- **Rotation cannot have a supplier-side notifier**, because `anwisa` does not know its consumers.
  Detection lives in the consumer's manifest or conformance check: a consequence of the
  zero-knowledge invariant, not an implementation detail.

**"Detected" means** a revoked or expired PAT fails the consumer's required status visibly, not as
the "pending" of a never-posted context ("Observable signal", items 1-2).

### 8. `anwisa`'s own gate list is one manifest, not parallel copies

**Finding:** the gate list was declared in places that did not generate each other: the
handwritten `$script:stageIdMap` and the `Invoke-Step` calls in `verify.ps1`, `pr-gates.yml`'s job
list, and separate JSON manifests (`pwsh7-gates.json`, `pester-gates.json`,
`gate-scan-declared.json`, `hook-gates.json`). Lists maintained independently diverge whenever
one is edited without the others, so meta-gates had to keep them in sync
(`verify-stage-id-map-check`, `gate-removal-notice-check`, `pwsh7-requires-check`,
`hook-gates-check`, `pester-gate-check`, `gate-scan-usage-check`).
`review-scope-closure-check` and `pr-gates-invariants-check` check real invariants and are not
among them.

These checks are not deleted. Checks that confirm a manifest's claim against the live file are a
manifest-to-surface trace and re-point at the one manifest; `gate-removal-notice-check` re-points
at `gates.json`'s `hooks`/`pesterTests` fields. What goes is **the scatter**, not the checking.

**Why this ADR's scope:** Decision items 2-4 ship `anwisa`'s gate list to every consumer.
Uncoordinated lists would multiply the duplication by the number of consumers; an ADR titled
"zero copies" whose mechanism ships internal copies would contradict its own name.

**Decision:** gates are declared in one manifest, `scripts/gates.json`: id, script path, execution
tier (verify stage / `pr-gates` job / hook / Pester suite), shell, scan-usage flags; the four JSON
manifests fold in as fields. `verify.ps1` reads its stage list from it. The objection that the map
must stay a literal because `gate-removal-notice-check` reads it via
`git show <sha>:scripts/verify.ps1` does not survive: the identical `git show` reads gates.json just
as well, at the same historical commit. A consumer's `.anwisa/factory.json` *selects* gate sets
from this manifest and never restates them.

`verify-stage-id-map-check` keeps its narrower job (the handwritten stage-id map agrees with
`verify.ps1`'s `Invoke-Step` calls). The migration added a separate gate manifest check
(`gates-manifest-check`) for the manifest-to-surface trace: `verify.ps1`'s stage ids and
`pr-gates.yml`'s jobs both ways, plus a completeness leg (every `scripts/*-check.ps1` with a
`scripts/tests/*.tests.ps1` has a `gates.json` entry). The `hooks`/`pwsh7`/`pesterTests` fields
are kept honest by their own consumers reading `gates.json` against reality. A manifest-to-surface
trace is a real invariant, so it stays while the manifest and its surfaces are separate
declarations.

**Cost:** `verify.ps1`, `pr-gates.yml` and the hook/Pester runners each have to be re-pointed
before the decision is more than a paper one.

**Observable signal:** every id in the manifest appears in exactly the surfaces it names, and
every id on a traced surface traces back to the manifest; a mismatch either way reds.

**Named exception: one gate id is matched by shape, not by value.** The harness canon's
platform-name gate forbids its platform term under `scripts/` except in `scripts/verify.ps1`, so
that gate's id and title cannot be written in `gates.json` (described there by
`verifyStagePatternExemptions`). `verify-stage-id-map-check.ps1` matches it by its title's ending,
"`-free (harness canon)`"; otherwise the gate would be invisible to `gate-removal-notice-check.ps1`.
A shape count cannot tell a rename from a swap for a **different** gate whose title ends the same
way, and `gate-removal-notice-check.ps1` catches only a swap that also drops a declared id. So an
identity check closes the hole: the matched title's SHA-256 digest is compared against a fixed
expected value (never the literal title), and a mismatch is a distinct `PATTERN-EXEMPTION IDENTITY`
finding. That check once lapsed when the shape match moved into `verify-stage-id-map-check.ps1`
and was restored there.

This exception lives only while (1) the harness forbids the term outside `scripts/verify.ps1` and
(2) the manifest stays under `scripts/`. If `$canonForbiddenTermExempt` in
`scripts/lib/canon-gates.ps1` stops naming `scripts/verify.ps1`, or `gates.json` stops carrying
`verifyStagePatternExemptions`, the id is written like any other and this note is retired.

---

## Established fact: cross-repo write does not exist today, and this is architectural, not a missing setting

This is what ruled out the witness.

- Every workflow here sets `GH_TOKEN: ${{ github.token }}` for `gh`; none uses `secrets.*`.
- `github.token` is the installation-scoped `github-actions[bot]` credential, confined by GitHub to
  the repository that issued it. That is the token's architecture, not a toggle.
- To that token another private repository does not exist: a status call against it is answered
  as "not found", not "forbidden", and `actions/checkout` of it fails the same way. Writes and
  reads are both closed.
- An identity with access to both repositories, such as a collaborator account, can post the same
  cross-repo status through `scripts/publish-ci-status.ps1 -Repo <other>`. The mechanism works;
  the workflow token lacks the identity.

**Consequence:** reaching into a foreign repository from `anwisa`'s CI, to publish a status or to
check out a private `anwisa@pin`, needs a credential neither side has (PAT, GitHub App, or
collaborator account). The read side is answered by the read PAT held **in the consumer** (Context,
point 3). Without a witness, no cross-repo write credential is needed at all.

---

## Trust direction: what the consumer grants `anwisa`, not only what it risks losing

Under Decision item 2, `anwisa`'s PowerShell runs **inside the consumer's job**, on the
**consumer's own `GITHUB_TOKEN`** (the read PAT only touches `anwisa`). Every consumer grants
`anwisa`'s tree continuous code execution against its repository, and each version update advances
that grant to a commit nobody at the consumer has necessarily read. Three positions follow:

1. **The thin workflow's `permissions:` block is copied from what the gates already need, not
   derived.** A first-principles set (`contents: read`, `statuses: write`, `checks: write`,
   `pull-requests: write`) was wrong both ways against `pr-gates.yml`: it lacked `issues: read`
   (`linked-issue-check.ps1` and `roadmap-link-check.ps1` read issues; a missing grant surfaces as
   a thrown `gh` failure, not a skipped reference) and `actions: write` (`review-required-recompute`,
   since deleted, re-ran a job after a review); `checks: write` is unused (verdicts are commit
   statuses via `publish-ci-status.ps1`); `pull-requests: write` is too wide (no gate mutates a
   PR). The correct block is `pr-gates.yml`'s shape: workflow level `contents: read`,
   `issues: read`, `pull-requests: read`, `statuses: write`; one job-level override replacing it
   for `review-required-recompute` only (`contents: read`, `pull-requests: read`, `actions: write`).
   `onboard.ps1` copies this shape; a new gate's permissions are checked against what it calls.
2. **A pin-bump PR is a security-relevant merge under Decision item 3's guarded channel.** The
   supply-chain review happens in `anwisa` before a main commit becomes eligible. The consumer
   installation then proves the exact generated tree, installation authorship and both
   repositories' required CI before squash merging. Consumer human approval is not needed for that
   narrow change. A red game PR holds its old pin and stays visible in status. This consciously
   accepts unattended delivery of a reviewed supplier change: one gate change can redden every
   project on that pin, but cannot pass the required green-head condition.
3. **The strongest argument for Alternative D.** Under `workflow_call` the caller declares
   `permissions:` at the call site and `access_level` bounds who may invoke the workflow: a
   GitHub-enforced version of point 1. It does not remove the trust grant or revive Alternative D
   (a checkout and a credential are still needed), but it is worth citing if a future mechanism
   needs exactly that bound.

---

## Supplier obligations: what `anwisa` owes every consumer that grants it execution

1. **`anwisa`'s branch protection, review requirement and required `verify` check are a
   consumer-facing control.** Every commit on `main` is a candidate pin that will run inside
   consumers; relaxing those requirements is a decision about every consumer's safety.
2. **`main` history is append-only for as long as this mechanism has live consumers: no
   force-push, no rebase-and-replace, no history reset.** A rewrite would orphan every pin at once,
   and under zero knowledge `anwisa` could not know whom it broke. `allow_force_pushes: false` is
   the mechanical form; relaxing it reopens this decision.
3. **A reverse incident channel.** Besides "a fix exists, update", `anwisa` needs a way to say
   "do not run pins in the range X..Y" without reaching consumers directly: a **known-bad pin
   range** in a changelog-shaped file the consumer's conformance check reads. Its form is follow-up
   work.
4. **Versioning must not contradict Decision item 1's reason for a SHA**:

**Tag vs. SHA.** A tag is a ref and can be moved (`git tag -f`) like a branch. **A consumer always
pins to a commit SHA. A tag `anwisa` publishes for readability (e.g. `docs/factory.md`'s "Version
chain") is a label resolved to its SHA once, at bump time, never stored as the pin.**

---

## Alternatives considered

### A. Witness: `anwisa` drives the review cycle and publishes required statuses into the target repository

Rejected. Ground 2 alone is decisive; grounds 1 and 3 compound it.

1. **Technically unavailable** ("Established fact"): it needs a new PAT, App or collaborator
   account to secure and rotate, spent on a mechanism ground 2 rejects anyway.
2. **Requires a registry of consumers**: a witness must know which (repository, PR) pairs it
   judges, the registry Context point 1 forbids.
3. **Centralizes load on the one `anwisa` runner.** One runner runs jobs one at a time, so any
   long job holds it for everyone queued behind. A witness would add every consumer's PR gates to
   that queue, so one consumer's backlog would delay every other's; the adopted mechanism runs each
   project's gates on that project's own runners.

It would have bought one execution surface and no consumer-held PAT; neither survives ground 2.

### B. Pinned copies of the gate scripts, committed into each consumer repository

Rejected: copies drift. Two copies of the same scripts start to differ as soon as ordinary work
lands in either one. A rename or a fix made in one tree does not reach the other, and the large,
often-edited gates drift furthest. At N consumers that is N forks of each gate, enforcing different rules under one name: a
direct violation of "zero copies".

### C. A registry of target projects, versioned inside `anwisa`

The default while no preference was stated; rejected by zero knowledge (Context, point 1). Its
appeal, one place listing every onboarded project, is exactly a dependency toward consumers.

### D. `workflow_call` (a reusable workflow) instead of `actions/checkout` of `anwisa@pin`

A consumer job invokes a reusable workflow defined in `anwisa`, in the *caller's* context, on the
caller's `GITHUB_TOKEN` and runners. GitHub gates a private reusable workflow's YAML through an
owner-level `access_level` setting rather than a credential. The setting's exposure is modest: it
lets the owner's repositories *invoke* the workflow, not read `anwisa`'s tree, and is one API call
to grant or revoke. What would make this worth adopting is removing the consumer-held read PAT,
this ADR's one silently degrading dependency (Decision item 7).

**It does not remove it, as a live probe showed.** Two disposable private repositories reproduced
the shape: a definer with a reusable workflow (`access_level: user`) and a script, and a caller
invoking it through `workflow_call`. Both were deleted after the probe.

- **No checkout:** a reusable workflow invoked through `workflow_call` does not see its own
  repository's files without an explicit checkout. The job runs in the caller's workspace; the
  definer's script is not on disk.
- **Explicit checkout of the private definer with the caller's default `GITHUB_TOKEN`:** fails
  with "repository not found", even with the definer's `access_level` set to `user`.
  `access_level` only grants the right to call the workflow, not read access to the repository's
  files.
- **Explicit checkout with a cross-repo token passed through `secrets:`:** the token could not be
  provisioned in the probe. This leg needs no separate proof: `actions/checkout` with a scoped
  token is the adopted mechanism itself (Decision item 2).

**Verdict: not adopted.** A cross-repository credential is needed anyway, so `workflow_call`
removes no credential; it only relocates the problem (the consumer keeps its read PAT, or `anwisa`
hands out a credential to itself, a backwards trust direction). What `access_level` does buy is a
GitHub-enforced bound on who may invoke the workflow (Trust direction, point 3). Decision item 7's
rotation cost stands.

### E. A GitHub App installation token, instead of a fine-grained PAT, for the credential the adopted mechanism needs

A different credential form, not a different mechanism. The PAT was chosen while the mechanism was
still witness-shaped. An App's installation token is short-lived and repository-scoped, avoiding
PAT sprawl as N grows; the PAT costs O(N) secrets to rotate and a leak spans every repository it
was pasted into (Decision item 7).

**Not adopted, on cost of getting started, not on merit.** An App needs registration plus
per-repository installation by an owner or admin; a PAT takes a minute in a browser, the manual
step Decision item 4 already walks a person through. At one or two consumers, avoiding O(N)
rotation does not pay for that yet. **Revisit** at a third consumer, the same trigger as the
organization deferral (Context, point 6).

---

## Left open, deliberately

Follow-up work, not gaps in the decision:

- **`gate-removal-notice`'s subject moves.** It reads its own `pr-gates.yml` job names; a
  consumer's thin workflow has none. The subject can move to `anwisa@pin`'s workflow or to the
  consumer manifest's gate set; keeping it internal to `anwisa` would lose the check at consumers.
  Not chosen here.
- **Scripts that default to `git remote get-url origin`** (`defect-triage-check`,
  `gate-removal-notice-check`, `gh-comment`, `linked-issue-check`, `local-ci-run`,
  `pr-overlap-gate`, `pr-size-check`, and others; several since deleted, tag `anwisa-2.x-final`)
  assume the checkout they run in is the repository they judge; here it is `anwisa@pin`.
  `scripts/gh-reviewer.ps1` already does it right (`-Repo` mandatory). Fixing the rest is a hard
  prerequisite of the first live consumer PR.
- **Label dictionary:** `onboard.ps1` creates it at the consumer, never assumes it.
- **`gates.json` schema and migration order** (Decision item 8) belong to that migration's task.
- **Real cost measurement**: "Cost" states the expected saving and the no-slowdown requirement,
  not a measured number; a before/after measurement is separate, non-blocking work.
- **Smoke run before feature work**: a small game task, run before a real feature depends on the
  mechanism, demonstrating every red case in "Observable signal".
- **`workflow_call` script reachability: resolved** (Alternative D).
- **Third-party consumer vs. an owner-minted PAT.** A third-party consumer needs a read PAT on a
  private `anwisa`, minted and rotated by the owner (Decision item 7). That works only while the
  owner is willing to do so; a public mirror, a GitHub App (Alternative E) or a released tarball
  would remove the owner from the loop. Decided when a real third-party onboarding is proposed.
- **Fork PRs: resolved, out of scope until a consumer needs them.** A fork PR carries no secrets,
  so the checkout fails and no required context is posted ("pending, not failed").
  `pull_request_target` is not adopted: it runs untrusted head code with the base repository's
  write permissions and secrets. GitHub gives a fork PR's workflow no secrets, so no credential
  the consumer holds can reach `anwisa` from it; an App or mirror would add a credential surface
  only to cover contributors a consumer may not have. **A consumer that
  accepts fork PRs runs these gates on same-repository PRs only; for a fork PR a maintainer
  re-triggers them by hand (`workflow_dispatch`, after reviewing the diff) before merging.**
  Revisit when real non-collaborator traffic exists, starting from the mirror and the App.
- **`context-size` for a consumer whose role documents live elsewhere: resolved.** Other tree
  gates judge a consumer tree through `-RepoRoot`; `context-size.ps1` lacks it, and adding it is
  not enough. The gate requires every link in "Required Reading Order" to match
  `docs/roles/<id>.md`, while a consumer's list typically holds `https://` links to `anwisa`'s
  roles plus relative links to its own documents, so the gate would reject it. A fix must design cross-repo role resolution and a rule for other links together. **Decision:
  `context-size` is inapplicable to a consumer without its own `docs/roles/<id>.md` files, until
  such a design exists**; a consumer with local roles can wire it once `-RepoRoot` exists.
- **Exploitability after rollout** (runner environment, diagnosis, offboarding): decided below.

---

## Post-rollout exploitability: environment contract, diagnosis, and offboarding

The ADR's own standards applied to its exit paths: "not posted" is not "not failed", a missing tool
is a failure (`AGENTS.md`), and a consumer should be able to inspect the code it runs.

### AC-1. Environment contract for the consumer's own runner

**Floor:** pwsh 7 (`docs/process/gate-canon.md` Rule 1, `#Requires -Version 7`); `git` 2.55.0, the
version the checkout path was proven on; `gh` 2.96.0, the version this repository's `gh` usage was
verified against. Below a floor, some gate fails in an unrelated-looking way; naming the floor
makes the prerequisite checkable.

**The git floor differs by place.** `2.55.0` is the onboarding machine's floor
(`$script:OnboardFloor` in `scripts/onboard.ps1`). The runner check in the generated
`anwisa-gates.yml` uses `2.43.0`, Ubuntu 24.04's apt git: no gate needs newer, and a higher floor
reddened `environment-contract` on a stock Ubuntu runner for nothing. A gate that needs newer git
raises the runner floor in its own PR.

**Checked twice, because the failure modes differ:**

1. **At onboarding:** `onboard.ps1`'s conformance check runs the three version commands and
   refuses to complete when any tool is missing or below floor.
2. **On every PR, first step:** runners drift after onboarding, so the thin workflow re-checks and
   publishes a dedicated required status, `environment-contract`, naming tool, floor and found
   version, then fails the job (`exit 1`) before any gate runs. One context to read, never a skip.

### AC-2. A path to diagnose a failed gate without access to private `anwisa`

**Adopted: a public, read-only mirror of `anwisa`'s `scripts/` and `.github/`, published by
`anwisa`, keyed by commit SHA.** An App still needs per-party installation (Alternative E), and a
tarball goes stale and reopens Alternative B; a mirror republished on every merge to `main` has
neither cost. It is a supplier-owned repository, not a copy in a consumer, and nobody checks it out
or runs it: it lets a human at the consumer read the exact gate source that reddened a PR. Its
scope is what a gate failure points at (gate scripts, `gates.json`, workflows); `docs/` and
internal material stay out. Its history is a filtered replay of `main`, append-only like `main`, so
a pinned SHA resolves there as in the original.

**Implementation status:** the sync script (`anwisa-2.x-final:scripts/gate-mirror-sync.ps1`) and
its merge-triggered workflow were built and proven on this repository's history
(`anwisa-2.x-final:docs/process/gate-mirror.md`). Two steps that need the owner remain: creating
the mirror repository and minting a push credential scoped to it. Its URL is not yet assigned.

### AC-3. Offboarding: a reverse operation, or a documented manual procedure

`scripts/offboard.ps1` must:

1. **Read the consumer's manifest** for the enabled gate set; never re-derive it from `anwisa`'s
   manifest, which may have changed since the pin.
2. **Remove exactly those required contexts from branch protection**
   (`PATCH .../branches/main/protection`), leaving the consumer's own required checks alone.
3. **Delete the thin workflow, any legacy pin-bump workflow, and the manifest** in one commit the
   person running it reviews; like onboarding, a person runs it from the consumer's checkout.
4. **Not revoke the PAT's token**, which it cannot: it deletes the repository secret
   (`gh secret delete`), but the token stays valid until expiry or manual revocation.
5. **Re-run the conformance check in reverse**, confirming no removed context is still required.

**Manual procedure:** read the protection
(`gh api repos/<owner>/<repo>/branches/<branch>/protection`), drop the contexts this mechanism published (from the manifest, or the gates in Decision item 2 plus
the enabled tree gates), and `PATCH` the list back. A repository admin needs nothing more; the
consumer acts on its own repository.

---

## Cost

A consumer PR pays for one checkout of `anwisa@pin` and the PR-level gates that read its tree;
these are short, source-text-only jobs. In exchange the consumer stops running `anwisa`'s own
self-tests (the `infra-tests` tier, most of this repository's `verify` time): the pin already
passed `anwisa`'s CI, so running them again in every consumer repeats the same work and proves
nothing new about the consumer. Avoiding those duplicate self-tests is where the expected saving
comes from; it does not bound the added checkout and gate time. The requirement stays Context
point 5: no net slowdown for the consumer. Whether a consumer meets it is open until a
before/after measurement, which is separate work.

**The savings rest on one assumption:** the consumer does not run `anwisa`'s self-tests. Adding
anything self-test-shaped to the thin workflow inverts the argument; re-check it first.

**Runner-lane rule:** a scheduled, heavy job never shares a runner lane with PR gates (a dedicated
label or idle windows, PR gates first), because a runner runs jobs one at a time and a long
scheduled job queues every PR gate behind it (the contention described in Alternative A). Onboarding verifies the separation without assuming self-hosted runners: the
no-consumption-billing rule binds infrastructure the owner pays for, not a third party's own
billing, and a third party on GitHub-hosted runners does not have the same contention.
(Superseded for pipeline repositories: `factory-config-check` reds any GitHub-hosted `runs-on` and
any repository without a runner in `ciHosts.runners`; there is no hosted option.)

---

## Observable signal: how to tell the mechanism is working, not silently passing

This repository's recurring defect is a check that cannot turn red. A thin workflow that always
shows green proves nothing, so the onboarding conformance check and the first smoke run must each
show a **red** run against a known-bad input:

1. **Unreachable pin:** a manifest pin `anwisa` does not contain must turn the required status
   **red**, not leave it unposted; branch protection reads an unposted context as pending, so an
   unmergeable PR looks mergeable.
2. **Revoked or absent PAT:** a failed `actions/checkout` fails a native check-run, but skips a
   custom status published after it, leaving the context **unposted**. Establish which applies and
   add the `if: always()` / failure-publishing step the second case needs.
3. **A gate given a violation:** e.g. `mojibake-check` on a corrupted file or `link-check` on a
   dangling reference, through the full consumer path, must redden the consumer's PR, not
   `anwisa`'s.
4. **A pin older than the manifest's maximum age:** reachable and green, but the conformance check
   must red it; nothing else would.
5. **A gate silently dropped from the manifest gate set:** something must redden, even a coarse
   count of required contexts, until the `gate-removal-notice` subject question is settled.
6. **An update PR outside the trust conditions.** Exercise extra files, a manual edit, a foreign
   author and red supplier main through `anwisa-update`; generation or reuse must refuse. A red
   required consumer check must prevent GitHub auto-merge.

A smoke run that proves only the green path has not proven the mechanism; the worker review step
asks for the red run alongside the green one for the same reason.

---

## Invariant: the arrow never reverses

`anwisa` depends on nothing project-specific; every dependency points from the consumer toward
`anwisa`: pin, manifest, secret, workflow, installation watchdog. `onboard.ps1` is the one place
this could invert, since it is `anwisa` code that edits a foreign repository. It stays intact
because a person runs it from a checkout of the **target** repository, never `anwisa` looping over
known consumers on a schedule. A version that takes a list of repositories and loops over them has
rebuilt the forbidden registry (Context, point 1); catch that in review.

---

## What cannot be changed without revisiting this ADR

- `anwisa` carries no registry, list or config entry naming a consumer project, in any form.
- No copy of a gate script's logic is committed into a consumer; consumers only *invoke* scripts
  from a pinned checkout.
- `onboard.ps1` is run by a person from the target's checkout, never scheduled or looped by
  `anwisa`.
- A scheduled, heavy job and PR-gate execution never share a runner lane, in `anwisa` or a
  consumer.
- Domain gates (a target's own toolchain checks and `verify`) stay in the target and out of
  `anwisa`'s manifest.
- `anwisa`'s `main` history is append-only while consumers exist ("Supplier obligations").
- The thin workflow declares an explicit, minimal `permissions:` block. Frozen is the **policy**,
  not a scope list: **the block is copied from what `anwisa`'s own workflows declare
  (`pr-gates.yml` for the PR-level gates; `verify.yml`, with no `statuses: write`, for the
  tree-reading gates, whose signal is the native check-run), never re-derived**, and stays
  least-privilege (no `actions:`, `packages:`, `administration:` or `write-all` beyond what a named
  script call needs). Copying a scope neither source workflow declares reopens this ADR; a source
  workflow gaining a scope for a new gate, mirrored in the thin workflow, is routine.
- A pin-bump PR may merge unattended only under Decision item 3's trust conditions. Widening the
  author, generated-file or green-CI boundary requires revisiting this ADR.

## Triggers for revisit

- A second cross-repo credential need (e.g. a gate writing into the consumer from `anwisa`'s CI):
  reopen "Established fact"; do not quietly add a write-capable PAT.
- The `origin`-resolving scripts are not fixed before the first live onboarding: that blocks
  rollout.
- A before/after measurement of consumer PR duration shows an increase larger than that
  measurement's own run-to-run noise band (recorded tolerance: 5% of the baseline duration):
  reopen "Cost".
- A third project onboards: reopen the organization deferral (Context, point 6) and the credential
  form (Alternative E), where the PAT's O(N) cost starts compounding.
- GitHub makes a reusable workflow's own files available without a checkout, or makes
  `access_level` grant read access: reopen Alternative D.
