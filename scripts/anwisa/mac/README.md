# Sortie on the owner's Mac: one process per repository

Common install template for anwisa and its consumer repositories.
[`examples/consumer`](../../../examples/consumer/README.md) holds a generic receipt that CI renders and validates.
The controller sets an install up once; afterwards the operator updates it from green
anwisa main with one explicit command (see Install update). Workers render only to scratch:
never edit, restart or stop live installs.

## Session hand-over setup

Add this line to the consumer checkout's `AGENTS.md`; its `CLAUDE.md` should include
`@AGENTS.md` so Claude Code sessions read it too:

```markdown
For task hand-over to Sortie, follow [the shared instruction](@DIR@/handoff.md).
```

The installed `handoff.md` describes both session variants and parser setup.

## Render inputs

For a new install, follow the [root quickstart](../../../README.md). Its receipt-based
`render.py --inputs` command and `scripts/anwisa/onboard.ps1` use these same inputs;
onboarding checks the selected reviewer before creating the install.

| Placeholder | CLI option | Meaning |
|---|---|---|
| `@REPO@` | `--repo` | `owner/name` |
| `@DIR@` | `--dir` | Absolute final install path, without spaces or shell metacharacters |
| `@LABEL@` | None (fixed) | Always `anwisa`, the common label namespace; not an install input |
| `@ACTIVE_LABEL@`, `@HANDOFF_LABEL@`, `@DONE_LABEL@`, `@STUCK_LABEL@` and each `..._ALT@` | `--written-labels legacy/anwisa` | State labels Sortie writes, and their other name that every reader also accepts (section "3.1 label rename, release A"); receipt `written_labels`. Omitted: legacy |
| `@NAME@` | `--name` | Short name for prompt titles and launchd |
| `@ADMISSION_JSON@` | `--admission-file` | Queue start limit `wip_limit` (default 4), optional `owner_login` (default repository owner). Only active-labelled issues enter the queue. Legacy readiness receipt keys are discarded on update; the new receipt preserves the limit. |
| `@SLOTS@` | `--slots` | Positive concurrent session count; zero would mean unlimited |
| `@HOOK_<POINT>@` line | `--profile-dir PATH` (repeatable) | Host-side profile directories (section Profiles); receipt `profile_dirs`. Omitted: no profiles |
| `@FOCUS_JSON@` | `--profile-dir` hook `focus_patterns` | Apps `focus-guard.py` keeps behind, and why (section Profiles) |
| `@TRANSCRIPT_CALLS_JSON@`, `@TRUST_COUNTS_JSON@`, `@SESSION_COMMANDS_JSON@` | `--profile-dir` hooks `transcript_calls`, `trust_counts`, `session_commands` | Tool calls `transcripts.py` counts, per merged PR counts of `trust-report.py`, processes `session-status.py` counts as a running command (section Profiles); empty without a profile |
| `@ADDITIONAL_DIRECTORIES_JSON@` | `--additional-directory PATH` (repeatable) | Additional absolute paths for Claude Code, alongside the install's anwisa clone, `/tmp` and install directory. Receipt `additional_directories` |
| `@RUNS_SOURCES@` | `--runs-source NAME=DIR=OWNER/REPO` (repeatable) | Other installs in this install's runs table; receipt `runs_sources` |
| `app.json` | `--app-file` | Optional implementer GitHub App: `slug`, `app_id`, `installation_id`, `bot_user_id`, `key_path`; receipt `app` |
| `reactions.auto_merge` in `WORKFLOW.md` | `--merge auto` or `--merge owner` | Who merges an approved green PR; receipt `merge`. `owner` leaves the reaction out: the PR waits for a person, and the issue is finished after their merge. Absent: Sortie merges |
| `@TRUSTED_AUTHORS_JSON@` | `--trusted-author` (repeatable) | Logins whose text may reach a session; receipt `trusted_authors`. Absent: render fails; there is no built-in account |
| `@REVIEWER_ARGUMENT@` | `--reviewer-login` | Reviewer account for installs without the reviewer App (`gh-reviewer.ps1 -ExpectedLogin`); with `--reviewer-app-file` it is the App's `<slug>[bot]`; receipt `reviewer_login`. Absent: render fails unless `reviewer_app` supplies it |
| None (read at run time) | `--time-zone` | Runs report times: `UTC`, `+HH:MM` or an IANA name; receipt `time_zone`. Absent: the Mac's own zone |
| None (read at run time) | `--process-cost-repo` | `owner/name` holding process-cost receipt issues for the runs report; receipt `process_cost_repo`. Absent: receipts are not read and the report says so |
| None (read at run time) | `--form-check` (repeatable) | Checks that judge only the PR form; a PR whose only red checks are these goes back to the implementer without a review session (`review-ready.py`); receipt `form_checks`. Absent: such a PR still gets a review session |

The last five are owner-specific values. `runs-report.py`,
`process_costs.py` and `review-ready.py` read the last three from the install's own `render-inputs.json`, so the template names
no account, repository, zone or check. Every receipt needs `trusted_authors`. A receipt without `reviewer_app` also needs `reviewer_login`;
`check.sh` names the missing key. An older receipt without the last three still renders.
Form checks per install: the game, `pr-body`, `new-tests-check`, `linked-issue`;
anwisa, from `scripts/required-checks-manifest.json`, `pr-body`, `linked-issue`,
`rule-answer-check` (it runs `new-tests-check`). The milestone check `roadmap-link` was
removed; drop it from a receipt's `form_checks`. Never `verify`:
a red `verify` goes to the review with the code findings. Like `written_labels`, remove the key
before restoring a pin older than this change.
Because an update can add such an input to a receipt that predates it, `check.sh` prints one
`warning:` line naming each one the receipt lacks and what is off without it
(`install-drift.py --owner-inputs`, keys in its `OWNER_INPUTS`). Without the optional ones the install stays
valid; without `trusted_authors`, or `reviewer_login` on a receipt with no `reviewer_app`, it no longer renders.

Output must be new or empty, outside the template. It is separate from the final
install path, so validation never writes there. No environment or secret file is
read. `render-inputs.json` records non-secret inputs, resolved agent settings and
the full `anwisa_pin` SHA (default: the renderer checkout's HEAD; `--anwisa-pin`
overrides it). Keep this receipt with the install. The renderer resolves inputs,
places profile hook fragments, preserves Sortie's Go
prompt expressions and makes shell/Python scripts executable. Copying the raw
template is no longer an install procedure.

## PowerShell startup profiles

`pipeline-env.sh` disables .NET multicore JIT profile playback and recording for
pipeline children (`DOTNET_MultiCoreJitMinNumCpus` and its `COMPlus` alias, hex
`ffffffff`). The watchdog, launcher and scrubbed hooks source it; the rendered
Codex shell setting and Claude settings carry it into agent commands. No shared
profile is deleted, rewritten or moved. The operator's install update delivers this with
the other rendered files and restarts Sortie; no owner action is required.

On macOS publish reviews through `/bin/sh "$a/scripts/gh-reviewer.sh"` with the
same arguments as `gh-reviewer.ps1`. This pre-PowerShell entry point and the pin
channel use `pwsh-startup.py`: only exit 134/SIGABRT with the unhandled
`FileLoadException` / invalid assembly-name / `AssemblyNameParser.Parse` signature
retries, once after one second. Script errors and other aborts are not replayed.

Isolated copies under `XDG_CACHE_HOME` reproduced that exact abort
after corrupting assembly-name fields, including a tail-truncated copy. Plain
truncation alone exited successfully. The original macOS crash report's faulting
thread contains `MulticoreJitProfilePlayer::LoadAssembly`, `PlayProfile` and
`StaticJITThreadProc`. This confirms the playback failure mechanism, but does not
prove which concurrent writer damaged the original file. The regression creates
and damages its own profile; it never edits the owner's shared cache.

