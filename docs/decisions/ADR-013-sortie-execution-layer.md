# ADR-013. Sortie is anwisa's execution layer

**Status:** accepted (owner-approved direction)
**Decision owner:** owner; mechanism disposition recorded by the implementer under ADR-009
**Scope:** anwisa 3.0; absorbs the earlier ARCHITECTURE §12 inventory record

## Context

Anwisa 2.x ran its own execution loop: dispatch, launch, claims and distributed coordination,
PR routing, periodic watchers and metrics. An existing Sortie installation already supplies
polling, sessions, stages, reactions and merge completion, so the custom loop duplicates it. The
3.0 transition plan replaces the loop with Sortie; this ADR records that decision and the
disposition of every loop mechanism. The inventory below is a disposition of the 2.x loop, not a
claim that the listed code has already been removed.

## Decision and current execution

**ADOPT Sortie; retire anwisa's custom execution loop.** One Sortie process per repository
on the owner's Mac owns polling, dispatch, workspace/claim state, session budgets and
timeouts, issue stages, CI/review/conflict reactions, and merge completion. Anwisa owns
Sortie delivery (upstream pin, patches, template, hooks), role contracts, checks/CI,
independent reviewer credentials/verdicts, consumer integration, runners and shared libraries.
Git/GitHub/CI remain authoritative for project, PR, check and review facts; Sortie's local
database owns execution history, not a second project backlog.

The native-only alternative leaves repository dispatch, reactions and stage continuity
unconnected. The retained factory loop duplicates those capabilities. The existing Sortie
installation supplies them; no new scheduler, claim service or workflow database is needed.
Review is a fresh session in the same issue's pipeline. Sortie starts the stage; anwisa's
separate reviewer account and verdict checks establish independence. Workers publish;
Sortie handles merge after required CI and review, never the worker approving itself.

### Agent assignments are render inputs

[`agents.json`](../../scripts/anwisa/mac/agents.json) supplies template defaults;
[`render.py`](../../scripts/anwisa/mac/render.py) accepts installation-specific agents
and records them in the generated `render-inputs.json`. The template defaults are:

| Source | Implement | Review / pin review | Decide | Audit |
|---|---|---|---|---|
| Template defaults in `scripts/anwisa/mac/agents.json` | Claude Code | Codex | Codex | Codex (disabled) |

Overrides are render inputs, not repository policy. Template tests use made-up
profiles; a real install's assignments do not belong in this document.

Roles and shared scripts come from a clean detached installation clone at `anwisa_pin`;
`before_run` validates it against render inputs. Installations render from
[`scripts/anwisa/mac`](../../scripts/anwisa/mac/README.md). Games retain their manifest,
game commands and generated files. Checks and common pipeline installation
mechanics live in anwisa. [ADR-007 §3](ADR-007-zero-copy-gate-execution.md) supplies the watchdog
pin channel and generated-tree delivery, gated by supplier and consumer required CI;
[ADR-012](ADR-012-library-code-delivery-to-game-repos.md) supplies library checkouts at pin.
Kit remains on its own mechanism.

## Mechanism disposition — plan §2.1

ADOPT uses an existing native/platform or ready-made capability. KEEP retains a demonstrated
consumer; SHRINK keeps only the residual capability; DELETE retires redundant code and tests.
Mixed rows name the retained exception. Every removal below is a follow-up subject to the
rollout boundary after the tables; this ADR changes no checks, workflows or executable code.

