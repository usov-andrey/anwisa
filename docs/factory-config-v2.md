# Consumer configuration `.anwisa/factory.json` v2

Stage E7. Every process and its code live in anwisa; a consumer changes
**values only** and keeps just the tools of its own product. This file is the whole surface a
consumer may touch.

* Schema: [`contracts/factory-config-v2.schema.json`](../contracts/factory-config-v2.schema.json)
  (JSON Schema 2020-12, `additionalProperties: false` everywhere).
* Validator: `pwsh -File scripts/factory-config-check.ps1 -ConfigPath .anwisa/factory.json`
  (exit 0 valid, 1 invalid, 2 usage). Tests: `scripts/tests/factory-config-check.tests.ps1`.
* Examples: `contracts/fixtures/factory-config/` (`valid-example.json`, `minimal.json`).
* Dry run: `pwsh -File scripts/factory-config-dryrun.ps1 -ConfigPath <file> -TargetRoot <checkout>`
  runs the shared checks that accept `-RepoRoot` against the consumer tree read-only and
  counts violations per check (empty baseline unless `baselines` names one). It fails if the
  target tree changed.

v2 supersedes the v1 manifest of `scripts/onboard.ps1`. The v1 keys `targetRepo`, `anwisaRepo`,
`pin`, `maxPinAgeDays`, `projectId`, `secretName` keep their meaning; `gateSets` is replaced by
`requiredChecks` + `pathRules`.

## Keys

| Key | Meaning |
|---|---|
| `requiredChecks` | anwisa check ids (from `scripts/gates.json`) that must be green on every PR |
| `checkClasses` | optional: required-check id -> `waiting` / `formatting` / `code`, read by the daily red-run summary of `shift-velocity.ps1` with `-Summary` | (Historical reference: tag `anwisa-2.x-final`.)
| `pathRules` | `paths` (globs) -> `checks`, for CI and for the agent's local verify (`appliesTo`); a file matching no rule runs everything |
| `productChecks` | commands of the consumer's own product tooling, run opaquely (`schedule`: `pr`, `main`, `daily`) |
| `productSetup` | one command that installs the consumer's toolchain |
| `mainCheck` | workflow file of the consumer's main check (e.g. `verify-main.yml`); the Mac loop copies it into its local entry and the red-main rules need it |
| `runnerLabels` | labels CI jobs must carry to land on the consumer's runners |
| `baselines` | check id -> repo-relative file with the consumer's own accepted debt; only for checks that take a baseline (`link-check`, `function-duplication-check`) - the validator rejects any other check |
| `domainLabels` | labels of the consumer's domain, optionally tied to a machine resource |
| `machineResources` | scarce machine resources (id, capacity) counted like a WIP cap |
| `evidence` | where proof artifacts live and what binds them (`commit`, `issue`, `none`) |
| `ciHosts` | CI hosts and runners (below): `hosts` (cores, memory, `addressFile`), `runners` (name, host, repo, labels), `workflowLanes` (workflow file -> `runs-on` labels) |
| `privateRunners` | instead of `ciHosts` when the runner inventory is not in the repository (below): `labels` and optional `opsRepo` |
| `merge` | `executor` (`github-auto` now; a gitolite executor is added later as a new value with its own code in anwisa), `method`, `deleteBranch` |
| `shiftRules` | numbers only: `wipCap`, `tickMaxMinutes`, `staleClaimMinutes`, `queueDepthMin`, model names, `escalateModelFromRound` |

## CI hosts and runners (`ciHosts`)

VPS and runners live in one configuration file and are checked by
code. A consumer's `.anwisa/factory.json` is the source of truth for its layout. anwisa's own
manifest has no runner inventory (see `privateRunners` below).

* `hosts[]`: `id`, `cores`, `memoryGb`, `addressFile` (repo-relative file holding the address; the
  address is never copied into this section).
