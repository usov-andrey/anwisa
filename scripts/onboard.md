# Onboarding a repository to the loop (`scripts/onboard.ps1`)

`onboard.ps1` writes the manifest, workflows, labels and branch protection (ADR-007, Decision item 4).
It is run by a person from a checkout of the target repository. Owner steps it cannot do for you are
listed in its "STILL MANUAL" report; this page is the full list.

## Owner steps

0. **VPS runners first.** Register the repository's runners on the VPS and record them in
   `ciHosts.runners` (`repo`, `labels`) of the target's `.anwisa/factory.json` before onboarding
   (runbook: [`scripts/vps/README.md`](vps/README.md)). Without a recorded runner
   `onboard.ps1` prints "Onboarding BLOCKED", writes nothing and exits **1**. The generated gate workflows
   run on the gates lane alone (`runs-on: [gates]`) when any recorded runner carries `gates`, else on the
   first runner's labels. Keep `gates` off the runners that take `verify`; GitHub-hosted runners
   (`ubuntu-*`, `macos-*`, `windows-*`) are forbidden, temporary or not — there is
   no "keep `ubuntu-latest` for now" option. `factory-config-check` checks the workflows of the repository
   it runs in; another repository's workflows are checked by its own CI.
1. **Access to anwisa.** Use the [Implementer App](#implementer-app-access-for-thin-gates) with
   `-AnwisaAccess app`, or set the read-only PAT secret for a manifest without `anwisaAccess`
   (`gh secret set ANWISA_READ_PAT --repo <owner/repo>`). A person stores the credential.
2. **CODEOWNERS** entry for `.anwisa/factory.json` naming the required reviewer.
3. **Reviewer account (write).** The loop's reviewer posts verdicts through
   `scripts/gh-reviewer.ps1` with the install's `reviewer_login` as `-ExpectedLogin`. If that
   account cannot reach the repository, the launcher refuses the verdict.
   - Invite the account with **write**, under the **owner's** `gh` account (agents never run this):
     `gh api -X PUT repos/<owner/repo>/collaborators/<reviewer-login> -f permission=push`
   - Then **accept the invitation under the reviewer account**: open
     `https://github.com/<owner/repo>/invitations` signed in as that account, or
     `gh api -X PATCH user/repository_invitations/<id>` with its token. A pending invitation is not
     access.
4. Review and commit the files `onboard.ps1` wrote, then push.

The default `hosted-runner-check` tree job also checks for unbounded Git history
on its existing consumer checkout. The runner uses Python 3 and the YAML
parser bundled at the same supplier pin. Locally, run
`python3 -IB scripts/ci-history-check.py <consumer-root>` from the supplier
checkout. Use positive bounded integer literals for checkout depths, or use the
checkout default with a specific ref. The checker reads workflow steps and local
composite actions.

For an installation with the reviewer App bound in branch protection, an operator
can enable the same policy at approval time with `ciHistory: true` in its
[controller-owned repository profile](../docs/process/review-policy.md).

## Repository language

Onboarding and pin generation install the rule in the consumer's `AGENTS.md`.
Write tracked files in English, including plans, specs, process docs and code
comments. Russian is allowed in owner chat and in `.md` documents under
`docs/research/`, including subfolders. Keep owner quotes verbatim in issues
and PR comments.

The existing `hosted-runner-check` job runs `comment-language` using its two
existing checkouts. The consumer checkout includes the PR merge tree and its base
parent (`fetch-depth: 2`). The check uses only local Git data. Onboarding and pin
generation require `hosted-runner-check` in `gateSets.treeGates`. If the consumer
owns `.github/workflows/anwisa-gates.yml`, bring its `pull_request` trigger and
`hosted-runner-check` job up to the generated version before updating the pin.
For the previous generated job, set `fetch-depth: 2` on the existing consumer
checkout. The pinned gate script starts enforcing the policy when the pin moves.
Keep the consumer's supplier authentication. Pin generation validates the job and
keeps workflow changes limited to the pin references.

The first rollout records the path and content digest of each legacy file in
`.anwisa/baselines/comment-language.json`. CI compares exemptions with the PR's
base and requires every remaining legacy file to match its recorded contents.
Translate a legacy file when editing or moving it. After translating or deleting
it, run `python3 -IB scripts/consumer-language.py prune
<consumer-root>` from the pinned supplier checkout and commit the smaller baseline
with the edit. Later pin updates retain the baseline.

## Implementer App access for thin gates

Install the existing Implementer App on the consumer repository. Its installation on the
anwisa owner's account must include the pinned anwisa repository and any additional private
repositories the workflow needs, with Contents read access. On the consumer repository, a person
sets the Actions variable `ANWISA_APP_ID` to the App ID and stores the existing private key in
the Actions secret `ANWISA_APP_PRIVATE_KEY`. Onboarding checks the names and reports missing
settings in its manual steps. [Implementer App setup](../docs/process/implementer-app-form.md#thin-gate-access).

Run `onboard.ps1 -AnwisaAccess app` with the usual onboarding arguments and a pin that supports
App access. This writes `anwisaAccess` to `.anwisa/factory.json`. To add private sources, list
their `owner/repo` names in `anwisaAccess.readRepositories` and rerun onboarding. The renderer
always includes anwisa. One token covers repositories within one installation, so use the
anwisa owner for each entry. Re-running onboarding keeps the existing App settings. Each
generated job mints a short-lived token with Contents read before checking out the pin or
executing local code. Consumer-owned workflows use their own committed checkout steps, so
configure the corresponding token steps in those files when opting in.

## Library code in the game: local `anwisa@pin` checkout (ADR-012)

`onboard.ps1` adds `.anwisa/checkout/` to the game's `.gitignore`. The game keeps one bootstrap file,
a copy of `scripts/anwisa-checkout.ps1`, and nothing else from anwisa. A game script does:

    $AnwisaRoot = & (Join-Path $PSScriptRoot 'anwisa-checkout.ps1')
    . (Join-Path $AnwisaRoot 'scripts/lib/platform.ps1')

The script clones `anwisa@pin` into `.anwisa/checkout/<pin12>/` once and reuses it while the pin is
unchanged (a pin bump makes a new directory). It reads `ANWISA_READ_PAT` (else `GH_TOKEN`/`GITHUB_TOKEN`).
Without network or access and without a cache it exits 1 with a message; it never prints an empty path.

## What the script checks (read only)

At the end `onboard.ps1` (and `-ConformanceOnly`) reads
`repos/<owner/repo>/collaborators/<reviewer-login>/permission`. `admin`, `maintain` or `write` passes.
Anything else — not a collaborator, invitation not accepted, `read`/`triage`, a failed read — prints the
owner step above as `STILL MANUAL` and the run exits **1**. The script never invites or accepts.
`-ReviewerLogin` names the account and is required (except with `-GenerateOnly`): neither script has a built-in reviewer.

## What the loop does without access

Before launching a reviewer on a PR, the loop reads the same permission (once per repository per pass). With
no write access it launches nothing, logs the step `reviewer-no-access:<repo>#pr<N>`, and files one finding
`reviewer-no-access|<repo>` per pass (de-duplicated by the incident journal) instead of one failed run per head.
An unreadable answer (rate limit, network) does not stop the launch.
# Consumer-owned pin delivery

The Sortie installation watchdog owns pin PRs (ADR-007 §3). Onboarding no longer
generates `anwisa-pin-bump.yml`; its declared migration removes that legacy file.
`onboard.ps1 -GenerateOnly -TargetRepo owner/game -TargetPath <consumer-copy> -Pin <full-sha>`
is the offline artifact path: preserve manifest settings, update pin and render the thin
workflow, without changing labels, protection, secrets, gitignore or remote state.
The channel then runs the target pin's declared migrations and verifies the exact tree.
See [the installation channel](anwisa/mac/README.md#pin-delivery) for operation and rollback.

A consumer that extends a generated workflow with its own gates lists it in the manifest's
top-level `ownedWorkflows` (for example `[".github/workflows/pr-body.yml"]`). For that file
the generator changes only the anwisa pin references: every occurrence of the manifest's
current `pin` SHA as exact text becomes the new pin. Every other byte, a different SHA
included, stays as the consumer wrote it, and the channel refuses any other
change to the file.
[generated-workflows.json](onboard/generated-workflows.json) lists the names that can be declared. An entry
that is not listed, is not generated for the manifest, is missing or holds no occurrence of
the manifest pin fails with a message that names it. Without the declaration the generated file is written
as before.

App-mode manifests require a target pin that can render App access. The channel rejects
rollbacks to pins whose generator predates App access.

A manifest without `gateSets` (a library that runs no anwisa PR gate) takes pin updates too.
Each declared migration prints why it skips, and `-GenerateOnly` moves only the pin: it
renders no gate workflow and seeds no language baseline, because no `hosted-runner-check`
runs there. The language rule still lands in `AGENTS.md` through its migration.

## Checkout-free PR gates

A consumer may own `.github/workflows/anwisa-gates.yml` with gates that check out no
repository: a trusted script stages the PR files it judges and downloads the pinned anwisa
files each gate runs. [checkout-free-files.json](onboard/checkout-free-files.json) lists those
files per gate id, as paths under `scripts/`: the gate's script, what its generated job
template runs (`publish-ci-status.ps1`) and every file they read. Gates the generator supports
without such a list are named under `notCheckoutFree` with the reason.
`python3 -IB scripts/checkout-free-files.py` fails, naming the file, when a listed file reads
a file its gate's list omits, or a generated gate has neither a list nor a reason; take the
lists for the new pin from there. Pin generation accepts such a workflow when:

- no step uses `actions/checkout` (in any case) or a local action (`uses: ./...`), and no step
  runs `git clone` or `git fetch`; any of those makes it check the generated shape instead;
- the `pull_request` trigger and the `hosted-runner-check` job condition match the generated
  ones;
- neither that job nor any of its steps has `continue-on-error`, and none of its steps has `if:`;
- one of its steps runs the gate: its `run` names `hosted-runner-check` or passes the job id
  (`$GITHUB_JOB` or `${{ github.job }}`), and does not discard the exit code (`|| true`).

It then prints where the language check runs.
The pin update installs the language rule and baseline. The pinned `hosted-runner-check.ps1`
runs the baseline check only on a consumer checkout, so a checkout-free consumer enforces it
from its trusted gate: run `python3 -IB scripts/consumer-language.py check <staged-root>
--base <base-sha>` on a tree with the PR's merge commit and its base parent.

# Consumer PR body rollout

The anwisa-update command applies the PR-body migrations before rendering workflows.
Each consumer gains `gateSets.prBody` policy and a generated, self-hosted `pr-body.yml`.
The job reads the body, changed files, and relevant comments through the live API. It reads
the manifest and any declared predicates from the current PR's base SHA in the target
repository. It checks the linked task, golden-run and live evidence using the pinned Anwisa
checker. Declared predicates run with their supplied inputs and an ephemeral directory.
For the PR that first migrates a supported profile, the checker applies the pinned
policy migration to the original base files in that directory.
The consumer sets the literal evidence label, including its colon, in
`gateSets.prBody.liveCheck.evidenceLine`. The optional `alternateEvidenceLine`
identifies payloads validated by the consumer's `readabilityScript`. The gate
checks frames directly and delegates validation of any alternate payload to that script.
For an earlier read, the head must be an ancestor and every changed path must
match `liveCheck.carryOver`, an array of repository-relative globs. An omitted or
empty list authorizes no changed paths. Patterns use `*` for one path component and
`**` for any depth. The pin migration copies the old line labels and carry-over
list into previously configured manifests, preserving any explicit list.
No check reads the task's milestone. The legacy `gateSets.prBody.roadmap` key is ignored.
Creating, editing, or deleting a PR comment triggers a fresh check against the live comment
list. PR updates and comment events queue together per PR. Same-repository PR runs and
comment rechecks publish the advisory `pr-body` verdict on the evaluated head after
confirming the PR and evidence are current. Their job conclusions record execution and
publication errors. A read-only fork PR run reports the policy result in its job.
`linked-issue`
keeps running `linked-issue-check.ps1` in `anwisa-gates.yml`, including its tracker-state
and closing-intent checks. Once the manifest enables pr-body, later pin bumps leave
game-owned workflows untouched by this migration.
Code verification runs on opened/reopened/synchronize; editing prose runs only body gates.
In `anwisa-gates.yml`, a burst of body edits on one head keeps only the newest run
and skips the tree gates. Push runs keep unique concurrency groups.
What else changes depends on the consumer's tree, never on its name. A consumer whose
`review-policy.json` declares `goldenRun` `full` and `room` classes keeps CI verify-comment
publishing and its comment SHA check; its aggregator requires successful fast AND slow results
from this run and never searches older runs; the migration removes its
`verify-edited-wait.tests.ps1`. A consumer with `kit/tools/readability-check.ps1` moves that
check from verify into pr-body without changing its game predicate; the migration removes its
`readability-integration.tests.ps1`. The new workflow and aggregation contracts are tested in
anwisa.

Local publication uses the pinned `scripts/pr-body-check.ps1 -RepoRoot <game checkout>
-Repo <owner/repo> -BodyFile <proposed.md>` (exit 0/1/2). For an existing PR, also pass
`-PRNumber <N>` to include current comments while judging the proposed file. Before a new
visible PR, `-CommentsFile <comments.json>` accepts an array of proposed comment objects
(`body` fields), including the independent reader's actual `Blind-Read:` receipt. Publish
those comments too: CI reads only live API comments. Without `-PRNumber` or `-CommentsFile`
no receipt can exist yet, so the game's readability predicate only reports that the
independent read is pending; the read runs against the published PR, and the check with
`-PRNumber` then judges it.

`pr-body` is not a required check, and delivery does not change branch protection.
Plan 3.0 allows a required-check change only after a report of what the check caught
and the owner's explicit approval. No such report shows `pr-body` catching anything a reviewer
does not already require, so `pr-body` stays advisory.

Live acceptance follows deployment: edit a test PR with a bulleted golden-run line (red),
then a plain line (green); confirm Actions shows only pr-body on edited and verify on push.
After 24 hours, compare successful verify runs per merged PR (target <=2.5) and description
failures excluding verify-line-sha (target <=3). These metrics cannot be established locally.
Rollback of code uses the previous reviewed pin; a rollback across this migration also
requires the controller to restore the prior workflow/configuration.

