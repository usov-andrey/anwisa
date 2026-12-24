# ADR-011. Client repositories: the tracker (GitHub Issues) stays separate from code hosting; a GitHub App is the target mechanism for a GitHub-hosted client (a consumer, client zero); gitolite is a named cut only, not designed

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older factory launcher was deleted, and with it its claim/coordination, lease and
identity code (see tag `anwisa-2.x-final`).

**Status:** accepted (routing direction and scope, from the decisions in "Context", plus the
mechanism comparison in "Alternatives considered"; the App-creation ownership question is also
answered — see "Who creates the GitHub App"). The live-measurement AC-1/AC-2 items are **not
done** — see "AC status" below.
**Decision owner:** owner (routing direction, scope cut, tracker/hosting split); executor
(mechanism comparison, engineering recommendation)
**Basis:** builds on ADR-007 (zero-copy gate execution), the unbounded scheduling delay of a cron
poller and the PR-description-edit blind spot (Alternative A)

---

## Context

The factory is expected to start working with client repositories within months. A client's
code may live on GitHub or on the client's own git server. The mechanism in use for a
GitHub-hosted repository when this ADR was written (a cron poller, Alternative A, since removed)
missed events and needed write access a real client would not grant. The source issue is the decision artifact; this ADR is written from
its body. Two decisions set the direction:

1. **Direction: research plus ADR now, GitHub App as the mechanism to prove.** Webhook delivery
   for PR-description edits is validated before the App is adopted; this lets a client receive
   checks without maintaining a workflow file. A `repository_dispatch` intermediate is rejected: it
   still needs a workflow file in the client's repository, and a real client's repository must not
   have to carry one.
2. **Tracker/code-hosting split, gitolite scope cut.** The architecture must allow git to live on
   gitolite while GitHub Issues stay the tracker. The gitolite instance is **the client's**, so
   this task needs **only a cut in the ADR** — no gitolite path is designed or tested until a real
   client sits on one.

These two decisions are the routing direction this ADR records as **accepted**. The mechanism
comparison in "Alternatives considered" and the recommendation in "Decision" are engineering
judgment, offered for the owner to confirm or reject like any other ADR content.

---

## Decision

### D1. Tracker and code hosting are two separate roles, never one substrate

