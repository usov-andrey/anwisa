# Reviewer GitHub App: registration form for the owner

The implementer App is already installed. The reviewer needs a **second** App so its reviews
come from a separate identity. The owner completed sections 1-3 for the rehearsal. The private archive holds the live receipts.

## 1. Register the App

In a browser signed in as an owner of `anwisa-dev`, open the prefilled form:

https://github.com/organizations/anwisa-dev/settings/apps/new?name=anwisa-reviewer&description=Independent%20Sortie%20reviewer%20for%20anwisa.&url=https%3A%2F%2Fgithub.com%2Fanwisa-dev&public=true&webhook_active=false&request_oauth_on_install=false&contents=read&pull_requests=write&checks=write&metadata=read

For your own account, open https://github.com/settings/apps/new with the same query string, and
use your account wherever this form names `anwisa-dev`.

Check these values before pressing **Create GitHub App**:

| Field | Value |
|---|---|
| Name | `anwisa-reviewer` (if taken: `anwisa-dev-reviewer`) |
| Homepage URL | `https://github.com/anwisa-dev` |
| Callback URL, setup URL | Empty |
| OAuth authorization, device flow, webhook Active | Off |
| Repository Contents, Metadata | Read-only |
| Repository Pull requests, Checks | Read and write |
| All other permissions, subscriptions | No access / none |
| Where can this App be installed? | Any account |

Send its **App ID** to the controller. It is not a secret.

## 2. Store the private key

On the App's General page: **Private keys → Generate a private key**. Move the download into
the owner's secret store without opening it or putting its contents in chat:

```sh
mkdir -p "$HOME/Library/Application Support/agent-secrets"
chmod 700 "$HOME/Library/Application Support/agent-secrets"
mv "$HOME"/Downloads/anwisa-*reviewer.*.private-key.pem "$HOME/Library/Application Support/agent-secrets/anwisa-reviewer.pem"
chmod 600 "$HOME/Library/Application Support/agent-secrets/anwisa-reviewer.pem"
```

Send only the path if it differs. Never send the key or a token.

## 3. Install on the rehearsal repository

**Install App → anwisa-dev → Only select repositories → anwisa-rehearsal → Install**.
Send the installation ID from the final page's URL. The helper narrows each mint to
one repository.

## Installing on another account

In `anwisa-dev → Developer settings → GitHub Apps → anwisa-reviewer → Advanced`, choose
**Make public** (installable on any account). Then **Install App → the target account → Only select
repositories**, selecting only the repositories the reviewer must reach. Verify the
installation with an installation lookup: it must return the selected repositories and exactly
Contents/Metadata read and Pull requests/Checks write. Installing on another account needs no
new private key. Installation grants access; moving a target's reviewer to the App is a
separate step. The private repository inputs decide which repositories require the App: the
launcher requires it, with no PAT fallback, for each one whose entry sets `appRequired`.

## 4. Controller continuation

After the owner supplies the IDs and key path, the implementer/controller can obtain the public
bot user ID and prepare a non-secret JSON file with exactly these fields:

```json
{
  "slug": "anwisa-reviewer",
  "app_id": 1,
  "installation_id": 1,
  "bot_user_id": 1,
  "key_path": "/absolute/path/to/agent-secrets/anwisa-reviewer.pem"
}
```

Replace the example IDs with the registered values. Render with `--reviewer-app-file <json>`
in addition to O12's `--app-file`, targeting the installation repository. The renderer rejects
the same App in both roles, records the reviewer configuration in `render-inputs.json`, sets
the reviewer login and adds the App login to the trusted-text allowlist (`trusted_authors`, which
the controller supplies without the retired reviewer account). Drift checks and
install updates preserve both App inputs. Never edit the running pinned clone to install this.
The controller owns installation updates and restarting Sortie.

The production entry point remains `gh-reviewer.ps1`, launched on macOS through
`gh-reviewer.sh` or the rendered `pwsh-startup.py --reviewer`. The launcher mints one token per
invocation through O12's `app-token.py`, with exactly Contents/Metadata read and Pull requests/
Checks write. It validates the response's repository, permissions and expiry (positive and no
more than one hour), then fsyncs an issuance receipt to `.reviewer-token/issuance.jsonl` before
passing the token to PowerShell through its environment. Audit these receipts with
`pwsh -NoProfile -File scripts/reviewer-token-access-check.ps1 -JournalPath <install>/.reviewer-token/issuance.jsonl -Repo <owner/repo>`; missing, empty or malformed journals fail instead of SKIPPED. The receipt has time, agent/run ID,
repository, App ID, expiry and permissions; no credential. It never reads `reviewer.env`.