| # / group and baseline mechanisms | Verdict and alternative / residual reason | Removal or re-check condition |
|---|---|---|
| 1. Loop/launch: factory-loop, factory-mac/scheduler/pulse/incident/turn-table, agent-run/lock, launch-guard, pass-kick/watch, cloud route, brief-render, bootstrap, auth/limit, model-currency, window-observer, spike | ADOPT Sortie; DELETE custom dispatch/launch. Sortie supplies polling, sessions, stages, budgets and timeouts. | D1 deleted the old loop and launcher (recovery tag `anwisa-2.x-final`); re-check if Sortie loses a required launch capability. |
| 2. Claims/coordination: task-claim, dead/stalled claims, capacity, dispatcher lease/identity, Consul/VPS service, orphan sweep, open-pr-file-owners | ADOPT Sortie queue labels/local state; DELETE distributed coordination. One process per repository removes the distributed lease consumer. KEEP claim-holder parsing while gh-reviewer consumes it. | D2 deleted the claim/coordination code, VPS Consul and the webhook receiver (recovery tag `anwisa-2.x-final`); remove the parser only after reviewer independence stops reading it. |
| 3. PR routing: next-action, nudge, merge-lane/status, arm-merge, merge-executor, review-required routing, overlap, loop expedite, weekly-batch-review | ADOPT Sortie reactions, reaction-triage, auto_merge/merge_completion and decide; DELETE loop routing. KEEP CI expedite runner selection and independent-review enforcement until explicitly replaced. | D3 deleted the old PR routing (recovery tag `anwisa-2.x-final`). At the time branch protection plus CODEOWNERS kept the review boundary; the current boundary is the reviewer App's head-bound check in `docs/process/review-policy.md`. |
| 4. Publication: run-outcome, worker-publish, task-verdict, pr-body-gates, deny-pr-body-gates | SHRINK to direct git/gh publication plus pr-body-check locally and CI; DELETE old publisher/hook. Sortie watches the PR; CI owns the hard body boundary. | The old publisher (run-outcome, worker-publish, task-verdict) was deleted (see tag `anwisa-2.x-final`); retain body validation until another required check covers the same contract. |
| 5. PM/judge/watchers: triage-route, judgment-route/task-check, next-tasks, task-card-pass, wait-check/task-wait, blocked/needs-owner/defect watchers, digest/tick/heartbeat, pipeline-health | ADOPT Sortie dispatch/decide/native blocked-by; DELETE periodic passes. SHRINK: KEEP triage-packet/apply, pm-route, issue-intake/search dormant for 4.0, and daily-red-to-issue/non-code-findings-to-issue for CI. | D4 removes loop consumers; review dormant helpers when a real 4.0 PM feature is admitted; remove helpers with no remaining consumer. | (Historical: tag anwisa-2.x-final.)
| 6. Metrics: shift-velocity, task-metrics, effect-verdict, digest-tokens, token/model regression, tick stats, harness revision summary | ADOPT reports from Sortie run history; DELETE dispatcher/journal metrics. KEEP ci-load-report, verify-profile/frequency-audit as manual CI diagnostics. | D4 removes tick metrics; disable unread scheduled issue creation. Re-check retained diagnostics when no operator consumes them; metric redesign is 4.0. | (Historical: tag anwisa-2.x-final.)
| 7. Gates: gates.json, pr-gates, verify stages, hooks, pester-only watchers | SHRINK to called CI/safety checks; KEEP gate-removal-notice so retirement stays visible. DELETE callerless watchers; retire pr-overlap-gate/review-scope-closure-check under the planned gate process. Sortie conflict reactions replace overlap routing. | The planned gate process determines required composition using observed catches; removal PRs inventory callers and record required-check/protection changes. |
| 8. Verify/tests: verify/staged, test-changed, run-tests, layers, main race/fast recheck, timeout trace, verify workflows | KEEP quality/evidence boundary: Sortie requires green CI, it does not test the product. SHRINK worker-session detection for Sortie; DELETE Windows daily execution. | Remove Windows scheduling when Mac-only execution is confirmed; retain portability checks. Re-check on a proven equivalent CI replacement. |
| 9. Reviewer: gh-reviewer, review-verdict, token access, self-approval notice, gh-comment | KEEP independent account/stamped verdicts; SHRINK independence proof to distinct Sortie sessions/accounts. Stages alone do not establish identity. DELETE Windows token monitor. | Remove claim-body dependency in a follow-up; delete gh-comment only if groups 1–5 leave no callers. Replace verdict machinery only with equivalent enforced independence. |
| 10. Hooks: Claude deny/stop/handoff hooks, Codex adapter | SHRINK to useful native interactive/session guards; CI/protection remain the hard boundary. Keep deny-main-checkout-writes, deny-huge-read, deny-ci-wait and stop-guard per revised appendix D.2; retire body/enter-worktree duplication. | Test Codex app-server hook execution before retaining its adapter/check; remove if unused. Re-check hooks against actual assigned runtimes rather than the old Codex-only assumption. | (Historical: tag anwisa-2.x-final.)
| 11. Consumers: onboard/offboard, config/dryrun, checkout, mirror sync, labels, protection/hosted-runner audit, App/webhook stubs | KEEP and SHRINK to manifest/pin delivery, Sortie labels, reviewer access, CODEOWNERS and protected main/minimal token rights. DELETE unused App/webhook scaffolding; existing GitHub integration supplies execution. | Update v1 configs to v2 as adopted; delete scaffolding with no deployed consumer. Re-check adapters when manifest/delivery changes. |
| 12. VPS/CI hosts: vps scripts, host manifests/diagnostics, runner-idle | KEEP runners: Sortie does not host CI. SHRINK away Consul/webhook service parts. | Remove service parts with D2 after verifying runner operations; replace host management only with equivalent coverage of actual consumers. |
| 13. Public mirror: mirror export, publish-scan, publish configuration | KEEP publication/privacy scanning; no Sortie equivalent, and install paths/account names need filtering. | Re-checked by [ADR-014](ADR-014-how-anwisa-opens.md): the mirror export and `publish/` were deleted (see tag `anwisa-2.x-final`); `publish-scan` stays as the public-tree gate. |
| 14. Owner communication: notify-owner, owner-action, sync-daily-audit-prompt, factory-desk | ADOPT Sortie notifications/state tasks; DELETE duplicate notifier/actions. KEEP daily audit prompt; defer factory-desk to 4.0. | Remove duplicates after notification proof; re-check desk on 4.0 admission and audit sync when its daily consumer stops. | (Historical: tag anwisa-2.x-final.)
| 15. Sortie: mac template, hooks, prompts, watchdog, ci.py | ADOPT Sortie as the 3.0 core; KEEP needed delivery patches/adapters. Template CI replaces the removed server spike. | Re-check upstream on updates; reconsider fork strategy above five patches or on patch failure. Remove patches when upstream supplies the capability; replace Sortie only with equivalent stage/reaction/recovery proof. |
| 16. Shared libraries: gh/list, git helpers, yaml-lite, platform, working-tree-root, pr-files, process-tree | KEEP: games and CI consume these through anwisa@pin; native execution does not supply their script contracts. | Remove helpers when callers disappear or an adopted library replaces them at compatible pins. |
| 17. Maintenance: prune-worktrees, origin-branch-cleanup, context-size | ADOPT Sortie workspace/branch cleanup; DELETE duplicate cleaners. KEEP context-size: Sortie does not enforce reading budgets. | The duplicate cleaners were deleted (see tag `anwisa-2.x-final`); re-check context-size when equivalent enforced budgeting exists. |

