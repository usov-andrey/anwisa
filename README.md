# Anwisa

Anwisa is an engineering harness for agent-driven development. It supplies versioned
roles, repository checks and a reproducible installation of [Sortie](https://github.com/sortie-ai/sortie),
which dispatches work, independent review and CI reactions on your Mac. Project state
stays in Git, GitHub and the target repository; sessions and models can be replaced.

It is for maintainers who want agents to work on their own GitHub repositories with
explicit permissions and evidence. Development happens here, in `usov-andrey/anwisa`,
which started with fresh history; the earlier repository is a private archive. This is an
evolving maintainer-operated system, not a hosted service.
Outside issues and pull requests are not accepted; see [CONTRIBUTING.md](CONTRIBUTING.md).

## Requirements

- macOS for running Sortie and the launchd watchdog. Rendering and building also work on Linux.
- Git, Python 3.12+, PowerShell 7+ (`pwsh`), Go 1.27.1+ and GNU make for this pinned build.
- GitHub CLI (`gh`) authenticated for the target repository: code/PR/issue writes and
  permission to inspect collaborators and invitations and create labels. Git must be able to clone it.
- A target repository whose default branch is `main` (sessions branch from `origin/main`) with
  at least one pull-request check on GitHub: Sortie merges only on green checks.
- A [reviewer GitHub App](scripts/anwisa/mac/README.md#reviewer-app), or a separate
  reviewer account with write access as an alternative. The reviewer and maintainer
  logins go in the inputs.
- The CLIs of the agents you select, authenticated on your Mac, before starting agent sessions:
  Claude Code and Codex by default, or [Claude Code alone](docs/process/first-run.md#use-one-subscription).
  Review [agent settings](scripts/anwisa/mac/agents.json), model availability and local
  permissions for your accounts. No model API key is required by Anwisa.
- Network access to fetch Sortie and Go dependencies. The build pins upstream `v1.27.0`
  at `6e397dc85b75f2919e88cc4546089da0b540a3dc` and applies all 18 Anwisa patches.

## Quickstart

Obtain a checkout of Anwisa and open a terminal at its root. Prepare a non-secret input file:

```sh
mkdir -p build
cp examples/consumer/render-inputs.json build/install.json
```

Edit `build/install.json`: replace `repo`, `directory` (an absolute, new or empty install
path without spaces), `name`, `reviewer_login` and `trusted_authors` with your values.
For a reviewer App, add a `reviewer_app` object with the five fields of the
[App form](docs/process/reviewer-app-form.md) and drop `reviewer_login`:
the App supplies it. Select the target repository in the App's installation first.
Set `repository_inputs` to the absolute path of your [repository input directory](scripts/anwisa/mac/README.md#repository-inputs).
The example's account and repository names are placeholders. To add host tools
and rules, configure external [profiles](scripts/anwisa/mac/README.md#profiles).

Render a preview from those inputs with one command. Rendering writes only to
`build/preview`; it leaves the final install path untouched:

```sh
python3 scripts/anwisa/mac/render.py --inputs build/install.json --output build/preview
```

Build the pinned Sortie tag, apply every patch in order, run the affected Go tests and
produce `build/sortie/bin/sortie` with one command (the output directory must not exist):

```sh
python3 scripts/anwisa/ci.py build --output build/sortie
```

The Go tests run without the caller's credentials: the build removes every `SORTIE_*`
variable and every credential-like one (a name with `TOKEN`, `SECRET`, `PASSWORD` or
`API_KEY`, for example) from their environment.

Create the installation. Onboarding checks reviewer write access or a write invitation
(for an App, that it can get a token for the repository) before creating the install, clones the target into `repo/` and Anwisa into a clean,
detached `anwisa/` at the receipt's pin, copies the binary, checks drift and creates
`anwisa:` queue labels. It validates the workflow and leaves services stopped:

```sh
pwsh -NoProfile -File scripts/anwisa/onboard.ps1 -InputsFile build/install.json -SortieBinary build/sortie/bin/sortie
```

If onboarding fails after cloning, inspect the reported path and remove only that new,
partial install before retrying. Existing installations are never overwritten. For local
rehearsals, onboarding accepts `-AnwisaSource` and `-RepositorySource` git URLs or local
repositories. This does not skip the reviewer-access check.

Before operating, give the target repository its own `AGENTS.md`, requirements and checks,
and review the rendered workflow and agent permissions: sessions execute code on your Mac
with broad local access. Configure the independent reviewer's isolated authentication
as described in the [Sortie installation and operation guide](scripts/anwisa/mac/README.md).
That guide also covers starting Sortie, launchd, status reporting and pin updates.
To undo this setup, delete the new install directory and remove its queue labels if unused.

The `readme-install` CI job runs on `macos-latest` for every pull request that changes
this README, the Sortie template or the install scripts. It executes every shell block above in order in a scratch
repository, builds the real patched Sortie and validates both preview and installed workflow.
The same rehearsal runs locally with `SORTIE_README_SMOKE=1` through
`scripts/tests/run-tests.ps1`. Only GitHub permission and label calls are simulated in the
rehearsal; git clones, rendering, patching, Go tests, build and validation are real.

### First tasks

[First run](docs/process/first-run.md) scans the connected repository, proposes three to seven
improvements with evidence, and queues the ones you agree to.

## Design and operation

[ARCHITECTURE.md](ARCHITECTURE.md) explains the boundaries; [ROADMAP.md](ROADMAP.md)
records sequencing. [AGENTS.md](AGENTS.md) routes agents to one role.
[ADR-013](docs/decisions/ADR-013-sortie-execution-layer.md) describes Sortie's execution
role; [ADR-014](docs/decisions/ADR-014-how-anwisa-opens.md) records the public-repository
and contribution policy. Target repositories own their product rules and runtime tools.

## License and security

Anwisa is licensed under [Apache-2.0](LICENSE). [NOTICE](NOTICE) identifies the bundled
Sortie patches and their changes; upstream Sortie is also Apache-2.0. See
[SECURITY.md](SECURITY.md) for private vulnerability reporting.

## History

Anwisa was extracted from a consumer repository. Its earlier `GAME.md` kept
`architecture/constitution.md` out of the mandatory reading chain; this repository does not
carry that file. The session-log format was kept outside the required-reading chain for the
same context-budget reason. The historical lineage explains where these patterns came from;
it does not select a project or repository for a current Anwisa session.


Environment variables that carried the source game's prefix are now named `ANWISA_`;
`scripts/lib/legacy-env.ps1` still reads the old name of the variables that cross into
consumer repositories, for consumers that set it.
