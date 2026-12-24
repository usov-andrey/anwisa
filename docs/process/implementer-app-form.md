# Implementer GitHub App registration and installation

The public Implementer App gives Sortie an identity of its own for pull requests, comments and
commits. Install it on the repository owner's account and select the repositories managed by
Sortie. The controller scopes each implementer token to one repository. Installation tokens
last up to one hour.

## 1. Update the App registration

In the account that owns the existing App, open **Settings → Developer settings → GitHub Apps**
and edit the Implementer App. Set the repository permissions below, then make the App public
under **Advanced**. Keep its existing private key.

For a new registration, open the [prefilled form](https://github.com/organizations/anwisa-dev/settings/apps/new?name=anwisa-implementer&description=Sortie%20implementer%20for%20anwisa%3A%20pull%20requests%2C%20comments%20and%20commits.&url=https%3A%2F%2Fgithub.com%2Fanwisa-dev&public=true&webhook_active=false&request_oauth_on_install=false&contents=write&pull_requests=write&issues=write&workflows=write&checks=read&metadata=read&actions=write&statuses=read)
and confirm **Any account** under **Where can this GitHub App be installed?** before creating
the App. Leave the callback and setup URLs empty, turn off OAuth authorization during
installation, device flow and webhooks, and leave event subscriptions empty. Use a separate
registration for the Reviewer App.

| Repository permission | Access |
|---|---|
| Actions (`actions`) | Read and write |
| Checks (`checks`) | Read-only |
| Commit statuses (`statuses`) | Read-only |
| Contents (`contents`) | Read and write |
| Issues (`issues`) | Read and write |
| Metadata (`metadata`) | Read-only |
| Pull requests (`pull_requests`) | Read and write |
| Workflows (`workflows`) | Read and write |

Leave all other repository, organization and account permissions at **No access**.
Commit statuses access lets Sortie read the combined status. Actions access lets the
implementer dispatch workflows and read their logs. Workflows access lets it push changes under
`.github/workflows/`.

## 2. Install on the repository owner's account

From the App's settings, open **Install App**, choose the repository owner's account, then
choose **Only select repositories** and select the repositories the owner designated for Sortie.
If the App is already installed on that account, update the repository selection and accept
any pending permission changes for that installation.

Share the **App ID** from the App's **General** page and the **installation ID** from the
installation page URL with the controller.

## 3. Store the private key for a new registration

On the App's **General** page under **Private keys**, generate a private key. Move the download
to the local secret store. For the default App name, the shell commands are:

```sh
mkdir -p "$HOME/Library/Application Support/agent-secrets"
chmod 700 "$HOME/Library/Application Support/agent-secrets"
mv "$HOME"/Downloads/anwisa-implementer.*.private-key.pem "$HOME/Library/Application Support/agent-secrets/anwisa-implementer.pem"
chmod 600 "$HOME/Library/Application Support/agent-secrets/anwisa-implementer.pem"
```

Share only the key path. Keep key and token values out of chat, logs and the repository.

## 4. Controller cut-over

After the owner approves the permissions on GitHub, the controller prepares the non-secret
`--app-file` JSON with the App slug, App ID, installation ID, public bot user ID and absolute
key path. The controller schedules the install update in a drain window and checks that
`app-token.py refresh` reports a fresh mint for that install's repository. The rendered configuration
trusts the implementer's `<slug>[bot]` comments and keeps its identity separate from the
reviewer's.

To roll back an install, the controller restores its previous render and authentication
configuration in a drain window.

## Thin gate access

For a consumer using `onboard.ps1 -AnwisaAccess app`, install the existing Implementer App
on the consumer repository. Its installation on the anwisa owner's account needs Contents
read access to the pinned anwisa repository and the additional repositories listed in
`anwisaAccess.readRepositories`. All repositories in that list use the same installation.

A person sets the consumer repository's Actions variable `ANWISA_APP_ID` to the App ID and
stores the existing private key in the Actions secret `ANWISA_APP_PRIVATE_KEY`. Onboarding
reports presence by name. Each generated job requests a short-lived Contents-read token
for the listed repositories, including anwisa.