The factory's tracker — issues, labels, queue order, decisions, the shift digest — always lives in
GitHub Issues, on `usov-andrey/anwisa`. **Code hosting is a separate, swappable adapter**: GitHub
for a client whose code is already on GitHub (a consumer, today), or the client's own gitolite instance
for a client who hosts there. A GitHub App is one implementation of the code-hosting adapter for
the GitHub case; it is not the whole scheme, and nothing in this ADR makes a GitHub PR mandatory
for the tracker to function (AC-5's own requirement).

### D2. What the factory needs from code hosting, and where each comes from today vs. on gitolite

| Need | GitHub source today | Hypothetical gitolite source |
|---|---|---|
| Event: something changed (push, PR opened/edited) | `pull_request`/`pull_request_review` webhook, or a poller reading the PR API | `post-receive` hook in the client's own network (needs a listener the client runs), or polling a ref from our side — gitolite exposes no API and no webhook of its own |
| Read the branch/diff | `git fetch`/`actions/checkout`, PR `files` API | `git fetch` over the transport gitolite already grants (ssh) — no PR object, so "the diff" means a ref-to-ref diff computed by us, not a platform-supplied file list |
| Review verdict | PR review (`pulls/{n}/reviews`), read by `review-required-check.ps1` (deleted since, tag `anwisa-2.x-final`; the current boundary is the reviewer App's head-bound `anwisa/review-required` check, see `docs/process/review-policy.md`) | No PR to attach a review to — the verdict has to live in a GitHub issue (tracker side) from the start, referencing a commit SHA instead of a PR number |
| Gate/CI statuses | Commit status (Statuses API) or Check run, published against the PR's head SHA | Mirroring the commit into a GitHub-visible repository would give it a surface, but the "Requirement" section's vendor rule already forbids that — client gitolite code must not reach GitHub to obtain a PR/status surface. Excluding mirroring, gitolite has no status surface at all: **the tracker issue is the only place a verdict can be read**, referencing the commit SHA directly |
| Merge to `main` | `gh pr merge --auto --squash` | No PR to merge — a gitolite adapter would need its own merge action (`git merge`/`push` over the granted transport), triggered from the tracker issue instead of from a PR merge button |
| Merge executor (config `merge.executor`) | `github-auto` (default for anwisa): `pr-arm-merge.ps1` arms `gh pr merge --auto --squash --delete-branch`; rollback `merge-lane` (both deleted since, tag `anwisa-2.x-final`; Sortie `auto_merge` merges now) | Not built: gitolite gets its own executor value with its own code in anwisa (the merge action above), never a rewrite of the process |
| Branch protection on `main` | GitHub branch protection / rulesets | gitolite's own `gitolite.conf` `RW+`/`-` rules and `VREF` hooks — a different mechanism entirely, not a GitHub-shaped setting ported over |

Every row's right-hand column is unresearched and unbuilt on purpose (scope cut, Context item
2) — the table exists so a future gitolite onboarding starts from a named list of gaps
instead of rediscovering them.

### D3. Where the factory is already GitHub-PR-specific, named so an adapter boundary is visible later

Each item below is a gate script that reads a GitHub-native PR field (body, labels, file list,
reviews or statuses); an adapter for another host has to supply that field or move the check:

- `scripts/linked-issue-check.ps1` and `roadmap-link-check.ps1` (removed) read the PR body for
  `Closes #N`/`part of #N` text, and `linked-issue-check.ps1` also reads the `no-issue` label
  (`(^|,)no-issue(,|$)` anchor match on the PR's labels) as the intentional-exception exemption —
  the task↔change link, and the exemption from it, are both carried in GitHub-native PR fields
  (description, labels). A gitolite adapter has no PR body or PR label; this link would have to
  move into the tracker issue itself (a comment naming the commit/branch) or into the commit
  message, and the exemption into a tracker-issue label instead.
- `scripts/pr-overlap-gate.ps1` reads other open PRs' changed-file lists (`pulls/{n}/files`) to
  detect a held file, and reads the `overlap-ok` label as its exemption. Without a PR object,
  "what is currently open and touching this file" would have to be re-derived from open tracker
  issues plus their recorded branch/commit, not from a platform-native file list, and the
  exemption would again become a tracker-issue label.
- `scripts/rule-answer-check.ps1` reads the PR body only for the issue-template's own
  "Deterministic check" answer section (`Test-AnswerSection`, matching
  "possible"/"impossible") and separately reads `pulls/{n}/files` to decide whether that section
  is required for this PR. It does not read `overlap-ok`, `no-issue` or gate-removal notices —
  those are each their own gate's own label/body convention, listed under their own bullet here.
  Without a PR body, this answer section would move into a tracker-issue-comment convention.
- `scripts/gate-removal-notice-check.ps1` already diffs `merge-base..head` with `git` itself
  (`git merge-base` plus `git show <sha>:<path>`, not the PR `files` API), so that part of it is
  already portable to a gitolite ref pair. What is PR-specific is `gh pr view`, used only to read
  the base/head refs and the PR body, and the body's own `gate-removed:` acknowledgment marker
  (the exemption line a PR can carry to skip the notice). Without a PR, the base/head refs would
  come from the recorded branch/commit and the `gate-removed:` marker would move into a
  tracker-issue comment, same as the other conventions in this list.
- The implementer and reviewer model stamps (`rfg-implementer-model:`/`rfg-reviewer-model:`,
  parsed by `scripts/lib/model-stamp.ps1`, documented in `docs/protocol.md`) and the reviewer
  verdict (`scripts/gh-reviewer.ps1` → PR review body) are all written to the PR today. All three
  would relocate to the tracker issue in a gitolite world (D2's review-verdict row already says
  this for the verdict).
- `review-required-check.ps1` (deleted since, tag `anwisa-2.x-final`) and the auto-merge path (`gh pr merge --auto --squash`) are written
  directly against the Pull Requests API and would need a distinct gitolite-side implementation
  behind the same interface, not a config flag on the current scripts.

None of this is being changed now — this is the inventory AC-5 asks for, so a future gitolite
adapter's design starts from "these six scripts and four conventions (rule-answer's own answer
section, the `overlap-ok`/`no-issue` labels, the `gate-removed:` body marker, and the
model/review stamps) are GitHub-shaped" instead of finding out live.

### D4. Mechanism for the GitHub case: adopt GitHub App as the target, over the cron publisher of the time and over an Organization

See "Alternatives considered" for the comparison this recommends from. Recommendation: **GitHub
App**, replacing the cron publisher in use when this ADR was written once proven, because it is the only option of the
three that delivers a **push** event for an arbitrary PR-body edit without a workflow file living
in the client's repository — which is the exact requirement the `repository_dispatch`
rejection already fixed (Context item 1). This recommendation is not yet acted on: see AC
status below for what AC-1/AC-2 (the live proof) still need.

### D5. Vendor and cost rules carry over unchanged

Client code is visible only to OpenAI, Anthropic and Google (the standing vendor rule ADR-007
also applies) — a GitHub App's webhook payload and any diff it reads is client code exactly
like `anwisa@pin`'s own checkout is, so the same allow-list applies to whatever process (VPS
runner, relay) ends up reading the webhook body. No GitHub-hosted (metered) runner may execute
any part of this mechanism (no consumption-billed or per-token billed tooling; self-hosted only,
per this workspace's standing rule).

---

## Alternatives considered

### A. Historical alternative: scheduled cron publisher

The arrangement at the time of this decision (its workflow has since been removed from this tree): a `*/15 * * * *` cron in `anwisa`'s own CI re-read a consumer's open PRs
through `REVIEWER_GH_TOKEN` (a personal-account PAT that needed write access to every repository it
published on) and republished the `review-required` status. It was a **poller**, not an event subscriber.

- **Event latency:** nominally 15 minutes, but GitHub does not guarantee scheduled-workflow timing
  and may delay runs on a low-traffic repository past the declared interval, so the gap has no
  upper bound, and a PR-description edit stays unseen for that whole window; an edit that is
  overwritten between two polls is never seen at all.
- **Where it runs:** `anwisa`'s own self-hosted runner (`[gates]` lane); no code executes inside
  a consumer.
- **Status return:** Statuses API, using a personal account's PAT — it works only where that
  account is a collaborator with write access on the repository, not through any App or org grant.
- **What lands in the client repo:** nothing — the publisher lives in `anwisa`, and the client
  repository carries no workflow file or factory code.
- **Coverage gap this ADR is written to close:** a cron poll only re-derives whatever state it
  reads at tick time (open PRs, their current review state); it has no way to observe an
  intermediate event like "description was edited at 04:12 and again at 04:19" — it would only
  ever see the description as it stood at the next tick, throttling included. This is why the
  PR-description-edit guard could not be built on this mechanism and needed its own separate PR.
- **A real client (not a consumer):** this mechanism needs a personal-account PAT with **write** access
  to the client's own repository — not something a real, unaffiliated client would grant a
  factory they do not control.

### B. GitHub Organization: org-level rulesets and required workflows

Move (or ask the client to move) the repository into an organization the factory administers, and
use org rulesets / required-workflow features instead of a per-repo App installation.

- Rejected on two independent grounds:
  1. **Still no live event without either a workflow file in the client's repository (already
     rejected, Context item 1) or a webhook — a required workflow is enforcement, not a
     notification channel by itself.** An org ruleset can require a check to pass before merge; it
     does not, on its own, tell the factory that a PR description changed at 04:12. The factory
     would still need a webhook subscription on `pull_request`/`pull_request_review` events, which
     is exactly what a GitHub App installation provides — an org ruleset does not replace it, it
     would sit on top of it.
  2. **Requires the client to grant organization-level control**, a materially larger trust grant
     than a scoped App installation with the four permissions the source issue names (Pull requests
     read, Checks write, Metadata read, plus the two event subscriptions).
