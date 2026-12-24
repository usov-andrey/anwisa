# Secrets

Anwisa keeps no secret in the repository and has no product secrets of its own: publishing keys
and environment identifiers belong to the project that is published and live in that project.

## Where secrets live

Credentials live in a per-user directory outside every checkout, so an IDE or agent that watches
the project folder never sees them:

| OS | Directory |
|---|---|
| Windows | `%LOCALAPPDATA%\agent-secrets` |
| macOS | `~/Library/Application Support/agent-secrets` |

`scripts/lib/reviewer-env-path.ps1` resolves the directory; `.claude/settings.json` denies agent
reads of it and of `.env` files. The deny rules are a safety net, not the protection: the
protection is that the files are not inside the project.

## Why the key is kept outside the project folder

A key once reached an agent without any read: the harness sent a "file changed" notice with the
file's content. Read denials do not catch that. A secret must not sit where an IDE or agent
watches files.

## Rules

1. Never paste a secret into chat or pass it as a command argument. Agents never create or print
   one.
2. Revoke a temporary credential at the service that issued it as soon as the task ends.
3. Scripts load a secret into their own process environment only and restore the caller's
   environment afterwards; no secret is written to git, logs or PR text.

## Legacy reviewer account token (games)

`scripts/gh-reviewer.ps1` is the only entry point for the reviewer account. It reads
`reviewer.env` from the secrets directory: one line `GH_TOKEN=<token>`, a classic personal access
token with the `repo` scope. It sets a separate `GH_CONFIG_DIR` so the main account's `gh` login
is untouched. When the token has expired the script refuses (exit 1) and prints
`reviewer token expired at ...`; the owner issues a new classic token under the reviewer account
(GitHub → Settings → Developer settings → Personal access tokens) and rewrites the file in the
same format.

## GitHub App private key

`scripts/publish-app-check-run.ps1` takes the App's private key with `-PrivateKeyPath`
(`scripts/lib/github-app-jwt.ps1`, `Import-GitHubAppPrivateKey`). The PEM file lives on the host
that runs the call, mode `600`, owned by a user that CI runners cannot read: whoever holds the key
can mint an installation token and publish check runs. GitHub shows the key once, at
**Generate a private key**; a lost key is replaced, not recovered, and old keys are deleted on
the App's settings page. The App ID and installation ID are not secrets.

Where each install keeps its files is operational data of that install, not of this repository.

## Implementer GitHub App

The owner registers the App from `docs/process/implementer-app-form.md` and moves the downloaded
key straight into the secrets directory; App ID and installation ID are not secrets and go into
the install's `app.json` through `render.py --app-file`. Only `app-token.py` reads the key: it
passes the key path, never the key or a token, as an argument, and writes tokens only to the
0600 cache, to child environments (`SORTIE_GH_TOKEN`, `GH_TOKEN`) and to git's credential pipe.
Revoke: the App's page → **Private keys** → **Delete**; tokens expire within an hour.

The cache is `<install>/.app-token/token.json`; `key_path` points to the key in the external
secrets directory (0600).

GitHub calls from Sortie hooks read a current App token through the `gh` shim, which renews
the cached token when needed. Installs without an App keep the plain hook authentication.
App-backed Codex sessions skip login profiles and shell snapshots to keep the shim first on
`PATH`. Agent `gh` calls fail if the App identity cannot be supplied and never fall back to
the launcher's personal login. The dedicated reviewer launcher supplies its own identity.

## Reviewer GitHub App (anwisa)

The [registration form](process/reviewer-app-form.md) prepares the separate App and live
acceptance. `render.py --reviewer-app-file` records only IDs and a private-key path in
`reviewer-app.json`. The macOS reviewer launcher mints a new installation token per invocation
through `app-token.py`; the key stays in the external secret store. Permissions are exactly
Contents/Metadata read and Pull requests/Checks write, scoped to the target repository, with
positive lifetime at most one hour. No reviewer token is cached. A non-secret issuance receipt
is fsynced to `<install>/.reviewer-token/issuance.jsonl` before the child receives its token.

`gh-reviewer.ps1` refuses the legacy PAT, environment and proxy paths for profiles that require
the reviewer App. Before revoking a shared PAT, verify that each installation has a separate
reviewer credential. Track the revocation and its receipts in the private archive.