Every App verdict requires `-ReviewedSha`, including request-changes and comment. The script
creates an in-progress `anwisa/review-required` check on that SHA, verifies the returned App
ID/slug, posts the pinned review, checks the returned author/SHA/state and rechecks the PR
head. It completes the check with `success` only for approve, `failure` for request-changes,
and `action_required` for comment. Neutral would satisfy protection and is not used. A
publication failure attempts a failing conclusion; an unavailable completion leaves the
in-progress check blocking. A concurrent push needs a verdict on its new SHA.

The App uses REST. `/user` is not an installation-token identity endpoint; check-run publisher
metadata confirms the actual App. Sortie owns claims, so App reviews compare the PR's
`rfg-implementer-session:` stamp when present and always reject the reviewer's own PR. They
never read issue comments through an App that has no Issues permission. Independent review
sessions remain the controller's responsibility.

## 5. Live acceptance before cut-over

Record API receipts and URLs in the private archive.
`anwisa-rehearsal` is private on a free plan, where GitHub refuses branch protection and
rulesets, so steps 1, 2 and 4 and the merge result of step 5 run in O10 on the
cut-over repository:

1. On a scratch PR authored by the implementer App, record protection before any reviewer
   verdict. Keep administrators subject to protection, with no bypass actor.
2. Record whether GitHub counts the App's approval for the required review/last-push rule
   (the approval probe). Do not infer this from the review API's success. The new repository does not
   require code-owner review; GitHub only names users and teams as code owners.
3. Record the reviewer App ID as `publisherAppId` for `anwisa/review-required`
   in the private protection canon. On rehearsal require that context with
   `app_id: <reviewer App ID>`; do not use null or -1. At final cut-over retain the manifest's
   required CI contexts and their expected GitHub Actions source as well.
4. Before a reviewer success exists, set the same context to success using a different account
   (a commit status is sufficient). Capture that protection still blocks the PR. The test must
   not use an admin merge bypass. This worker must not merge, approve or enable auto-merge;
   the controller supplies any test verdict and merge attempt through its authorized rehearsal.
5. Have the independent reviewer publish its verdict through the rendered launcher. Capture
   its review author, commit, check App ID, conclusion, mergeability and controller-owned merge
   result. Then repeat after a new push or request-changes to prove the old verdict does not
   release the gate. Read discussion text only through the trusted-comments filter.
6. Record the mint response expiry and issuance receipt (without opening token/key files).
   Confirm the installation lists only rehearsal. An actual one-hour wait is unnecessary for
   this expiry-response criterion.

GitHub references: [installation-token minting](https://docs.github.com/en/rest/apps/apps#create-an-installation-access-token-for-an-app),
[check runs](https://docs.github.com/en/rest/checks/runs),
[expected status source](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-protected-branches/about-protected-branches#require-status-checks-before-merging),
and [code owners](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-code-owners).

## 6. Retire the anwisa classic PAT after live proof

The owner identifies the classic PAT used by the human reviewer account for anwisa, revokes it in GitHub
**Settings → Developer settings → Personal access tokens (classic)**, and removes that anwisa
credential from `reviewer.env` without opening or posting its value. Record only the revocation
time and credential name. If the same PAT serves the games, first preserve their current reviewer
with a separate game-only credential; do not revoke the shared credential until that is done.
No game App migration is authorized by this issue. The code refuses PAT/env/proxy review
paths for the rehearsal and final repository even before PAT revocation. The live anwisa repository now requires the App; retire its PAT after live proof, without
changing or revoking credentials still needed by the games.

To undo an incomplete rehearsal: the controller stops its scratch session, closes its scratch
PR and deletes the scratch branch; uninstall/delete only the reviewer App and its key after
confirming no live install depends on it. Do not remove O12's App or the shared rehearsal
repository, or weaken production protection.

## Live protection migration

After the source PR is merged and installed, capture main's full protection JSON
before and after the API change in that PR. Preserve all required CI contexts and
`enforce_admins`; add `anwisa/review-required` with the reviewer App's id (the canon's `publisherAppId`) as its only
publisher, disable `require_code_owner_reviews` and `require_last_push_approval`,
and keep `required_approving_review_count: 0`. All other settings remain unchanged.
Run `scripts/repo-protection-audit-check.ps1` with `-RepositoryInputs <absolute path>
-Repo <owner/name>` to select the private canon.

The independent reviewer publishes the source PR's head-bound App review through
the rendered launcher; the implementer never approves or merges its own PR. The
controller records a real App-reviewed merge and an all-`proposals/**` merge with
green required CI and no review session. The policy and its fail-closed automatic
check are documented in [review areas](review-policy.md). Installation and review
identity configuration can precede the merge; the new protection cannot.