- What it would have bought, for completeness: org-wide policy applied uniformly across many
  client repos at once.

### C. GitHub App — adopted target, not yet proven live

A GitHub App registered under the owner's account, installed only on a consumer for the first proof,
subscribing to `pull_request`/`pull_request_review`, with Pull requests: read, Checks: write,
Metadata: read.

- **Event latency:** a webhook push, delivered near-instantly by GitHub on every subscribed event
  — this is the property AC-1 asks to measure with real numbers on at least three edits, not
  asserted here as already proven.
  - **Open engineering question, unresolved by this ADR:** where the webhook is received. Three
    candidates named in the issue — a VPS already running self-hosted runners, a relay, or `smee`
    for local development — each with a different cost and reliability shape; the issue asks for
    this to be decided by measurement (AC-1), not by this document's own preference. Left open.
- **Where it runs:** the webhook receiver's own process (a VPS under D2 of ADR-009's "the VPS
  fleet is agents-only" — provisioning and running this receiver is a reversible VPS action, and
  needs no owner approval under that ADR); the client repository gains no workflow file and no
  factory code.
- **Status return:** the App's own installation token, scoped only to the repository it is
  installed on, publishes a check run (AC-2) — this is the "reverse channel without a workflow in
  the client repo" the first proof is meant to demonstrate.