## Supporting surfaces — plan §2.2

| Surface | Verdict and reason | Removal or re-check condition |
|---|---|---|
| worker/reviewer/pm roles | SHRINK to Sortie contracts, direct publication, scm/status handoff and independent review; PM stays triage until 4.0. | C1 owns edits after pinned delivery; this PR leaves roles unchanged. |
| docs/process | SHRINK: DELETE loop/claim/judge/digest/cloud procedures; KEEP checks, CI hosts, context/review budgets, urgency. | D4 inventories links/callers and measures context before/after; history stays in git/tag. |
| ADR-006…012 | KEEP durable rationale; this ADR replaces a separate §12 inventory record. | Revoke/supersede by an appended section in the ADR ([decision log rules](README.md)); numbers are never reused. |
| ARCHITECTURE, ROADMAP, README, AGENTS, GOALS | SHRINK stale execution narrative; KEEP decision detail here and sequencing in ROADMAP. | Entry docs follow now; GOALS metrics are 4.0. English parser-facing policy waits until the parsers accept both languages. |
| contracts | KEEP frozen module/task-scope/evaluator/verify-selection contracts. | Revisit for demonstrated consumer requirements only. |
| verify/main/daily, pr-gates, vps-runner-register workflows | KEEP CI/host registration; Sortie consumes their results. | Remove only with equivalent consumer/check coverage. |
| expedite workflow | SHRINK to CI runner selection, removing loop promotion. | Re-check when reserved capacity is no longer consumed. |
| overlap-refresh, review-required-republish, spike-claude-session, weekly-batch-review workflows | DELETE duplicate routing/spikes; Sortie reactions/stages replace them. | D3 deleted overlap-refresh, review-required-republish and weekly-batch-review; the server Sortie spike was removed; spike-claude-session was deleted (see tag `anwisa-2.x-final`). |
| verify-profile/frequency weekly schedules | SHRINK to manual diagnostics; scheduled tasks have no reader. | Remove schedules in retirement work; retain commands while consumed. |
| worker/dev-process/audit-token-usage/factory-desk skills | DELETE worker loop; SHRINK dev-process; ADOPT Sortie usage reports; defer desk to 4.0. | Role/skill follow-ups remove stale requirements together; desk reviewed for a real 4.0 consumer. |
| Game connections (ADR-007/012) | KEEP manifest/pin integration and generated delivery; no hand-maintained pipeline overlay. | Re-check on manifest/delivery changes; migrate remaining v1 configs. |
| Kit | KEEP separate game-code delivery, outside this transition. | Revisit only through a decision owned by the consuming projects. |
| Game host tools | MOVE to the game kit. | Attach the kit’s external profile to the generic hooks. See [ADR-010](ADR-010-studio-concurrency-narrow-serialization.md). |

## Rollout, recovery and review

This record satisfies ARCHITECTURE §12 for the inventory and absorbs the earlier inventory record; it does not
promise its obsolete 2.0 mechanism choices or create another audit ledger. Re-check date:
the next 3.0 planning/release review, and sooner on material upstream/provider change.
Each KEEP/SHRINK row also has a consumer or capability trigger above.

Roles change in plan C1. Loop deletion belongs to D1–D4, only after a day on the new scheme
and the `anwisa-2.x-final` recovery tag. A deletion PR inventories callers, tests, workflows,
links and required checks; no gate or executable is removed by this documentation change.
Rollback code comes from the tag; unfinished tasks reconstruct from GitHub/Git/CI plus
Sortie workspace progress and execution state. The release still needs the generated
installation, continuous-pipeline and E2 recovery proofs in [ROADMAP](../../ROADMAP.md).

Language target: English in issues, PRs, comments and reports; Russian only in owner
chat. Existing parser-required markers remain until the parsers accept both languages.
For example, `rule-answer-check.ps1` still required a Russian deterministic-check marker when
this ADR was written. This ADR changes no parsers and leaves that work open.