* `runners[]`: `name`, `host` (a hosts id), `repo`, `labels` exactly as GitHub lists them.
* `heavyLabels` and `hosts[].heavyCeiling`: the machines of every repo that carry a
  heavy label are the per-server ceiling of simultaneous heavy checks. `runners[]` lists the
  machines of every repo on the host; the config check fails when a host lists more heavy machines
  than its ceiling, and the factory loop reads `actions/runners` of every repo in `runners[]` each
  pass and files `heavy-label-layout-drift` when a heavy label differs from the record.
  Because a heavy check can only run on a heavy-labelled machine, a host never runs more heavy
  checks at once than its ceiling, whichever repositories they come from; repositories sharing a
  host contend only for those slots.
* `workflowLanes[]`: `workflow` (repo-relative file) and its `runsOn` labels. Optional `expression: true` for a `${{ }}` `runs-on` (each label must appear as a quoted literal in it).

* `repos[]`: the repositories of the pipeline (`targetRepo` is always included).
  Onboarding a repository means registering its VPS runners and recording them in `runners[]`
  **before its first PR**; the check is red without a runner. GitHub-hosted
  compute (`ubuntu-*`, `macos-*`, `windows-*` in `runs-on`) is forbidden, temporary or not - there
  is no "keep `ubuntu-latest` for now" option. The check is red on any such
  `runs-on` in `.github/workflows` of the repo root, and when both `ciHosts` and `privateRunners` are missing. Limit: only the
  checked repository's own workflows are scanned; other `repos[]` entries get the runner check only, and
  their workflows are covered by their own CI. `scripts/onboard.ps1` refuses to onboard a repository with
  no recorded runner and generates `runs-on` from the runner's labels.

The validator checks: unique host ids and runner names; a runner's host is declared; every lane
label is carried by some runner (case-insensitive, as GitHub matches labels); and, with a repo
root (default: the parent of `.anwisa/`), that each `addressFile` and workflow exists, that each
workflow's real inline `runs-on: [...]` lists equal the declared labels, and that no workflow with
a `runs-on` list is undeclared. Reconciling the section with the live `gh api .../actions/runners`
result, moving runners between hosts and the VPS1 overload are after alpha.

## Private runner inventory (`privateRunners`)

ADR-014 keeps host addresses, SSH users and ports out of the public tree. A manifest whose
runner inventory is not in the repository declares just the self-hosted labels its workflows may
use. The optional `opsRepo` names a separate private repository that holds the hosts and runners,
when there is one.

```json
"privateRunners": { "labels": ["gates", "verify", "verify-main", "expedite", "probe"] }
```

anwisa's own [`.anwisa/factory.json`](../.anwisa/factory.json) uses this form. The runner
inventory of anwisa's own manifest is not in any repository. This public repository has no
self-hosted runner, and its `privateRunners` labels apply only to a private copy. Host addresses,
SSH users and ports are private, kept in each device's SSH configuration. Consumers keep their own
`ciHosts` in their own private manifests. The VPS scripts, runbook and diagnostics are in this
tree: [`scripts/vps/README.md`](../scripts/vps/README.md) and `scripts/ci-host-diagnose.ps1`.

The validator requires self-hosted labels and, when `opsRepo` is supplied, checks that it
identifies a separate repository. With a repo root, it also checks every workflow's
`runs-on` fallback for `self-hosted` or a declared label. `hosted-runner-check`
reads the same labels.

For anwisa's own file, `requiredChecks` lists the check ids run by the `pr-gates` workflow jobs
(`scripts/gates.json`, tier `pr-gates-job`); `scripts/tests/factory-config-check.tests.ps1`
fails when the two differ. A workflow `runs-on` that is not an inline list is rejected. `pin` is the commit the file was written against.

Main protection has no key: one protection for every consumer (code owners, last-push approval).

## What the validator enforces beyond the schema

Check ids exist; path rules name declared checks; product ids never collide with anwisa ids;
ids are unique per section; a domain label never shadows an anwisa label; a label's resource
and an evidence entry's labels are declared; baseline keys are required checks; `**` is a whole
path segment. Warnings (exit stays 0): an empty `requiredChecks`, a required check that no
rule mentions.