- **What lands in the client repo:** nothing — same property as the cron publisher, stronger isolation
  (an App installation token cannot reach a repository it was not installed on; the personal PAT
  with broad collaborator access that Alternative A uses can).
- **Isolation across future clients:** each client gets its own App installation and its own
  installation-scoped token; a leaked token's blast radius is exactly the one repository it was
  issued for, unlike the broadly scoped PAT of Alternative A.
- **Cost:** an App registration is a one-time owner-side action (Settings → Developer settings →
  GitHub Apps → New GitHub App); a webhook receiver is ongoing infrastructure: one long-running
  process with a public HTTPS endpoint, which any agent host can run. No metered GitHub-hosted compute is used anywhere in this path (D5).
- **Not yet executed — see "AC status."**

### D. Pinned-copy / adapter-in-client-repo variants

Not separately explored here: every variant that puts a workflow file into the client's own
repository was already foreclosed by the `repository_dispatch` rejection (Context item 1), which
names the workflow-file requirement itself as the objection, not the specific call
shape. ADR-007's own Decision item 2 mechanism (a thin workflow in the consumer, checking out
`anwisa@pin`) is the right shape for a project the factory *builds with* (an internal product like
a consumer's own gates) but not for a *client's* repository the factory does not own and cannot ask to
carry a workflow file. The same repository can stand in either relationship: as an internal product
that uses anwisa's gates (ADR-007's subject) or as a client the factory does not own (this ADR's
subject).

### E. gitolite path

Not designed. D2's table is this ADR's entire contribution on gitolite — a list of what a future
adapter would have to answer, not an answer. Revisit only when a real client hosts on gitolite
(scope decision, Context item 2).

### Comparison table (all eight criteria)