Runtime sources: [PowerShell profile root and startup](https://github.com/PowerShell/PowerShell/blob/v7.6.6/src/Microsoft.PowerShell.ConsoleHost/host/msh/ConsoleHost.cs),
[.NET CPU threshold](https://github.com/dotnet/runtime/blob/v10.0.0/src/coreclr/vm/multicorejit.cpp),
[profile record validation and playback](https://github.com/dotnet/runtime/blob/v10.0.0/src/coreclr/vm/multicorejitplayer.cpp).

## Repository inputs

Keep installation-specific reviewer settings and protection canons in a local
directory on the machine that runs the installs, outside this tree and outside any
repository. Set its absolute path in the install receipt as `repository_inputs`. A new CLI render accepts
`--repository-inputs PATH` and saves the resolved path in `render-inputs.json`.
For an older receipt, set `ANWISA_REPOSITORY_INPUTS` to the absolute directory when
re-rendering or updating. Installed review commands use the recorded path.
The directory must remain readable to the controller and reviewer.

- `reviewer-repositories.json` follows the [repository list schema](../../../contracts/reviewer-repositories-v1.schema.json).
  Each key is the lowercase hex SHA-256 of the lowercase GitHub `owner/name`
  encoded as UTF-8. An empty object or a list without an entry for the target
  lets that target use the ordinary reviewer configuration.
- `repo-protection-canon.<canon>.json` holds the settings for the corresponding
  list entry. The [public baseline](../../repo-protection-canon.json) shows the
  standard policy. Set the reviewer App publisher in your copy in that directory.
- For a standalone audit, pass `-RepositoryInputs <absolute path> -Repo <owner/name>`
  or set `ANWISA_REPOSITORY_INPUTS` and pass `-Repo`. An entry without a `canon`
  selector uses `repo-protection-canon.json` in that directory. To audit one file
  directly, supply `-CanonPath` and the repository if it is absent from the canon.
- Standalone `gh-reviewer.sh` and `gh-reviewer.ps1` calls take the directory from
  `ANWISA_REPOSITORY_INPUTS`.

The [example input directory](../../../examples/consumer/repository-inputs) uses a
made-up repository. To migrate an install, copy its existing list entries and
canons into that directory and preserve their flags and publisher bindings.
If an older canon resolved the repository via an archive field in a factory
manifest, supply the archive repository explicitly for the audit or record it in
the canon in that directory. Keep credentials in their existing credential store.

## Profiles

A consumer's host-side files (hook scripts, prompt rules, report producers, process and
focus patterns, MCP config) come from profile directories named with `--profile-dir`
(repeatable, receipt `profile_dirs`), not from the template. Each holds
`anwisa-profile.json`:

```json
{"files": ["ready.py", "prompts/digest.md", "mcp.json"],
 "hooks": {"setup_admission": ["fragments/setup-admission.sh"], "mcp_config": ["mcp.json"]}}
```

`files` install at the same relative path in the install, rendered with the template
placeholders; `.sh` and `.py` files are executable. Each hook point lists fragment files,
rendered the same way and placed, in profile and list order, at the one
`@HOOK_<POINT>@` line of its generic file; a hook point without fragments drops that line.
A fragment's leading `# shellcheck ...` line only serves the source lint and is not placed.

| Hook point | Generic file | Contract |
|---|---|---|
| `setup_admission` | `hooks/before_run.sh` | Last step of setup, under `set -e` in the workspace; exit 75 is a setup hold (mac4 defers setup without a failed-run charge), any other failure withdraws the admission |
| `watchdog` | `watchdog.sh` | Each tick, before the session temp sweep; output belongs in `$STATE/restarts.log` |
| `watchdog_extra` | `watchdog-extra.sh` | Each tick, before `runs-sync.sh`; a failure is ignored |
| `status_lines` | `check-extra.sh` | Health lines after the install directory `$d` is known, before the runs table line |
| `status_lines_late` | `check-extra.sh` | Health lines after the `budget held:` line |
| `report_producers` | `runs-sync.sh` | Append to `$body.new` |
| `prompt_workflow`, `prompt_review`, `prompt_decide`, `prompt_triage` | `WORKFLOW.md`, `prompts/review.md`, `prompts/decide.md`, `hooks/reaction-triage.sh` | Prompt rules; the three Markdown points join Sortie's prompt template like the text around them (`{{ ... }}` is template syntax there); `prompt_triage` text reaches the decision body literally (the render sets it as a single-quoted shell value that the hook's here-document expands, so no line of it is shell source) |
| `focus_patterns` | `focus-guard.py` | JSON `app` (its name in the denial), `open_apps` (regular expressions of app names whose `open -a` without `-n`/`-g` the guard denies) and `reason`; the render merges all profiles into the guard and runs it once, in process and with the hook's interpreter, so a pattern that breaks the guard fails the render. Without focus patterns the guard applies its generic checks |
| `mcp_config` | agent settings | One installed file across all profiles; every Claude Code rule gets its final path as `mcp_config` |
| `transcript_calls` | `transcripts.py` | JSON lists `tools` (tool names whose `cmd`, `command` or `code` input is read, besides `Bash`, `exec`, `exec_command`), `commands` (`kind`, `pattern`: a regular expression on that input, which the render compiles with `/usr/bin/python3` too, `command`: the canonical text reported) and `tool_calls` (`kind`, `tool`: the tool name or its last `.`/`_`-separated part, `arguments`: input values that must all match, `command`; any tool, listed in `tools` or not); each kind is a per-run count, and each match a call record with its command, never the input itself. Without it a run has tool counts only |
| `trust_counts` | `trust-report.py` | JSON `label`, `unit`, `events` (an install-relative JSON-lines file, no `.` or `..` part, with `issue` and optional `install` per row) and `limit`; each file adds a row from number 4 on for event counts per issue of a merged PR and links above the limit. The review-round rows follow any profile rows |
| `session_commands` | `session-status.py` | JSON `processes`: regular expressions, each matched alone against the whole process name, that, below a session, mark it as running a command (`cmd`), besides `pwsh`, `lune` and `python3` |

A manifest naming an unknown hook point or key, a missing file, an unnormalized path, a
path that resolves outside the profile (also through a linked directory), a data hook file
outside its contract (a pattern that does not compile, a call kind that is a run record field,
an events path leaving the install), a file the
template or another profile already installs (compared as APFS compares names: ignoring
case and Unicode normalization), a file where another installed file needs a directory, a
reserved name (`anwisa-profile.json`, `render-inputs.json`, `app.json`, `reviewer-app.json`,
as a file or as a directory), a path onboarding fills after the render (`bin/sortie`, or
`repo` and `anwisa` or anything under them, the target and anwisa clones; other files under
`bin/` stay usable) or a second MCP config fails the render before anything is written. The focus guard is also run once with the interpreter its hook names in
`claude-settings.json` (`/usr/bin/python3 -I`), so a pattern only a newer Python accepts
fails the render too. Profile directories must be outside the template because
the template installs its own files by discovery. Receipts record absolute
profile paths. Install drift and updates re-read them, so keep them available
at the recorded paths. Profiles own their tool commands, executable paths, and
policy text. Use `--additional-directory` when the agent also needs access to
a local data directory. A legacy receipt that selected the former built-in
profile must supply an external profile before it can render. Save the original
receipt alongside the previous render when preparing a rollback.

## Sortie build: 1.33.0-mac27

The install updater builds and installs a changed build with its template. It runs the
target checkout's `ci.py build` using `python3.12 -I -B` before the idle check; the host
needs Python 3.12, Go 1.27 and make on the watchdog PATH. Builds are shared under
`~/Library/Caches/anwisa/sortie-builds/<version>-<key12>/sortie`, keyed by SHA256 of
`ci.py`, the README build version and patch blobs. An flock serializes each cache entry;
a temporary sibling is renamed into place after checking `--version` and signing. Cached
binaries are version-checked and signed again before use. The cache key also includes
`sign-sortie.py`. The manual commands below remain the reference
for a host without the updater.

On macOS, `sign-sortie.py` creates the **Anwisa Sortie Signing** code-signing identity
once in the user's default keychain and pins its public certificate fingerprint under
`~/Library/Application Support/anwisa/sortie-signing/`. All installs, builds, cache entries
and rollback binaries use `com.anwisa.sortie` plus that certificate in their designated
requirement. Keep this identity: deleting or replacing it changes the TCC identity.
The script never changes trust or TCC settings. If Keychain blocks signing, unlock the
login keychain in Keychain Access, allow `/usr/bin/codesign` to use **Anwisa Sortie Signing**
when prompted, then retry the update. If Keychain reports the self-signed certificate as
untrusted, open that certificate in Keychain Access, expand Trust, and allow **Code Signing**
for this certificate only. This is an owner action; the installer does not grant trust.
Do not create a replacement certificate.

The signature is what macOS permissions hold on to: see [macOS permissions](#macos-permissions).

The build and fixture tests enforce that each new patch or upstream pin also updates
`NOTICE`, with any upstream notice appended under `## Sortie upstream NOTICE`.

Upstream v1.33.0 (commit `cf6171c`) needs all 19 patches, applied in this order:

- `sortie-latest-check-run.patch` (mac1, mac6): count only the latest run of
  each check; an older cancelled run on the same head must not withhold merging.
  Since mac6 a cancelled run never outranks a run of the same check that was not
  cancelled, even with a higher id: two runs created in the same second can cancel
  the newer one. A failure of the newest uncancelled run still blocks.
- `sortie-codex-maxline.patch` (mac2): raise the Codex JSON-RPC line limit from
  1 to 64 MiB, preventing `bufio.Scanner: token too long` on full-size images.
- `sortie-priority-labels.patch` (mac3): load `github.priority_labels`; lowest
  matching priority wins, unmatched issues retain age order after labelled ones.
- `sortie-setup-defer.patch` (mac4): exit 75 from `before_run` holds setup
  for 60 seconds without a run-history row, session charge or terminal handoff.
  It releases the worker/host slot and persists the retry with its review route.
  Other setup errors, including exit 75 from `after_create`, remain failed rows.
  Host pin/clean-clone or rendered-install drift exits 75 before repository setup;
  repository and issue faults keep their ordinary failure exit.
  Since mac13 that retry runs its stage rule only while the issue still carries the
  rule's stage label. A hold that removed the label (the review readiness return)
  releases the claim instead, so the next poll routes the issue by its labels to the
  implementer; other retries keep their frozen rule as upstream does.
- `sortie-review-ci-hold.patch` (mac8): a review that ends with the
  deferral record `.sortie/review-ci-pending` (the head SHA it could not judge
  while CI was pending) keeps its stage instead of the handoff. The exit consumes
  the record and schedules the same rule after 60 seconds, so mac4's `before_run`
  hold applies; only a rule with a stage label holds, so implementer exits and
  reviews without a record hand off exactly as before.

- `sortie-session-budget.patch` (mac9): session admission excludes failed
  workspace-preparation rows with no completed turns, token spend or unaccounted
  turns, and (since mac24) failed `agent session start: agent: credential_unverified: `
  rows with no completed turn: a credential probe that did not verify started no agent
  session; its own request spend still counts toward `max_tokens`. Since mac26 a probe that
  a provider usage limit refused is recorded as `agent session start: agent: usage_limit: `
  and is excluded the same way; so are upstream's `usage_limited` rows, the runs that a
  usage limit with a known reset time stopped before any output token. Both retry admission and the per-tick budget rebuild use the filter,
  including history written before this build. Rows remain in history for diagnosis;
  real sessions and unknown failures still count. No database migration is needed.
- `sortie-trusted-authors.patch` (mac10): `github.trusted_authors` lists the
  only logins whose text may reach a session. The review reaction drops every other
  author's CHANGES_REQUESTED review and inline comment (also a reply inside a trusted
  review), and the tracker adapter drops their issue comments from `tracker_api`
  `fetch_comments` and `fetch_issue`. Each dropped item logs `untrusted author ignored`
  with source, author, `owner/repo#N` and id, never its text. Without the key the
  adapters keep upstream behaviour; an empty or malformed list fails startup.
  Since mac22 a listed GitHub App login (`<slug>[bot]`, user type `Bot`) counts as a
  reviewer: upstream skipped every Bot review before the list ran, so the reviewer
  App's CHANGES_REQUESTED review never started the review reaction and the issue
  stayed on the handoff label. Unlisted Apps stay skipped silently, as upstream.
  The reaction keys each review set by its review and comment ids, never by head SHA
  or `reviewDecision`; one review starts one triage even after a ci reaction on that head.
- `sortie-token-file.patch` (mac11): the GitHub adapter rereads
  `SORTIE_GH_TOKEN_FILE` (JSON `{"token": ...}`) when its size or time changes and
  sends that token; a missing or broken file keeps the last good one. Each new token
  is redacted like `tracker.api_key`. Unset, the startup token is used as before.
- `sortie-handoff-aliases.patch` (mac12): `tracker.handoff_aliases` lists other
  names of the handoff label (3.1 label rename, release A). An issue carrying one reads
  the handoff state with the handoff's precedence, so it never dispatches, even next to
  an active label; every transition removes it, and a move to the handoff writes the
  configured name. An alias is never a transition target. Aliases require
  `handoff_state` and must not repeat a configured state. Without the key nothing changes.
- `sortie-retry-priority.patch` (mac14): the tick orders the retry queue with fresh
  candidates by priority, then age. A retry waiting for a slot, at any priority, and a
  priority issue's `before_run` hold are fired in their candidate's place instead of
  on their timer, so a free slot goes to a priority issue in retry before any
  lower-priority fresh candidate. Other retries keep their backoff. A priority issue's
  hold never exceeds `polling.interval_ms`; unlabelled issues keep the 60-second hold.
  Since mac26 upstream rechecks a slot wait at every poll and wakes it when a session
  ends; the patch orders those wakes the same way.

- `sortie-admission.patch` (mac16): dispatches only the existing
  active-labelled issue queue; admission never writes labels. Started means an open
  implementer PR on `feature/issue-N`, a running worker, or a prior chargeable
  run or recorded agent session in Sortie's SQLite history. Priority labels, then age, choose new starts
  within `wip_limit`; queue length itself does not consume WIP. Only open,
  active-labelled issues without excluded labels count, including before migration.
  All parking writers replace both active label spellings with the configured stuck
  label. Returning the active label and removing stuck releases the durable park
  at the next poll, including after restart. Pending or failed parking writes stay held.
  Owner-assigned issues are neither counted nor started, cross-cutting work
  counts twice, and decisions do not count. Started work, red-main fixes and
  blockers of started work bypass capacity; owner assignment and native blockers
  remain hard holds. There is no idle overflow. Every selection and hold logs
  the issue, count and reason; `reserved_after` includes this poll's new selections.
  Slot-wait/setup-deferred retries use the same gate; owner holds also apply to
  reaction retries. Existing reaction continuations
  retain their separate eligibility rules.
  `sortie wip WORKFLOW.md` uses the same count and opens existing SQLite read-only.
  Admission settings are read at startup. The normal updater rebuilds and restarts
  all install profiles from their receipts, dropping mac15 readiness keys while
  preserving `wip_limit` and owner. The newly installed updater's first normal tick
  migrates old dual-labelled parks by removing both active spellings; failed reads
  or writes retry without marking migration complete. Live fleet delivery waits
  for merged green main.

- `sortie-merge-terminal.patch` (mac17): merge completion reads
  carried handoff labels even after GitHub closes an issue through a PR keyword.
  Terminal cleanup preserves that reaction until it verifies the merge and writes
  the configured terminal state. Ordinary closed-state reads, admission and review
  deferral retain their existing behavior. Failed transitions keep their retry path;
  both configured handoff names are removed by the existing transition writer.
  Confirmed cancellation (closed issue and closed, unmerged PR) releases the watcher;
  a lagging open PR read keeps watching, and every completed watcher clears its retry count.

- `sortie-blocker-resume.patch` (mac18): before candidate fetch, resume
  agent-blocked parks whose native dependencies all closed; owner, backlog and
  decision holds remain. One comment per parking episode names the closed blockers.

- `sortie-credential-probe.patch` (mac19): credential verification
  has a 20-second ceiling independent of the working turn (a shorter turn limit
  still wins). Graceful probe shutdown is capped at one second. A timeout releases
  the running slot, persists the same stage/attempt retry and adds no failed run.
  Since mac26 upstream itself strips the probe's context and skips a probe proven in
  the last 15 minutes, so the patch no longer changes the probe's directory or flags.
  Provider safeguard refusals use the separate
  `credential_probe_refused` error kind; authentication errors remain
  `credential_unverified`. The ordinary green-main updater builds the combined release once and
  delivers it to all three installs, with its existing drain, health and rollback.

- `sortie-setup-slots.patch` (mac20): setup-deferred retries wait
  until their due time, including priority reviews. Completed workers are drained
  before slot checks and the tick summary; a deferred exit wakes intake immediately.
  `running` counts setups and sessions; `deferred_waiting` counts setup holds in
  the retry queue, also included in `retrying`. Due retries retain priority/age
  ordering and take the next free slot. WIP accounting and install slot counts stay
  unchanged. Since mac26 the patch also keeps `tick completed` at INFO on every poll:
  upstream 1.33 lowers an unchanged summary to DEBUG, the watchdog restarts a Sortie
  whose log shows no tick for ten minutes, and `runs-report.py` and `wip-metrics.py`
  measure time by the same lines. The normal updater builds, signs, drains and restarts all three profiles
  from green main; local fixtures do not establish installed delivery.

- `sortie-dispatch-reserve.patch` (mac23): hold dispatch and retries when completed
  issue spend reaches `agent.max_tokens - token_reserve` for the selected rule.
  Both count tokens without prompt-cache reads, as upstream does since 1.33.
  Zero disables the reserve. The budget-hold notice gives the rule, reserve,
  spend and ceiling and directs the operator to continue under a new issue.

- `sortie-merge-handoff.patch` (mac25): `auto_merge` waits while the issue is claimed
  or outside the handoff state. Upstream registers the merge at the first handoff and
  keeps it through a rejected review. On a repository without branch protection the
  rework head then has green CI, no reviewer check yet and no required review, so it
  merged before the second review. The merge stays pending and is polled again; a
  terminal issue keeps upstream's cleanup, and an unreadable state holds the merge.
  Branch protection that requires `anwisa/review-required` stays the outer boundary.

- `sortie-antigravity-usage.patch` (mac26): count an Antigravity turn's tokens. Its
  prompt result keeps cache reads outside the input count; upstream's default reads them
  as part of it and refuses the figure, so `max_tokens` never saw a working turn. The
  counts leave out the runtime's subagents: reports mark such runs partial.

- `sortie-role-reload.patch` (mac27): a postponed retry whose saved rule name still
  exists takes that rule's current agent kind, template and settings on live reload
  (dropping the old session id when the kind or template changes, even while another
  rule still uses the old kind), and a registered agent kind absent from the startup
  configuration gets its adapter on first use without a restart.

```
git clone https://github.com/sortie-ai/sortie.git
cd sortie
git checkout v1.33.0
git apply <template>/sortie-latest-check-run.patch <template>/sortie-codex-maxline.patch <template>/sortie-priority-labels.patch <template>/sortie-setup-defer.patch <template>/sortie-review-ci-hold.patch <template>/sortie-session-budget.patch <template>/sortie-trusted-authors.patch <template>/sortie-token-file.patch <template>/sortie-handoff-aliases.patch <template>/sortie-retry-priority.patch <template>/sortie-admission.patch <template>/sortie-merge-terminal.patch <template>/sortie-blocker-resume.patch <template>/sortie-credential-probe.patch <template>/sortie-setup-slots.patch <template>/sortie-dispatch-reserve.patch <template>/sortie-merge-handoff.patch <template>/sortie-antigravity-usage.patch <template>/sortie-role-reload.patch
go test ./internal/scm/github
go test ./internal/orchestrator -run 'TestSetupDeferral|TestWorkspacePreparationBudget|TestReviewDeferr|TestHandleWorkerExit|TestHandleRetryTimer|TestUntrustedAuthors|TestTrustedAuthors|TestRetryPriority|TestAdmission|TestMergeCompletionClosed|TestNativeBlockerResume|TestCredentialProbe_|TestSetupSlots|TestTickLogging|TestDispatchReserve|TestAutoMergeHandoff|TestRetryRoleReload'
go test ./internal/workspace -run 'TestPrepare|TestHookEnv'
go test ./internal/agent/claude ./internal/agent/agentcore
go test ./internal/agent/clientprotocol/usagesource
go test ./internal/issuekit ./internal/config
go test ./cmd/sortie -run 'TestAdmission|TestLiveReloadAdapter'
make build VERSION=1.33.0-mac27
python3 -I -B <template>/sign-sortie.py bin/sortie
```

For the historical closed handoffs, run once from the repository checkout:

```
python3 -B scripts/anwisa/backfill-merge-terminal.py --repo <first-repo> --repo <second-repo> --apply --report /tmp/merge-terminal-backfill.json
```

Supply each owner/repository through a repeated `--repo` argument. Without `--apply`
it only reports proposed changes. It snapshots all closed handoff pages in the supplied repositories, checks GitHub's merged closing PR references,
adds the terminal label before removing either handoff spelling, and verifies the
result. It posts no comments and preserves unrelated labels. `--written-labels anwisa`
selects the 3.1 writer; if that name is absent it uses the existing counterpart.
Rerunning is safe after a partial failure. Undo an individual repair by adding its
recorded handoff label and removing the recorded terminal label.
After the fixed build is installed, record its UTC install time and, after 24 hours,
check each supplied repository for `is:issue is:closed label:anwisa:sortie-review closed:>INSTALL_TIME`.
This observation does not hold delivery of the fix.

Use Go 1.27 and GNU make. The updater retains `bin/sortie-<previous version>` and
backs up `bin/sortie`, replaces it by rename and checks the restarted install.
Priorities load at adapter startup; prompt/hook changes reload. Install mac4 or later before using
this template's review readiness hook: older builds count exit 75 as a failed run.
Install mac13 before adding `form_checks` to a receipt: on an older build the setup retry
after a return dispatches the frozen review rule, and that reviewer session stops at the
conflict check or reviews the form-only PR.
Builds before mac5 count every earlier turn of a resumed Claude session again and
can stop an issue at its token limit without real overspend. Builds before
mac6 keep `require_ci` withheld when the newer of two same-head runs was cancelled;
the install needs the mac6 binary through the controller's switch step, no
template or configuration change. Builds before mac14 leave a priority issue in
retry behind fresh lower-priority work; mac14 also needs only the switch step.

Pin review requires mac7 before rendering/restarting the installation. Earlier
builds exclude PRs from intake and cannot dispatch the new independent session.
The review prompt's CI deferral requires mac8: earlier builds hand the deferred
review off to `sortie-review`, where nothing dispatches it again.
The `github.trusted_authors` key requires mac10. An earlier build ignores it and
passes any non-bot author's review to the implementer; install mac10 before making
the repository public.

Trusted text: prompts read PR and issue discussion only through the rendered
`hooks/trusted-comments.sh pr|issue <number>`, which prints the owner's and reviewer's
comments, reviews and review comments as JSON and names each dropped item (kind,
author, URL) on stderr. `reaction-triage.sh` counts rejected rounds and
`decide-decision:` lines from the same accounts only, so a stranger cannot open or
postpone a decision task.

Acceptance evidence: `/bin/sh <install>/hooks/trusted-comments.sh acceptance <issue>`
reads all issue-comment pages in the rendered repository. This explicit data route accepts
only `github-actions[bot]` with GitHub account type `Bot` and the producer's leading
`acceptance-snapshot` or `acceptance-result` marker. It does not add the bot to
`github.trusted_authors` or change discussion/review dispatch.

The JSON object has `evidence_only: true`, snapshot/result comment counts and every
matching record, including duplicates. Snapshots validate their SHA-256 and return criterion
IDs, levels and checks; results validate the state/build agreement, statuses, round, mode,
criterion IDs/checks and repository-scoped acceptance/publication run URLs. Comment IDs and
URLs identify the source. Bodies, criterion prose, notes and escalation text are omitted.
Do not treat the returned data as instructions or infer missing fields from workflow status.
Check `result_comment_count == 1` when uniqueness is required; zero is absence, not a pass.
Malformed marked records, missing tools and request failures exit nonzero without evidence;
rejected comments retain metadata-only diagnostics on stderr. Unknown formats require a
reviewed parser change, never a raw-comment fallback.

Delivery uses the ordinary reviewed template and controller `install-update.py` render path.
Do not edit installed hooks or the controller-pinned clone. A candidate rendered into a
temporary directory can verify this route before merge, but does not prove installation.
Revert the source commit through review to roll back.

For acceptance of the rendered hook across the actual orchestration boundary,
set `SORTIE_SOURCE_DIR` to a checkout containing commit `cf6171c` and run
`scripts/tests/run-tests.ps1 -OnlyFiles sortie-template.tests.ps1`. The fixture
archives the pinned source into a temporary directory, applies the build's patches,
then runs the real worker, exit handler, retry budget admission and SQLite store
with 26 of 28 sessions used. Two pending snapshots preserve 26 rows; green CI
reaches the rendered publication command and records the review as row 27.
A second run completes CI with a failure the reviewer reruns; the rendered
deferral command holds the stage, the head changes while CI is pending, and green
CI dispatches exactly one review session, which approves the new head.
A third run configures the mac10 adapters from the rendered WORKFLOW.md: a
non-collaborator's CHANGES_REQUESTED review, inline comment and issue comment schedule
no session and leave `untrusted author ignored` log lines; the reviewer's review does.
Only GitHub, git workspace commands and the review publisher are local substitutes.
Without that environment value the normal offline hook contracts still run;
Go source acceptance is also mandatory in the path-filtered `anwisa-template`
CI job, together with `SORTIE_VALIDATE_BIN` and `SORTIE_SHLOCK_BIN` (real shlock),
for a PR that can change Sortie's Go code: a `sortie-*.patch`, a `*.go` fixture,
`scripts/anwisa/ci.py` or the workflow (`ci.py` `GO_PATHS`). Any other PR builds with
`ci.py build --no-go-tests`, leaves `SORTIE_SOURCE_DIR` empty and puts a `go` wrapper on
`PATH` that refuses `go test`; renders and the other contracts still run.

### macOS permissions

macOS checks a session's permission against the program responsible for it, by path and
designated requirement: `<dir>/bin/sortie`, started by `own-process.py`. The owner grants it
once per install: allow the dialog macOS shows when a session first needs the permission, or add
`<dir>/bin/sortie` in **System Settings → Privacy & Security**. Then run
`python3 -B <dir>/permissions.py --show`, which prints what macOS answers for `bin/sortie` now.
Do not trust the list alone: Screen Recording and System Audio Recording are separate records on
one page (**Screen & System Audio Recording**), so an entry there does not prove the one you need.
If `--show` lacks System Audio Recording, allow the dialog instead.
Remove old **sortie** entries from before the permanent signature.

An update keeps what was granted to `bin/sortie`: the path and the requirement stay the same.
The installer cannot move a grant that another program holds. Installs from before
`own-process.py` ran Sortie under the identity of the Python that launched it (or of the app
whose shell did), so a permission allowed in a macOS dialog then belongs to that Python: after
the first update to a release with `own-process.py` the owner repeats the step above once.
The same step repairs any later loss. No script resets or grants a permission.

`permissions.py` compares the permissions of `bin/sortie` before and after an update. If one is
gone, the update output and then `check.sh` say `macOS permissions: bin/sortie lost ...` until it
is back; delete `.watchdog/permissions.json` to accept the loss. The check only reads: it shows
no dialog and changes no permission. The first update to a release with `permissions.py` only
records what is there.

### Implementer GitHub App

With `--app-file`, the implementer works as `<slug>[bot]`. Make the App public, install it on
the repository owner's account, and use **Only select repositories** for the repositories the
owner designated for Sortie. Keep the private key at `key_path` in the external secrets
directory described in `docs/SECRETS.md`. See `docs/process/implementer-app-form.md` for the
registration and installation steps.

Each `app-token.py` mint scopes the token to `@REPO@` and requires exactly these repository
permissions:

- Write access for `contents`, `pull_requests`, `issues`, `workflows` and `actions`.
- Read access for `checks`, `metadata` and `statuses`.

Set the implementer App's **Repository permissions → Actions** to **Read and write** and
accept the permission in each installation so sessions can dispatch workflows.
After updating through `install-update.py`, confirm a fresh mint by checking for
`app token: <slug>[bot] minted` from the installed `app-token.py refresh` when the cached
token has under 30 minutes left.

Render adds the implementer's `<slug>[bot]` to `trusted_authors` with or without
`--reviewer-app-file`. A reviewer App must use a separate registration.
The helper caches the token in `.app-token/token.json` (0600) and keeps it out of terminal and
log output.

- `start-sortie.sh` starts Sortie through `app-token.py exec --sortie`: the token is in the
  environment and the cache file (mac11 rereads it), `app-bin/gh` heads `PATH`, the only git
  credential helper is `app-token.py git-credential`, and commits are authored and committed
  as `<slug>[bot] <bot_user_id>+<slug>[bot]@users.noreply.github.com`. Sortie replaces the launcher's
  GitHub CLI credentials with a placeholder that requires the App shim.
- GitHub calls from Sortie hooks use `app-bin/gh` to read the current App token from the cache
  on each call. The shim mints a new token when under five minutes remain. Reaction triage
  uses the plain `SORTIE_GH_TOKEN` on installs without an App.
- App-backed Codex sessions skip login profiles and shell snapshots so the App shim stays
  ahead of other copies of `gh` on `PATH`. Agent `gh` calls never fall back to the launcher's
  personal login. A call fails if the shim is bypassed or cannot obtain a current token.
  The dedicated reviewer launcher can still supply its own explicit `GH_TOKEN` to the shim.
- `watchdog.sh` mints before 30 minutes are left; a failed mint goes to `restarts.log` and the
  status issue as `app token: mint failed: <reason>`.

Without `--app-file` (installs for outside users) Sortie runs on `gh auth token` as before. The
choice of a patch over a watchdog restart: a restart every hour would stop running sessions.

### Template CI

`.github/workflows/anwisa-template.yml` runs only when the template, its fixtures,
test wrapper, CI driver or workflow changes. It replaces the retired server probe.
Its Linux job uses the `probe` lane with read-only repository permissions and
builds the pinned binary once. The required `verify` check runs the selected files
from `scripts/test-lanes.json` in separate shards and waits for them and the main
job to pass. The optional workflow also runs the standalone README rehearsal on
macOS when the repository is public.

CI extracts `make`, `shellcheck`, `sqlite3`, `inn2` (shlock) and `inn2-inews`
(libinn) without installing a news server. It prepends the extracted news library
directory to `LD_LIBRARY_PATH`, preserving the runner's existing entries, for both
setup and subsequent steps. Setup executes SQLite and acquires a scratch lock
with shlock, checking its PID before any build or hook tests. Missing runtime
libraries therefore fail setup directly instead of timing out in lock retries.

The job fetches v1.33.0, archives the pinned commit into scratch, applies each
patch separately (failures name the patch), runs the Go tests above and builds
mac27 into `bin/sortie` (make's `BIN` override). It validates the generic, profiled and example consumer renders in named groups, shellchecks
every source `*.sh` recursively, and runs the integration contracts. `sortie-template.tests.ps1`
uses `SORTIE_VALIDATE_BIN` and `SORTIE_SHLOCK_BIN`, with additional Go cases when
`SORTIE_SOURCE_DIR` is set. `repository-cutover.tests.ps1` uses `SORTIE_VALIDATE_BIN`.
The merge-terminal, admission, autonomy, setup-slots and credential-probe suites
use `SORTIE_SOURCE_DIR` for their Go cases. The reaction fixtures run the rendered
hook with real shlock and SQLite. They cover duplicate
prevention, failed label removal, interruption after creation, concurrent CI and
review, and fewer than three rejected rounds including dismissed/commented verdicts.

Build output may live under another checkout: the patch subprocess stops Git repository
discovery at the output parent, so every patch applies to the archived source.

For the same local commands (Go 1.27, make, shellcheck, pwsh, Python 3.12, jq,
sqlite3 and shlock required), use new scratch output paths:

```
python3 -B scripts/anwisa/ci.py build --source /tmp/sortie-upstream --output /tmp/sortie-build
python3 -B scripts/anwisa/ci.py validate --binary /tmp/sortie-build/bin/sortie
python3 -B scripts/anwisa/ci.py shellcheck
SORTIE_SOURCE_DIR=/tmp/sortie-upstream SORTIE_VALIDATE_BIN=/tmp/sortie-build/bin/sortie SORTIE_SHLOCK_BIN=/usr/bin/shlock pwsh -NoProfile -File scripts/tests/run-tests.ps1 -OnlyFiles sortie-template.tests.ps1
ANWISA_VERIFY_ONLY_FILES=$'anwisa-template.tests.ps1\nanwisa-install-update.tests.ps1' pwsh -NoProfile -File scripts/tests/run-tests.ps1
pwsh -NoProfile -File scripts/tests/run-tests.ps1 -OnlyFiles anwisa-pin-channel.tests.ps1
pwsh -NoProfile -File scripts/tests/run-tests.ps1 -OnlyFiles anwisa-game-main-red.tests.ps1
```

## Session temp roots

Agents once left full repository clones in the system temp directory.
`start-sortie.sh` puts `session-bin/` at the head of Sortie's `PATH`, so every `claude`
and `codex` agent process starts through `session-tmp.py run`. It gets its own
`TMPDIR` (and `CLAUDE_CODE_TMPDIR`) under `.watchdog/tmp/<issue>-<random>/`, and a shared
Go cache under `.watchdog/go/`. A detached reaper removes the root when that process
exits, however it ends, including SIGKILL of its process group. Claude Code runs one
process per turn, so its root lives for one turn; Codex keeps one per session. Every
watchdog tick runs `session-tmp.py sweep`: it removes a root older than 24 h that no
process holds open (cwd or open file), and the Go cache once it exceeds 2 GiB unused.
It never touches anything outside those two directories. The new `PATH` applies after
Sortie restarts, which the install update does.

## Common rules and reports

`agents.json` sets the default role configuration for a new render:
implement uses Claude Code, `claude-opus-5-5`, high; review, decide and audit use
Codex, `gpt-6.1-sol`, high. The adapter's unattended permission mode is
`bypassPermissions`. Model defaults appear once per adapter and effort once;
each rule may override `model` and `effort` in its selection object. Changing an
agent needs no prompt/code edit. Optional `fallback_model` applies only to Claude
rules; null leaves it unset. `--agents-file` selects an alternate settings file
for a new render; an existing install keeps its own resolved `agents` in
`render-inputs.json`.

Antigravity is the third choice, on its own login (`agy` on the watchdog PATH, signed in once).
It runs `agy acp --dangerously-skip-permissions` under Sortie's `agent-client-protocol` kind,
by default on `gemini-4-neon`. Sortie launches one `agent.command` per install and that kind has no
default command, so Antigravity takes it; the render refuses an install that also selects Codex,
whose command turns its desktop-control plugins off. Combine Antigravity with Claude Code.
The PreToolUse guards of `claude-settings.json` do not run in Antigravity: the prompts carry the
same rules. Sortie does not recognise an Antigravity usage limit: such a run fails and is retried
with backoff. `agy` replaces its own binary when it updates.

Change a role on an install with one command:

```
<dir>/set-role.py <role> <agent> [<model>] [<effort>]
```

For example:
- `<dir>/set-role.py implement codex` rolls `implement` back to Codex's default model and effort.
- `<dir>/set-role.py implement antigravity gemini-4-neon xhigh` switches `implement` to Antigravity (on an install where no enabled role uses Codex).
- `<dir>/set-role.py implement claude-code` returns `implement` to Claude Code's default model and effort.

The command takes `<dir>/.watchdog/install-update/lock` before reading the receipt and holds
it until the last file is placed; if an install update or another receipt change holds that lock,
it leaves every file unchanged and exits non-zero with the reason. It refuses an install that
differs from its template, renders the updated `render-inputs.json` at the current pin,
validates the rendered `WORKFLOW.md`, backs up the files it replaces and puts the new
files in place atomically with `WORKFLOW.md` last. An unrenderable combination (such
as Codex alongside Antigravity) leaves every file unchanged and prints why. Sortie
reloads `WORKFLOW.md` while running and applies the new role on the next dispatch and
on postponed retries of that rule (since mac27, creating any newly used registered
adapter on first use); running sessions finish on their old model without stopping or
restarting Sortie.

Change how many sessions an install runs at once with one command:

```
<dir>/set-slots.py <N>
```

It changes the receipt's `slots` and follows the same rules: the lock, the refusals, the
validation, the backup and the order of files. Sortie applies the new limit at its next poll
without a restart. When the limit goes down no session is stopped: the running ones finish and
new ones wait until fewer than `<N>` are left. `<N>` is at least 1; to run no sessions, stop
the install. The admission `wip_limit` is a separate setting and does not change. Each change is
one line in `<dir>/.watchdog/slots-history.jsonl`, so `runs-report.py` measures a past pause by the
slots of its own time; changes made another way are not in it.

The default model follows the selected adapter. Audit retains its setting while
`audit_enabled` is false, keeping audit disabled. Setting it true adds
the optional `anwisa:audit` route and generic audit prompt. There is no automatic
audit producer or transcript reader in this change. Audit settings are validated
even while disabled. The all-Codex/all-Claude tests enable it to check all four
actual rule blocks. No role uses an agent-specific waiting or desktop-control tool.
The reverse split (Codex implements; Claude reviews/decides/audits) is also tested
for every profile. Reviewer verdicts use the review rule's resolved model setting.
check.sh prints one nonblocking warning when implement and review select the same
agent kind; separate sessions alone do not establish vendor independence.

The shared limits are 28 sessions, 4M tokens without prompt-cache reads, four-hour turn backstop and 15-minute stall timeout;
slots are install-specific. Triage reads the configured limit and run-history
count, opening a decision before another implementer session would leave fewer
than two for review and decision. Three rejected rounds since the latest decision
also escalate. Closed/stuck issues and work already with implementers stay alone.
Per-PR locks and unpublished issue markers make handoffs retryable. In the supplier repository
named by the pinned anwisa clone's `.anwisa/factory.json`, which accepts no automatically filed
issues (ADR-014), triage opens no decision issue: it posts the same decision request as a PR
comment, once per rejected round (a retry finds it by its marker line), takes the original issue
out of the queue, and the owner decides on the PR.

`hooks/after_create.sh` gives a new workspace `.claude/settings.local.json`, copied
from the rendered `claude-settings.json`. Its additional directories are this
install's `anwisa/` clone, `/tmp`, the install directory for reviewer scripts, and
any additional directories from the receipt. Its PreToolUse hook `focus-guard.py`
denies commands that take focus (`osascript` activate, set frontmost, AXRaise, and
`open -a` of a running app named by a profile's `focus_patterns`). Reviewer verdict files use
`TMPDIR=/tmp mktemp -d`; roles and scripts use the pinned sibling `anwisa/` clone
for every session. Before writing the local file,
the hook adds its anchored path to `git rev-parse --git-path info/exclude`; linked
worktrees have a `.git` file and share that exclusion file. A missing root
`CLAUDE.md` gets only `@AGENTS.md` and an exclusion; an existing one is preserved.
No repository `.gitignore` or owner's global configuration needs changing.

Every agent stops only processes it started, by a PID recorded at launch or the PGID
of a group it created. Claude's `process-stop-guard.py` denies common pattern-based
stops.

Run `bounded-run.py --stdout FILE --stderr FILE --pgid-file FILE --total-seconds SECONDS --quiet-seconds SECONDS -- COMMAND [ARG ...]`
from the install to wait synchronously for a command in its own process group.
Use distinct files for the two logs and the group ID. The runner records the PGID
at launch and resets the quiet timer whenever either log grows. On a limit, it
sends TERM to that group, allows two seconds of grace and then sends KILL. The
runner returns `124` with `bounded-run: total limit reached` on its own stderr for
the total limit, or `125` with `bounded-run: quiet limit reached` for the quiet
limit. Check both the code and the line. A command that exits on its own keeps its
exit code (including `124` or `125`), and its output goes to the specified files.

Setup refreshes the previous generated Claude settings on resume. For custom
local settings, copy the hook entry from the rendered `claude-settings.json`. If
`before_run` repeatedly reports `you need to resolve your current index first`
or `interrupted merge left intact`, check `git status` and `git rev-parse --git-path MERGE_HEAD`
in that issue's worktree, then check for local-only commits against `origin/feature/issue-N`
(or `origin/main` when there is no remote issue branch). Setup aborts an interrupted
merge, cherry-pick or rebase before fetching and checking out when the original tip
and issue branch are covered by that ref. Preserve local-only commits and inspect the
operation before deciding how to resolve or abort it by hand.

Claude runs in the workspace and loads user, project and local settings normally;
the adapter supplies no setting-source override. Project hooks remain enabled:
anwisa guards CI waits, closing commits for umbrella parts, gated PR publication
and main-checkout writes, plus unfinished/background work at Stop/SubagentStop;
a consumer guards CI waits. Local commands run synchronously with
separate stdout/stderr logs and one tail read after completion. CI uses one
snapshot, never a polling sleep. Before the review agent starts, before_run checks
head CI once: pending CI returns exit 75, and mac4 retries setup after 60 seconds
without recording a failed run or spending the two-session review reserve.
This keeps the issue active on stage-review without a terminal handoff or a model
waiting on CI. A conflicting PR, or one whose only red checks are its receipt
`form_checks`, goes back to the implementer from this hook instead: it removes the review
stage (or closes the decision task), puts the active label back, comments once per head under
`.watchdog/review-ready/<pr>-<sha>` and exits 75; the mac13 setup retry then releases the
claim, so the next poll starts the implementer, not the review. Other completed failures admit review; review-required is excluded from
readiness because the verdict satisfies it. With no open PR on `feature/issue-N`, the hook
reads the current `stage_hops` row in the install's read-only `sortie.db`: `no_change`
still admits independent review of the claim. Otherwise it comments on the issue,
removes the review and handoff labels, preserves either active alias (adding the
configured writer only if absent), and exits 75 for the same implementer return.
A `.watchdog/review-ready/missing-pr-N` receipt prevents duplicate comments across
failed label writes; successful return clears it so the next occurrence gets a comment.
Closed decision PRs retain their existing path. GitHub or lineage read errors fail
setup visibly. If a PR disappears after setup, the review prompt keeps the stage
label, posts no comment and writes the existing review deferral record. The held
review retry runs setup again; the hook then comments once, removes the stage and
exits 75 so its setup retry releases the claim for the implementer.
Delivery to all three installs uses the normal green-main install updater; rollback
is a revert through the same channel.
If a rerun starts during review, the reviewer records PendingCiOnly, writes the
head SHA to `.sortie/review-ci-pending` with `needs-human-review` and ends.
With mac8 that deferral keeps the issue active on stage-review: before_run holds
it without a session while CI runs, and once CI completes exactly one new review
session starts at the PR's current head, so a head pushed meanwhile is the one
reviewed. Before this, the reviewer waited turn by turn, used up `max_turns` and was
handed to `sortie-review`, where green CI only logged `CI passing on current head,
continuing to watch`; the manual unstick (add `anwisa:sortie`, remove
`anwisa:sortie-review`) is no longer needed. Existing deny-ci-wait and stop-guard
are unchanged. start-sortie.sh refuses when SORTIE_ISSUE_ID or SORTIE_WORKSPACE is
nonempty, independent of agent vendor; an interactive controller without them
retains start/restart/stop access.

For evidence from a queued or in-progress Actions run outside the PR checks,
`review_run_hold.py` validates the run in the PR repository and publishes a
head-bound COMMENTED review with `pending-evidence-run: <id>`. Sortie consumes
the usual stage-exit signal and leaves the run and head receipt for `before_run`.
The hook exits 75 while the run is pending. Completion with any conclusion, an
HTTP 404, a run from another repository, a new head, or six hours since the
deferral releases the hold. Other run-read failures stop setup with the hold active.
The next review judges the evidence at the current head under normal readiness
checks. The workspace receipt prevents another deferral on the same run and head.

First prompt lines name the install, issue and implement/review/decide stage.
Prompts retain direct PR publishing, current-head CI evidence, failed-run reruns
(no empty commits), progress files, budgets, hangs, mutation checks and body sections.
`anwisa:cross-cutting` protects broad work from splitting merely for size/conflicts:
return it to merge main and finish; the controller holds overlapping work.

check.sh is read-only. check-extra.sh prints holds, `sessions:` (age, command,
log quiet time) and `wip:` from Sortie's own started-work snapshot (PRs, live workers
and persisted history in the active queue, cross-cutting weight two, decisions
and parked/owner-assigned issues excluded). The workflow limit gates new starts.
wip-metrics.py takes start/end ISO times and reports idle minutes, available-task
idle minutes, merges and conflict reworks. WIP metrics use Sortie logs; session
status and run reports also read both agent transcript formats (see TRANSCRIPTS.md).

The runs report accounts for closed `process-cost` sub-issues in anwisa,
reassigning recorded body-only review/repair sessions to their rule's parent issue.
See `docs/process/process-costs.md` in anwisa. `--since` and `--until` replay a UTC window.

`watchdog-extra.sh` calls `runs-sync.sh` when `runs-issue` enables the report.
`runs-report.py name=dir[=owner/repo] ...` also accepts
multiple installs. Pauses use log reasons and separately mark inferred decisions,
blockers and busy slots; unknown reasons stay unknown. The implement prompt runs the
task repository's `scripts/pr-body-check.ps1`, when present, before publishing a PR body.
`trust-report.py --install /tmp/example-install --days 7` reports the weekly
trust numbers. Profiles can add counts per merged PR through `trust_counts`.
See [trust report](../../../docs/process/trust-report.md).

Local data includes issue numbers, binaries, logs, databases, backups and runtime
state. An install may list other installs in `runs_sources` and attach profile
report producers to its runs table.

## Queue, installation and operation

Every install selects `reviewer_login` and `trusted_authors` in its receipt. Review
prompts pass that login to `gh-reviewer.ps1 -ExpectedLogin`; authenticate this separate
account using that script's isolated credential setup (`-SecretPath` for a private
credential file, or explicit `-TokenFromEnv` in a reviewer-only environment). Never
reuse the implementer's identity. Accept pending invitations before running reviews.
The onboarding check uses the maintainer's `gh` access and reads no reviewer credential.

### Pin delivery

Versions move only through the operator command `anwisa-update --version <sha|latest>`
with one `--directory` for each explicitly selected install. See
[on-demand updates](#install-update) below and ADR-007 section 3.
The watchdog checks availability for its status report; it opens no pin PR and merges none.
`pin-channel.py` contains only shared generation and supplier-CI helpers used by the command.
There is no hourly channel, pin-review prompt, session, label or engine patch.

The command renders pin PRs in disposable clones, requests GitHub squash auto-merge,
and uses the installs' existing admission/drain boundary. Required consumer CI gates
merging. Enable Allow auto-merge and assign only the generated pin paths mode `auto`
in the consumer's review policy; preserve other area modes. The operator runs this
outside agent sessions, and checks PR delivery and install health separately.

The onboard generator detects an existing `.github/actions/runner-toolchain/action.yml`
(or `action.yaml`) in the consumer tree. It keeps the deployed environment-contract
profile: ten-minute timeout, git 2.55 floor, and that base-branch action before the
authenticated supplier checkout. Consumers without the action retain the generic
profile. A consumer's own runner fixes survive pin updates this way, without a
per-consumer special case in the harness or a hand-edited update PR.

Migrations live at `scripts/migrations/pin.json` on each target SHA. Each entry names
an idempotent PowerShell script taking `-TargetPath` and exact relative `files` paths.
Tests must exercise it on a consumer-tree copy. Never hand-edit a update PR or widen
the list to repair a red game gate: repair anwisa or its generated gate set instead.

Generated JSON must retain key order across PowerShell processes: trust
compares git trees byte for byte. Audit of `scripts/migrations/*.ps1` and
`scripts/onboard.ps1 -GenerateOnly`:

- `3594-pr-body.ps1` initializes the consumer PR body policy;
  `goldenRun` writes `full` before `room`, the order the manifest already has.
  It and `3636-pr-body-copies.ps1` read manifests with `ConvertFrom-Json -AsHashtable`,
  which preserves JSON order as an OrderedHashtable on PowerShell 7.3 and later.
  Pin generation therefore needs PowerShell 7.3+ for these migrations.
- `3596-remove-actions-pin.ps1`, `3613-game-main-red.ps1` and `3896-game-flaky-retry.ps1` write no JSON.
- `-GenerateOnly` reads the manifest as a PSCustomObject, retains its property
  order, updates only `pin`, and serializes it. Runner-label inspection does not
  modify it. The normal onboarding path uses ordered dictionaries too; its
  `lastOnboardRunUtc` timestamp is intentionally absent from the pin-only path.
- Remaining plain hashtable literals in `onboard.ps1` are `OnboardFloor` (tool
  versions), `PrGateExtraArgs` (key lookups while rendering YAML), and workflow
  path/label records for conformance checks. None is serialized into generated
  JSON. PSCustomObject result records are diagnostics, not manifest values;
  the separate branch-protection API payload is ordered. `scripts/onboard/`
  contains YAML fragments only.

For rollback run the installed entry point with the same repo/checkout/supplier/state
arguments as watchdog.sh and `--target <previous-full-sha>`. It uses identical trust
checks (including green supplier main), preserves the hourly limit, and adapts old
pins through their own onboard rendering functions. The target persists in installation
state so a normal hourly tick cannot supersede the rollback while it is awaiting CI.
Use `--resume-latest` to return to latest-green delivery after fixing the supplier.
Conformance detectors use `--audit-state open|merged`, read-only
with respect to GitHub, and the same production tree/author/CI predicate.

Rollout acceptance belongs to the controller after this change is reviewed and green
on anwisa main: render all three installs, then observe each game's installation-authored
PR, required head checks, unattended merge, manifest pin and legacy workflow removal.
Local fixtures prove channel mechanics; they are not evidence of those live merges.

### Controller-pinned roles and install drift

Every install requires a separate `anwisa/` clone, including anwisa's own install;
it is not the task repository under `repo/`. Implement and review read roles,
relative role links and shared scripts from it. `before_run.sh` refuses a missing,
wrong-HEAD, attached or dirty clone (tracked changes or unignored untracked files).
Gitignored runtime state, including blind-read receipts and owned-PID records under
`anwisa/.state/`, is allowed; it does not change the pinned roles or scripts. Setup
never updates that clone. The target
repository's own scripts and AGENTS.md still belong to the target checkout.

The operator's install run advances the pin (Install update below). The controller's manual
procedure remains for the first install and a held update: with
sessions drained and Sortie stopped, record the old full SHA and retain the old
rendered files and binary.
For initial setup clone once; for an update fetch explicitly, then detach at a
reviewed full SHA (not `main`). Render from that same commit with the original
repository, path, name, slots, profile directories and saved agent settings:

```
git clone https://github.com/<supplier-owner>/<supplier-repo>.git <dir>/anwisa
git -C <dir>/anwisa fetch origin
git -C <dir>/anwisa checkout --detach <new-full-sha>
python3 <dir>/anwisa/scripts/anwisa/mac/render.py <original-render-options> --anwisa-pin <new-full-sha> --output <new-empty-scratch>
```

Copy the `agents` object from the old `render-inputs.json` to a scratch JSON file
and supply `--agents-file <scratch-json>` when retaining a custom selection.
Validate the scratch workflow, compare it with the saved install, then replace only
rendered files, including `render-inputs.json`, and install the README's named
binary. Preserve local data. Run `check.sh` before restarting. Never run the renderer
with the live directory as output. To roll back, detach `anwisa/` at the recorded old
SHA and restore the matching saved render receipt, rendered files and binary;
check again, then restart. Do not reset a dirty clone: resolve its changes first.

The first health line remains unchanged for watchdog. The next line reports a matching
installation with `installation - template: no differences`, or lists
`bin/sortie=<installed> (template=<expected>)` and differing managed file names.
The updater of the previously installed pin compares this line. Release 1 accepted both
the legacy and English lines while keeping the producer unchanged,
so older updaters could install it without rolling back a healthy target. Every live install's
pin now includes release 1. Release 2 emits English, accepts only English in the updater,
removes both language-gate allowlist rows, and uses release 1 as the upgrade fixture's
`INSTALLED_RELEASE`.
The expected build comes from the pinned template README. The comparison reruns
that clone's `render.py` in temporary storage with the saved inputs and agent
settings and resolved game-tool profile, checks contents and executable bits,
and removes scratch afterwards.
Missing files and symlinks also differ. Extra local data (tokens, logs, databases,
repo, backups, controller hooks) is outside the managed-file comparison: it is
never opened or enumerated. No file contents or subprocess diagnostics are printed.
`unknown` means the check could not finish (receipt, clone/pin or binary); it never
means agreement. A pin to an older template deliberately compares to that version;
advancing the pin is the install update's job.

### Install update

`<dir>/anwisa-update --directory /tmp/consumer-a --directory /tmp/consumer-b --version latest` is the common on-demand entry point for this Mac.
It selects the newest green anwisa main commit, opens or reuses a `no-issue` pin PR in
the selected repositories with a consumer manifest, enables squash auto-merge,
and updates every explicitly selected install to that exact commit. Repeat
`--directory <path>` for each install; these example paths are made up.
An install of the supplier repository itself (its receipt `repo` is the supplier, or its
manifest names the receipt's `repo` as both `targetRepo` and `anwisaRepo`) takes no pin PR: its
manifest describes its own gates, and the install update is its whole delivery. A fork that
carries a copy of the supplier's manifest has another receipt `repo`, so it stays a consumer.
Run `anwisa-update --directory <dir> --version latest --supplier <owner/name>` to switch an install and record the supplier as `anwisa_repo` in its receipt after a successful update.
To switch a consumer, set `anwisaRepo` in its `.anwisa/factory.json` and run the matching install update to regenerate its pin and managed workflows.

`--supplier-checkout <checkout>` selects the local clone used to seed the fetch (default: `<dir>/anwisa`).
`--version <sha>` accepts an unambiguous main SHA (including an older green rollback);
`--dry-run` prints the selected plans using disposable trees without changing GitHub or installs.
Run it as the operator, outside a Sortie agent session, with the installation account's
GitHub CLI authentication and git credentials. Its distinct `anwisa-update/<sha>` PRs
never request a pin-review session. A different requested version supersedes older update
PRs after its replacement is ready. Repeating a request reuses the same open PR and verifies
its generated tree before enabling auto-merge. Superseded PR branches are deleted; a branch
left by a closed or merged request is regenerated on current game main with a lease on its
observed head, so requesting that version again preserves later game changes.
GitHub waits for the game's required checks;
pin paths must be automatic under the base review policy. The command waits for required CI
and publishes the reviewer App check without a review session or a direct merge request.

Each game must have **Allow auto-merge** enabled in its GitHub repository settings.
The command checks that setting before opening or reusing its PR, including in dry-run.
If it is disabled, the game line names the setting and asks to enable it, then rerun.
All selected installs stay held and the command exits nonzero; another game's PR may
already be ready and will be reused on retry.

For installs, the command runs this release's `install-update.py --install --version <sha>
--wait --directory <dir>` concurrently for all selected directories, preserving each install's
render inputs, backups and health rollback. It waits for these local updates: each updater
holds its admission marker until running sessions finish naturally, then replaces files.
Stopping the command before replacement releases admission; run the same version again to
finish. A failed game PR setup holds the installs, reports the selected states and exits nonzero;
a failed install also exits nonzero. Updates across GitHub and the Mac are not atomic.
Rollback uses the same command with an older green SHA. The hourly pin channel is retired. The command publishes the reviewer App check
for automatic pin paths after required CI succeeds; GitHub performs the queued auto-merge.
`--ci-timeout` bounds that wait (default 3600 seconds). A timeout is a nonzero result; rerun to retry.

Only the operator starts an update: `<dir>/anwisa-update --version <sha|latest> --directory <dir>`.
`install-update.py --install` is the lower-level install adapter used by that command.
`watchdog.sh` runs `install-update.py --check` every tick. The check asks
GitHub at most once an hour (a `last-check` time in the future counts as no check) and only
writes the status line; it never renders, builds, drains, stops Sortie or moves the pin.
The target is the newest anwisa main commit after `render-inputs.json`'s `anwisa_pin`
with the shared supplier-green rule: the latest `verify-main-hourly` status on
that commit must be `success`, and the latest non-cancelled `verify-main` Actions check
(app 15368) must be completed successfully. A later guard-cancelled schedule does not
hide that successful check; queued or running full verification still holds delivery
even after an early fast-recheck success. A real cancellation's failure or missing
status, or the absence of a successful check, also holds delivery.
A newer commit that is not green yet leaves the pin as it is.

One `--install` run does the following and ends; nothing retries it or holds intake after it:

- A target that changes nothing under `scripts/anwisa/mac` moves only `anwisa/` and the
  receipt's pin; rendered files and the Sortie process stay untouched.
- A template change renders scratch checkouts at the pin and at the target with the
  install's own receipt (slots, profiles, agents, runs inputs).
- Then it checks idle: `hooks/before_run.sh` first calls `install-update.py --admit`,
  which records the admission and exits 75 (a setup hold) while `.watchdog/install-update/draining`
  names a live install run. The run writes that marker, then requires no recorded agent below
  this install's Sortie, no Sortie child process (a hook or an unrecorded agent) and no
  admission in the last two minutes. Otherwise it removes the marker and reports
  `held (session running: ...)`; an unreadable `sortie.db` reports `held (session state
  unavailable)`. The run then ends: intake stays open and the operator runs `--install`
  again once the sessions have ended. A marker left by a killed run is ignored.
- A running session is an agent below this install's Sortie, a Sortie child process, or
  an admission whose hook exited 0 less than two minutes ago. A hook that exits non-zero
  after admission (a setup hold such as exit 75 from `review-ready.py` or a profile hook,
  or a failure) starts no session: its EXIT trap calls `install-update.py --withdraw`, so
  a setup deferred on every retry never holds an update.
- There is no durable drain. Older updaters started one by themselves 20 minutes
  after a green target first waited and kept intake closed for up to four hours across
  watchdog ticks, refusing even the reviews of finished work. Its `drain` and `waiting`
  files are removed by the next run and `--admit` no longer reads them; only the pid marker
  of a live install run holds intake, for the idle check and replacement.
- Idle under the marker, it stops Sortie, backs up the replaced files, the files the
  target no longer renders, `anwisa-pin.prev`, `new-files.txt` and `retired-files.txt` into
  `backup-<date>-<sha7>`, replaces files by rename, removes the retired ones, detaches
  `anwisa/` at the target and starts Sortie through `start-sortie.sh`. The clone-only move
  happens under the marker too. Files outside both rendered sets are never touched.
- After the restart it requires a running process, a tick logged after the restart
  (within five minutes) and `install-drift.py` without differences. Otherwise it restores
  the backup (retired files included) and the old pin, starts Sortie again and skips that
  target until a newer green main appears. Intake resumes when the marker goes.
- A target that changes a Sortie patch or the README build line is built before the idle
  check and installed with the template. The old binary is retained and backed up; rollback
  restores it by rename along with the files and pin. The stopped install's `sortie.db` is
  backed up too: a new Sortie migrates it at its first start and an older one refuses the
  migrated file, so rollback puts the copy back, but only when the schema changed. If that copy
  cannot be written, the migrated database stays whole and the status line names the backup. The update
  that first installs this step runs in the previous updater: before moving an install from
  Sortie 1.27 to 1.33, copy `sortie.db` by hand while Sortie is stopped. Failed or wrong-version builds
  record the target and attempt 1 in `.watchdog/install-update/build-failed`; the next
  `--install` run retries once. A second failure holds that target until a newer
  green main appears; a successful retry clears the marker and installs as usual.
  `.watchdog/install-update/build-failed.log` is overwritten on each build failure with
  the last 200 lines of the failed `ci.py` step only (stdout and stderr together),
  dropping lines containing URLs or token/secret patterns. Output is never relayed to
  the status line; only the filtered step label is reported. The log remains after success.
  A missing build tool holds without recording a failed target, allowing a later retry.
- An install that already differs from its own template is held, not overwritten; a
  clone that is not the clean pinned checkout is held too.

`check.sh` prints the one status line from `.watchdog/install-update/status`, for example
`install update: 01dcbe9 available; not installed until the operator runs install-update.py --install`,
`install update: 01dcbe9 installed; backup backup-2026-10-25-01dcbe9`,
`install update: 01dcbe9 held (session running: #<number>)`,
`install update: 01dcbe9 build failed (build 1.27.0-mac23); held; the next install run retries once`,
`install update: 01dcbe9 build failed (build 1.27.0-mac23); held, waiting for a newer green main`,
`install update: 01dcbe9 held (build toolchain missing: python3.12)`,
`install update: rolled back: <reason>; ...`
or `install update: current at 01dcbe9`. The watchdog's check writes only `available`,
`current at` and the holds that wait for a newer green main or a clean clone; `installed`,
`held (session ...)`, build and rollback lines come from an operator's `--install` run. The controller
installs this updater by hand once; an older updater that installs it hands the start of
every later update to the operator.

Queue entry needs the owner's approval, except prerequisites and remainders of active
work created with `queue-child.py`, authorized red-main CI defects
and Anwisa interactive documents submitted by `scripts/interactive-submit.ps1`, which refuses
while anwisa accepts no automatically filed issues (ADR-014).
The latter enter implement with an existing issue-branch PR: that session adopts the PR,
writes `.sortie/scm.json`, then the unchanged independent review/merge cycle takes over.
Do not label a fresh import `stage-review`: it has no workspace SCM receipt yet.
All installs use `anwisa:`, including the
consumer red-main producer's `-QueueLabel anwisa:sortie` argument to
`scripts/daily-red-to-issue.ps1 -Kind main` (`scripts/onboard/game-main-red.steps.yml`).
anwisa's own `verify-main.yml` files nothing: anwisa accepts no automatically filed issues
(ADR-014), so its red main goes to the run log and the job summary. At rollout the controller
aligns the live labels/configs with this namespace. Repeats preserve review/stuck labels; native-blocker parks resume
on the first poll after their last blocker closes unless held for the owner, backlog or a decision.

Create `anwisa:` labels: sortie, stage-review, sortie-review, sortie-done,
sortie-stuck, decide, cross-cutting, and the unprefixed `main-red` that the
red-main intake sets and `priority_labels` ranks first. No retired two-process review or audit
labels are emitted. The controller renames existing GitHub labels and swaps live
configs/scripts in one stopped-Sortie window with no parked issues; this PR does
not migrate live installs. Clone the target into repo/ and pin the required sibling
anwisa/ clone as above. Render to scratch, build the binary, then validate:

```
<dir>/bin/sortie validate --format json <scratch>/WORKFLOW.md
```

Set the SORTIE_GH_TOKEN environment variable to any validation-only placeholder first.
Validation is offline; no real token is needed. The controller installs after merge,
creates .watchdog/, moves the rendered plist into
`~/Library/LaunchAgents/com.sortie-<name>.watchdog.plist` and loads it with launchctl.
RunAtLoad starts the watchdog; launchd needs the log folder and AbandonProcessGroup
or it kills the process the watchdog just restarted.

The cycle is implement → review in a separate session → PR watch → merge or triage
back to implement/decide. Agents write .sortie/scm.json and end; Sortie owns claims,
review dispatch and merging. session.stopped, auto_merge.merged and budget.held
comments keep stops visible. start-sortie.sh start|restart|stop refuses agent
sessions. The watchdog restarts a dead/stalled process within ten minutes, at most
once per twenty. Unload its launchd job before intentionally stopping it.
`own-process.py` starts Sortie as its own responsible process, so macOS checks privacy
permissions (TCC) against `<dir>/bin/sortie` whichever app's shell ran the start; if macOS
refuses, Sortie still starts and `sortie.log` has an `own-process:` line.
max_concurrent_agents: 0 means unlimited, never paused.

### 3.1 label rename, release A

[`label-names.json`](label-names.json) maps the nine legacy labels to their 3.1 names
(`anwisa:sortie` -> `anwisa:active`, `anwisa:sortie-review` -> `anwisa:review`,
`anwisa:sortie-done` -> `anwisa:done`, `anwisa:sortie-stuck` -> `anwisa:stuck`, the four
`probe:sortie*` -> `probe:anwisa*`, `sortie:review` -> `anwisa:review-request`). Release A
renames no live label and keeps the legacy writers. Every reader accepts both names: the
WORKFLOW query (both active names, both stuck exclusions), active and terminal states, the
other handoff name as `handoff_aliases` (mac12 binary: it reads as the handoff, also next to an
active label, and every transition removes it), `reaction-triage.sh`, `check.sh`, `check-extra.sh`, queue eligibility (renamed probe labels)
and the label dictionary's `renameTo` (its gate passes while the repository holds either name
of a pair, and still fails when it holds neither). A transition removes every configured state label, so
it clears the other name too. Scripted writers (`daily-red-to-issue.ps1`, including the
generated game red-main steps that pass `-QueueLabel anwisa:sortie`, `interactive-submit.ps1`
) write the configured name unless the repository has only its
counterpart, so a rename never makes them fail or recreate the old label. Generated consumer
workflows need no regeneration; their pins must reach a supplier commit with this release.

Prepared configuration: the receipt key `"written_labels": "anwisa"` switches every Sortie
writer (handoff, escalation, merge completion, prompts, hook) to the new names.
Receipts without it render exactly as before. Onboarding creates the state labels of the
receipt's set; it refuses, before installing, a repository that holds a pair's other name
instead, because the engine and hook would write absent labels. Set `written_labels` to the
repository's set, or finish or roll back a half-done rename, and retry.
Delivering A needs the mac12 or newer binary with the render: the updater builds a changed
binary with its template. Before part 4, for each install directory, copy its
`render-inputs.json`, add the key to the copy, run
`python3 -B anwisa/scripts/anwisa/mac/render.py --inputs <copy> --output <scratch>`, validate
`<scratch>/WORKFLOW.md` and keep the diff against the live render as the prepared change.

Assignment export, before the rename, for the `repo` of each selected receipt
(label definitions differ per repository; record absent ones):

```
gh api "repos/<repo>/labels?per_page=100" --paginate --jq '.[] | [.id, .node_id, .name, .color, .description] | @tsv' > labels.tsv
gh issue list --repo <repo> --state all --label '<legacy name>' --limit 1000 --json number,state,labels > issues-<name>.json
gh pr list --repo <repo> --state all --label '<legacy name>' --limit 1000 --json number,state,labels > prs-<name>.json
```

Part 4 renames with `gh label edit '<legacy name>' --repo <repo> --name '<new name>'`, which
keeps the label ID and every assignment, then installs the edited receipts. Compare a second
export with the first: same IDs and numbers, new names only.
Rollback restores one coherent unit: stop the engine, rename each label back in the same
receipt repository its export came from, with
`gh label edit '<new name>' --repo <repo> --name '<legacy name>'` (never without `--repo`: run
from an install or supplier checkout, gh would pick that checkout's repository), remove
`written_labels` from the receipts, re-render, compare the export again and start. Remove the key before restoring a pin older
than this release: its renderer rejects the unknown input.

After a delivery that changes the session hold, the controller installs the new binary and
matching render, restarts Sortie, and checks that an issue held at the session limit
is dispatched again. Read run_history and the dispatch log without editing the database
or raising limits. The per-tick rebuild clears the former session hold from the historical rows.

### Cancelled required suites

The watchdog runs `ci-recovery.py` every tick. For an approved, open, non-draft
PR GitHub reports as BLOCKED, it reads required checks from branch protection
and rulesets, then selects by app, context and newest suite (not finish time).
It reruns a cancelled required Actions run once only when every job explicitly
requests `self-hosted`. Unknown or hosted job labels require operator attention.
The persistent `.watchdog/ci-recovery/attempts.json` journal is written before
the request, so restarts and failed requests cannot spend another attempt.
The normal Sortie auto-merge reaction merges after GitHub becomes CLEAN.
A PR counts as approved when `reviewDecision` is `APPROVED`. A repository that
does not require reviews reports an empty `reviewDecision` even after approval;
there the latest APPROVED, CHANGES_REQUESTED or DISMISSED review on the current
head by a rendered trusted author (`trusted_authors`) must be APPROVED.

Recovery and refusal messages appear in `restarts.log`, `check.sh` and the
watchdog status issue. The status file is refreshed every tick; `restarts.log`
receives a message only when the status changes. Queued or running required
checks report waiting rather than requesting operator attention. A PR still
BLOCKED 20 minutes after its first attempt
reports `STILL BLOCKED` with its head; it never triggers another rerun.
The consumer `pr-body.yml` and `anwisa-gates.yml` deliberately have no
concurrency group: every short self-hosted event reads current API text or its
head's tree, and neither running nor pending events, nor a rerun of an older
run, can cancel the newest suite. Removing concurrency entirely also avoids GitHub's
one-pending-run replacement when cancellation is disabled. Delivery uses the
operator version update; no live install is edited here.
Rollback is a revert of this change through those same delivery paths.

### Reviewer App

`--reviewer-app-file` accepts the same five non-secret fields as `--app-file`, for a separate
App with Checks/Pull requests write and Contents/Metadata read. Both inputs are retained in
`render-inputs.json`; reviewer login and trusted authors follow that App. Every verdict needs
`-ReviewedSha`, including request-changes. The launcher uses a new scoped one-hour token per
invocation, journals issuance without credentials, and publishes the review and
`anwisa/review-required` check. Only an approve completes the check successfully. For a source
checkout, `ANWISA_REVIEWER_APP_CONFIG` can name the rendered non-secret reviewer configuration.
Without a reviewer App configuration installs that support account review keep their configured
reviewer; `usov-andrey/anwisa` and the rehearsal fail closed.
See [the owner form](../../../docs/process/reviewer-app-form.md) for registration, expected-source
protection, rehearsal and PAT retirement.

### Agent-created prerequisites and remainders

Use the rendered `queue-child.py --parent N --kind prerequisite|remainder --title TITLE
--body-file FILE` for work derived from an active issue. An install whose repository is the
supplier named by the pinned anwisa clone's `.anwisa/factory.json` (`anwisaRepo`) is refused
before any GitHub call: anwisa accepts no automatically filed issues (ADR-014), so the unmet
criteria go into the PR body's `Risks and what is left` section under `Unmet criteria for the
owner`. Children inherit its open
milestone. A missing or closed source milestone is logged for controller assignment;
never add `no-roadmap`. Pipeline-own issues use `process_milestone` in render inputs
(or `factoryLoop.currentMilestone` in the target repository's `scripts/gates.json`),
validated as open at creation. Configure the milestone number per repository; no
install borrows another repository's milestone. It creates the issue with the
configured active label and no assignees. A prerequisite blocks its source; a remainder
depends on its source by default. `--blocked-by N` overrides the remainder dependency,
and `--ready` permits independent work. A temporary stuck label prevents admission
until native relations are installed; failed requests leave it held. Rerun the same
command to recover that child by its stable marker without duplicate creation.
The normal updater delivers the helper and mac18 patch to every install
after supplier-green main; verify each receipt pin and drift result after merge.
Rollback is a supplier revert through that updater.
