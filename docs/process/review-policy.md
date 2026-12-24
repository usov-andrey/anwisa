# Review areas

`review-policy.json` is the merge review-scope declaration for anwisa. The
reviewer App publishes `anwisa/review-required` on the exact PR head. The game profiles use
the same route after a coordinated install and protection migration.

The version 1 policy has a `default` mode (omitted: `reviewer`) and `rules` containing
`glob` and `mode`, with an optional `exclude` list of globs. An exclusion removes
only that rule from matching those paths; all other rules and the default still apply.
Use this for explicit pin paths while preserving the mode of the rest of an area. Globs are case-sensitive, repository-root-relative; a leading `/`
is optional, `*` and `?` match within one segment, `**` spans directories, and `**/`
can match zero directories. Matching rules take the strictest mode; an unmatched
path takes the default. A mixed PR also takes the strictest mode:

| Mode | Behaviour |
|---|---|
| `auto` | Required CI is enough; the controller publishes the App check without a review session. |
| `reviewer` | Independent exact-head review through the reviewer App is required. |
| `owner` | Independent review remains required, exactly as today, until the owner decides otherwise. This mode does not grant a bypass or require a new owner workflow. |

No policy file means `reviewer` for every path. Empty changes also require review.
The shipped policy makes `/GOALS.md`, `/proposals/**` and `/docs/metrics/**` `auto`;
everything else is `reviewer`. Branch protection does not require code-owner review.

The rendered `review-ready.py` calls controller-owned `review-policy.py` before
starting an anwisa reviewer. It reads policy from the PR's immutable **base** SHA,
never executes or imports PR code, and examines every changed path, including both
names of a rename. A PR cannot make itself automatic by editing its policy;
`review-policy.json` itself always requires review. Malformed policy, unknown modes,
unsupported rule conditions, inaccessible data and incomplete pagination fail closed.
The 3000-file GitHub limit also fails closed. Before automatic publication is
attempted, these errors and unavailable CI reads route to independent review with
no automatic check or merge request. This keeps review available to repair a bad
base policy. Once publication starts, errors remain hard setup failures; an
uncertain write must never fall through to another review session.

An automatic success requires every `required: true` context in the base commit's
`scripts/required-checks-manifest.json` to have a completed `success` check on that
head from GitHub Actions (App 15368), matching the protection canon. Only the
newest run of each context from that publisher counts; an older green suite cannot
cover a pending rerun. Absent, pending,
skipped, neutral, failed and differently published checks do not count. Running
required CI holds setup without a review session, including a rerun over an older
success. Once no required run is pending, missing or completed non-green CI goes
through the existing red-check review handling, without publishing automatic
success or requesting a merge. Reads use
the controller's ordinary identity; publication mints a repository-scoped, at most
one-hour reviewer installation token and journals it before use. The publisher and
head returned by GitHub must match. Both head and base are rechecked after reads
and again before completion; a failed publication leaves a blocking check. It posts no review. Since a setup hold does not seed the after-session merge
reaction, this controller hook requests the automatic merge through GitHub's normal
REST merge endpoint using the controller identity and the exact head SHA. GitHub
protection still applies; no admin bypass is used. A merge refusal holds setup. An automatic merge completes without a model session.

For the supplier's manifest-based policy, edits to CI definitions, the verify entry point,
the onboarding generator and the history checker require independent review. This includes
local composite action metadata outside `.github/actions`. Keep generated workflow YAML
under `scripts/onboard/` so the checker can read the templates directly.

Branch protection trusts the configured reviewer App (the canon's `publisherAppId`) for
`anwisa/review-required` on the exact PR head. The App launcher runs the checker and YAML
parser from the controller's detached `anwisa_pin`. It uses the base and reviewed head
SHAs from GitHub to build and scan their prospective merge tree from existing local Git
objects. The scan runs before the approval is posted, including when a candidate removes
its Actions invocation or updates the policy. Missing objects, merge conflicts and policy
violations fail the App check. The launcher rechecks both SHAs before completing success
and records the scanned base in the check summary. The CI workflow still provides its
earlier feedback on the existing runner and checkout.

The check retains its head binding if the base advances after publication. Requiring
GitHub to invalidate a passing head check on that later base change would require an
owner decision to require up-to-date branches or adopt a merge queue. The guard activates
when the controller advances its pin to the revision that contains it. A target using
App-backed review can opt in to the existing reviewed-head scan through `ciHistory: true`
in its controller-owned repository profile.

Protection is applied before the source change merges, so the first independent App
review can count. The protection invariant: all existing required CI contexts and
`enforce_admins` are preserved, the additional check is bound to the reviewer App, and
code-owner and last-push approval are disabled with zero required approvals. The
versioned canon below records the expected protection; recheck it after the merged
code is installed. Audit with:

```sh
pwsh -NoProfile -File scripts/repo-protection-audit-check.ps1 -RepositoryInputs "$ANWISA_REPOSITORY_INPUTS" -Repo <owner/name>
```

The audit selects the private canon via the [repository input list](../../scripts/anwisa/mac/README.md#repository-inputs).
An unspecified or different source
for the reviewer context is drift, even if another account posts a green context
with the same name. Rolling back requires an explicit controller operation restoring
the saved protection and render inputs together; never disable the check alone.

## Target policies

A target whose policy has default `reviewer` and no exceptions sends every path to
independent review. Its install and review prompts publish only through the reviewer
App. A target without that policy keeps its configured review identity.

A target policy may name `requiresGate: arch-content-pure`. The reader
verifies that the rule exists in the immutable base's architecture-check script and requires a successful
GitHub Actions `verify-fast` run on the exact head in addition to every live required
CI context. `verify-fast` runs the architecture checks; `arch-content-pure` is an
internal rule, not a standalone GitHub check. Missing rule, unsupported condition,
missing/failed/skipped/foreign-publisher CI or a pending rerun cannot publish an
automatic success. Core, mixed and owner paths still require independent review.
The installed policy takes precedence over the [historical blanket rule](target-repo-src-review.md).

A target repository without a required-checks manifest has its automatic route read live
protection for the required CI names, excluding only `anwisa/review-required`.
It combines the newest trusted check-run and commit status for each context:
check-runs must come from GitHub Actions (15368), statuses from `github-actions[bot]`.
At least one source must succeed, and neither source may be pending or failed.
A skipped duplicate check-run can be covered by a successful status; skipped-only,
missing or foreign-publisher evidence cannot satisfy a context. Status pagination
must complete. Anwisa's manifest route still requires successful check-runs only.
The audit selects the target's
external `repo-protection-canon.<canon>.json` with explicit required contexts. It
preserves each target's prior CI publisher bindings and `strict=false`, and requires
the reviewer App (the canon's `publisherAppId`) as the sole source of the additional reviewer context. Audit both with
`-RepositoryInputs <absolute path> -Repo <owner/name>` for each configured target.