| Criterion | A. Cron publisher (historical) | B. GitHub Organization | C. GitHub App (adopted target) |
|---|---|---|---|
| Event + latency | Poll every 15 min, with no upper bound on scheduling delay; misses intermediate edits entirely | No event channel of its own — a ruleset enforces a merge gate, it does not notify; would still need a webhook subscription (same as C) layered on top | Webhook push, near-instant per subscribed event; real number not yet measured (AC-1 open) |
| Where it runs | `anwisa`'s own self-hosted runner (`[gates]` lane); nothing executes inside the client repo | Same as C for the actual check execution — org rulesets add policy enforcement, not a compute location | Webhook receiver's own process (a VPS under ADR-009's agents-only fleet); nothing executes inside the client repo |
| Status return | Statuses API via a personal account's PAT, which needs collaborator write access to the client repo | Statuses/Checks API via org-level admin grant | Checks API via the App's own installation token, scoped to one repository |
| What lands in the client repo | Nothing — no workflow file or factory code | Nothing directly, but the repository itself moves under the factory's org | Nothing — no workflow file or factory code |
| Client isolation | Weak: one PAT with broad collaborator access covers every repo it can reach; a leak's blast radius is that whole set | Weak: org membership is an all-or-nothing trust grant per client, larger than a scoped App install | Strong: one App installation and one installation-scoped token per client; a leak's blast radius is exactly that one repository |
| Vendor policy (client code seen only by OpenAI/Anthropic/Google) | Same allow-list applies to whatever reads the polled diff; no additional exposure from the mechanism itself | Same allow-list; org-level access does not by itself widen who reads the code, only who could | Same allow-list; the webhook payload/diff is client code exactly like any other checkout (D5) |
| Cost | Ongoing: a scheduled workflow run every 15 min on a self-hosted runner, plus the throttling delay is itself a cost (a later fix had to be built around it) | A one-time org-move/admin-grant negotiation with the client, then org rulesets are free to run; no metered compute either way | One-time App registration (~10 min, owner-side) plus the same ongoing webhook receiver hosting cost C already needs; no metered GitHub-hosted compute (D5) |
| Hosts other than GitHub (GitLab, Bitbucket) | N/A — this mechanism is a workflow inside `anwisa`'s own GitHub Actions; porting it to poll a GitLab/Bitbucket API is possible but untested here | N/A — GitLab/Bitbucket have no direct equivalent of a GitHub Organization ruleset; a rough analogue (GitLab group-level push rules, Bitbucket workspace permissions) is unresearched | Both GitLab and Bitbucket have their own app/webhook primitives (GitLab webhooks + access tokens, Bitbucket Cloud apps + webhooks) with PR/MR objects and review APIs shaped similarly to GitHub's — closer to a portable adapter than to gitolite, but neither is designed or tested here; they sit between the GitHub and gitolite columns of D2's table, not identical to either |

Sources: A and C's rows restate "Alternatives considered" A/C above with citations already given
there (D5); B's rows restate "Alternatives considered" B above. The
GitLab/Bitbucket row is new: neither the source issue nor the research behind this ADR measured either
platform directly — the row states the boundary the issue step 2 asked for (what carries over,
what does not), not a researched recommendation.

---

## AC status

- **AC-1 (App installed on a consumer, description-edit latency measured on ≥3 edits).** Open.
  The webhook path is designed: GitHub pushes each subscribed event to the receiver behind a TLS
  proxy, which verifies the signature and drops duplicate deliveries. What is **not** done: the
  measurement this AC asks for — description-edit latency on **≥3 edits of one PR**, with numbers
  recorded. That step
  is read-only: compare the webhook receiver's event-log timestamps on its host against the
  PR-description-edit timestamps on GitHub; the edits themselves go through the GitHub API, and
  nothing is written on the host. Read-only access to that log belongs to PM/dispatcher sessions
  through the fixed CI-host diagnostic script, not to worker sessions, and not through free-form
  SSH. Condition for return: a PM/dispatcher session adds a `webhook-log` section to that
  diagnostic script (or runs an equivalent read-only lookup) and performs the ≥3-edit
  measurement.
- **AC-2 (check run published back from the App, proving the reverse channel).** The reverse
  channel is the Checks API: `scripts/publish-app-check-run.ps1` publishes a check run under the
  App's slug against a PR head with the App's installation token. It closes once it runs against
  AC-1's throwaway latency-measurement PR, which waits on the same read-only access as AC-1.
- **AC-3 (ADR merged with the comparison table).** Met by the "Comparison table" under
  "Alternatives considered", covering all eight step-2 criteria (event/latency, execution
  location, status return, client-repo footprint, isolation, vendor policy, cost, and the
  GitLab/Bitbucket boundary) for mechanisms A/B/C.
- **AC-4 (follow-up implementation issues filed, or a recorded reason to wait).** Not filed. The
  issue's AC-1 requires a measured number rather than a statement that it works, which makes AC-1's live latency number a
  precondition for scoping real implementation work — filing an implementation issue before that
  number exists would be exactly the "guard kept in reserve" (a guard filed against a future that has
  not arrived) both this issue's own "Out of scope" section forbids and the standing "no
  speculative gates or work" rule (a guard must not measure a future that has not arrived) argues
  against. Condition for return: AC-1/AC-2 complete — no owner decision is pending on this path
  any more ("Who creates the GitHub App" below is answered); the remaining blocker is a
  session-role gap (the CI host SSH access policy grants read-only CI-host SSH to PM/dispatcher sessions, not
  worker sessions), not a further owner decision.
- **AC-5 (tracker/code-hosting section, GitHub-specific inventory, no new App-scheme part makes a
  GitHub PR mandatory for the tracker).** Met by D1–D3 above; D4's App recommendation adds no new
  PR dependency — the App reads and writes against a consumer's existing PR/Checks surfaces, the same
  surfaces D2/D3 already inventory, not a new one.

---

## Who creates the GitHub App

This was a class question (ADR-009 D3 form), not a one-off case: creating and installing a GitHub
App is an OAuth/account-permission-granting action under the owner's own GitHub identity
(`usov-andrey`) — outside ADR-009's D1 reversible-action latitude, which governs the factory's own
operational choices but does not reach a client-side permission gate the executing agent runtime
itself enforces (ADR-009 D3's own named class: "a client-side harness guard... the agent does not
edit permission settings on a relayed decision," D5).

**Answer: the owner creates the App** under their own account by hand; agent sessions do not.
The order, so the form is filled once: (1) an agent session stands up the webhook receiver, gets its URL/secret, and writes
the owner a step-by-step instruction (permissions, events, URL, where the App ID/key go); (2) the
owner creates the App from that instruction and installs it only on a consumer; (3) an agent session runs
AC-1/AC-2 against the installed App. Step 3 (AC-1's ≥3-edit latency measurement) remains open — see "AC status" above; the blocker there is a session-role
gap (the CI host SSH access policy's read-only grant covers PM/dispatcher sessions, not worker
sessions), not this class question, which no longer applies once the App already exists.

This decision governs future clients too: an agent session does not create or install a GitHub App
under the owner's account for a new client; it prepares the receiver and instruction, the owner
creates and installs the App by hand, per client, each time.

---

## Triggers for revisit

- AC-1's measured latency comes back materially different from "near-instant" (D4's
  recommendation assumes a webhook is fast; if the receiver's own queueing or the VPS network
  path adds minutes, D4 needs re-weighing against A's unbounded polling delay).
- The first real client arrives hosting on gitolite (Context item 2's scope cut ends; D2's
  table stops being hypothetical and starts being designed against).
- The first real client arrives hosting on GitLab or Bitbucket (the comparison table's
  GitLab/Bitbucket row is currently unresearched; a real client forces the research this ADR
  deferred).
- A single GitHub App installed across several client repositories is tried and found to need
  per-client isolation this ADR did not anticipate (D4/Alternative C currently assumes one
  installation per client, per the source issue's own architecture, but that count is untested at
  scale).
- The owner revises the "Who creates the GitHub App" answer above (currently: the owner creates and
  installs every client's App by hand, an agent session never does) — that revision would
  supersede this ADR's D4/D5 assumptions about who performs App creation, not the App-as-mechanism
  recommendation itself.

## What cannot be changed without revisiting this ADR

- Treating the tracker (GitHub Issues) as anything other than the factory's one queue/decision
  substrate, regardless of which code-hosting adapter a client uses.
- Building a gitolite-hosting path without a real client on gitolite to design it against (scope
  cut, Context item 2).
- Granting a code-hosting credential (App installation token or PAT) broader than one client
  repository's own scope, without a fresh cost/isolation argument recorded here.

## Related

ADR-007 (zero-copy gate execution — the internal-product case this ADR distinguishes
itself from), ADR-009 (reversible actions; D3's client-side-guard carve-out is the basis for "Who creates the
GitHub App" above), milestone v2.0.
