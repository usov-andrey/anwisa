# Anwisa Architecture

**Status:** canonical human-readable current architecture.  
**Execution-layer decision:** [ADR-013](docs/decisions/ADR-013-sortie-execution-layer.md).
**Live work state:** GitHub Issues, PRs, checks, and milestones.  
**Decision rationale:** [`docs/decisions/`](docs/decisions/).

Anwisa is a **provider-neutral engineering harness / durable control layer**, not an AI runtime and not a generic multi-agent orchestrator.

Its purpose is to keep software-development work correct, recoverable, and transferable while Codex, Claude Code, Antigravity, or another native coding runtime performs the reasoning and execution.

Sortie on the maintainer's Mac is the execution layer, one process per repository.
Anwisa supplies its template, patches, roles and checks. Anwisa's earlier factory loop,
dispatcher, Consul claims, merge lane and periodic PM loop were removed under ADR-013;
the tag `anwisa-2.x-final` holds the last tree that contained them.

---

## 1. Core invariant

```text
AI session is disposable.
Execution runtime is replaceable.
Provider is replaceable.

Project truth is durable.
Hard safety is external to model memory.
Verified work can be reconstructed.
```

A complete loss of provider-owned session state must not destroy the project's ability to determine what is true, what is allowed, what has been verified, and what remains to do.

This does **not** require copying every fact into Anwisa. In fact, duplicating authoritative state is usually a design error.

---

## 2. System boundary

```text
                     TARGET REPOSITORY
              product/domain code and rules
                          │
                          │ consumes contracts
                          ▼
┌─────────────────────────────────────────────────────────────┐
│                         ANWISA                              │
│ generic contracts / gates / reconstruction semantics       │
│ Sortie delivery: template / patches / roles at pin          │
└──────────────────────────┬──────────────────────────────────┘
                           │
                           │ rendered installation at pin
                           ▼
┌─────────────────────────────────────────────────────────────┐
│              SORTIE ON MAC                                 │
│ queue / claims / sessions / stages / reactions / merge     │
│ Codex and Claude Code execute configured roles             │
└─────────────────────────────────────────────────────────────┘
```

Anwisa must not contain target-product semantics such as gameplay architecture, a build tool's dependency rules, or a client's domain model. Those remain in target repositories behind generic contracts where useful.

---

## 3. Four dependency classes

### A. Authoritative project state

Facts should remain in the system that already owns them.

Typical authoritative sources:

```text
Git / commits / branches
GitHub Issues / PRs / reviews
required checks / CI evidence
repository contracts and ADRs
```

Examples:

- PR state is read from GitHub, not copied into an Anwisa task database;
- head SHA is read from Git/GitHub, not trusted from agent prose;
- required check status is read from CI/GitHub;
- task WHAT/WHY/AC stays in the tracker.

**Rule:** derive authoritative facts instead of Event-Sourcing them into a second truth store.

### B. Generic hard contracts

Anwisa owns small provider-neutral contracts where multiple consumers need the same safety semantics.

Conditional contracts, frozen until a real consumer needs changes, include:

- **Module Contract** (`contracts/module-contract-v1.schema.json`) — canonical machine-readable module identity/boundaries/dependencies needed by real consumers;
- **Task Scope Contract** (`contracts/task-scope-v1.schema.json`) — what modules/resources a task is permitted to change;
- **Modular Verify** (`contracts/verify-selection-v1.schema.json`) — how a diff selects required verification from the canonical module model;
- **Evaluator Contract** (`contracts/evaluator-result-v1.schema.json`) — generic result/evidence envelope, while runtime-specific evaluators live in target repositories.

These contracts must stay minimal. They are not an AI ontology, implementation plan, scheduler, memory model, or product architecture registry.

### C. Replaceable execution

Sortie owns dispatch, workspaces, claims, session budgets, issue stages, CI/review/conflict
reactions and merge completion. Review is a fresh session in the same issue's pipeline,
with independence enforced by anwisa's reviewer identity and verdict checks. The role/agent
mapping is rendered per installation; it is not a provider-neutral promise of identical
models or an assumption that every stage uses Codex. See ADR-013 for the dated mapping.

Inside a bounded session, coding runtimes retain their native capabilities:

```text
planning / decomposition
subagents / teams
resume / re-planning
provider-internal context handoff
```

Anwisa should constrain outcomes, permissions, evidence, and hard safety — not force every runtime through the same internal topology.

### D. Optional accelerators

Examples:

```text
Entire-like provenance tools
provider-native history/resume
raw transcript search
convenience caches
optional session analytics
```

They may improve speed, forensic investigation, or cost visibility. Losing them must not break project correctness or recovery.

---

## 4. Hard safety model

Where a rule can be proven mechanically, it should not depend only on an LLM remembering prose.

Examples of suitable hard boundaries:

- branch/merge eligibility through GitHub protection and required checks;
- declared task write scope vs actual diff;
- architecture/module dependency rules;
- exclusive resource coordination where a real collision risk exists;
- evidence/result schema validation;
- fail-closed behavior when a gate cannot resolve the fact it needs.

The correct primitive is the smallest one that closes a reproduced risk.

Sortie's queue labels and local state own execution claims; one process per repository
needs no distributed lease. GitHub protection, required CI and independent review remain
hard boundaries.

---

## 5. Task model

The durable task contract stays high-level:

```text
WHAT / WHY / Acceptance Criteria
          +
permissions / scope
          +
required external evidence
```

Not:

```text
file-by-file implementation prediction
provider-specific worker instructions
full internal plan / DAG
copied live GitHub state
```

A runtime may read the whole project. Write authority is explicitly bounded where the risk justifies it.

---

## 6. Module model

Architectural ownership is a property of the project, not of an AI session.

```text
module
 ├── identity / boundary
 ├── dependencies
 ├── relevant verification semantics
 └── product-specific meaning in the target repository
```

A worker/session receives temporary permission to modify a task scope; it does not become the permanent owner of a module.

One canonical module model should serve consumers such as scope checks and modular verify. Parallel ownership registries are bugs by design.

---

## 7. Verification and evidence

Anwisa distinguishes **mechanical correctness evidence** from an agent's own report.

```text
change
  ↓
required deterministic checks
  ↓
consumer-specific evaluator when needed
  ↓
immutable refs / check results / evidence
  ↓
merge eligibility
```

A generic evaluator contract may define something like:

```text
PASS | FAIL | BLOCKED
+ evidence refs
+ target/revision identity
```

but visual/gameplay/performance semantics belong to the target repository/runtime adapter, not Anwisa core.

---

## 8. Reconstruction model

A fresh runtime should reconstruct enough current state from authoritative sources to continue useful work without an owner's retelling.

Expected recoverable facts include:

- open outcomes/issues;
- current PR/head/check/review state;
- Sortie's issue stage and workspace progress for unfinished execution;
- current architecture/scope contracts relevant to the task;
- durable decisions and evidence relevant to the task;
- the next externally observable blocked/action state.

Raw transcripts are optional forensic material, not required project state.

### Module Memory is conditional

Do **not** assume every module needs a generated memory pack.

First test:

```text
fresh runtime
+ code/tests/contracts/issues/PRs/ADRs/Git
        ↓
can it continue correctly?
   ├── yes → no memory layer
   └── no  → identify exact reusable knowledge gap
             and add the smallest bounded fix
```

This remains a conditional capability, not a 3.0 prerequisite.

---

## 9. Telemetry model

Custom telemetry is also conditional.

Derive facts already owned by GitHub/Git/CI. Store only genuinely non-derivable facts when a current consumer needs them, for example:

- manual intervention + reason;
- normalized failure class not represented elsewhere;
- provider/runtime/version provenance for an experiment;
- token/cost data where no authoritative source already retains it;
- retry/re-plan reason needed for improvement analysis.

Sortie's `sortie.db` run history is the source for execution usage and outcomes;
`scripts/anwisa/mac/runs-report.py` derives reports from it. Additional metrics
and `GOALS.md` work belong to 4.0.

---

## 10. Pipeline health

Known pipeline state should be detected deterministically before invoking a reasoning session.

```text
GitHub / CI / runner / claim facts
             ↓
deterministic health snapshot
             ↓
stable anomaly conditions
             ↓
optional reasoning only for residual diagnosis/trade-offs
```

Sortie's watchdog and reaction hooks handle current pipeline health. A periodic LLM PM
loop is not part of the current execution layer; additional diagnosis needs an observed gap.

---

## 11. What is intentionally NOT architecture by default

Anwisa does not build these merely for completeness:

- generic scheduler/DAG engine;
- agent fleet manager;
- provider abstraction SDK for identical internal topology;
- control panel/chat UI/model router;
- second task/workflow database;
- mirror Event Sourcing of GitHub lifecycle;
- generic Now-queue/refill engine before a demonstrated prioritization failure;
- mandatory Module Memory;
- full transcript RAG/session-history database;
- automatic workflow/skill-mining platform before repeated measured burden;
- target-product architecture rules.

Any of these may become valid later only from a reproduced material gap and a smallest-fix analysis.

---

## 12. Replaceability: native first, custom only for an observed gap

Anwisa is intentionally replaceable by improving models and platforms.  For generic
execution, coordination, history, telemetry, and delivery capabilities, first use a
native provider or platform feature; then consider a relevant off-the-shelf or OSS
option.  Add custom infrastructure only when a current consumer has an observed,
reproduced residual gap that neither option closes safely.

Before adding a custom generic primitive, record a compact decision in the issue, PR,
or ADR that answers:

```text
Observed/reproduced gap:
Native/provider alternative checked:
Off-the-shelf or OSS alternative checked:
Why the residual gap still needs custom code:
Smallest implementation and current consumer:
Deletion trigger (including the native capability that would replace it):
```

No reproduced gap means no implementation task.  A custom primitive must be removable
as one bounded unit: do not turn it into a second source of truth or a dependency that
must survive merely because it was once useful.

### Lightweight capability audit

On a material provider/platform capability change, and at least once per planning
cycle, inspect the generic capabilities Anwisa currently owns against Codex, Claude
Code, Antigravity, GitHub, and relevant OSS.  This is a short decision pass, not an
audit service, registry, or heavyweight PR template.  For each candidate, record:

```text
capability | alternatives checked | observed remaining gap | ADOPT / KEEP / SHRINK / DELETE
durable-state location | fallback/provider-loss result | deletion or follow-up action
```

`ADOPT` means use the native or off-the-shelf capability and remove the redundant
Anwisa layer.  `DELETE` removes obsolete operational code, its required operational
documentation, and mandatory-reading links together.  Keep historical rationale in an
ADR, issue, or explicitly historical document; it must not remain required reading.
`SHRINK` retains only a current consumer's residual capability. `KEEP` needs evidence that a safety or recovery gap remains and must name the next
re-check/deletion trigger.

The audit also checks the cost of its own decisions.  Mandatory-reading additions must
be measured by `scripts/context-size.ps1`; reduced mandatory context is a positive
result, while historical provenance remains discoverable on demand.

### Recorded audits

[ADR-013](docs/decisions/ADR-013-sortie-execution-layer.md) applies this section to every
mechanism group in the 3.0 inventory. It records reasons, alternatives,
removal conditions and re-check triggers; this document does not duplicate that table.

The first recorded application is the former scheduled merge pipeline.  The audit
adopted GitHub native auto-merge after a day with both sweeps disabled and 47 PRs merged
server-side.  The observed custom gap was therefore gone, so the follow-up deleted the
merge and witness sweep scripts, their tests, scheduled tasks, operational documents, and
lock/heartbeat artifacts.  The detailed evidence and rollback provenance remain in
[`docs/process/native-auto-merge.md`](docs/process/native-auto-merge.md), explicitly as
history. Today Sortie's `auto_merge` reaction owns merging after required CI and review;
workers publish their PR and hand off to the review stage. Verification and branch-protection safeguards
were retained because native auto-merge does not replace those correctness boundaries.

This preserves the native-first principle while replacing obsolete custom execution code.

---

## 13. Cross-provider proof

The historical v2 portability experiment remains a useful design test, not the current
release sequence (see [ROADMAP.md](ROADMAP.md)):

```text
Provider A starts real work
        ↓
A produces partial durable project state
        ↓
A becomes completely unavailable
(no transcript/resume/checkpoint/team metadata)
        ↓
fresh Provider B reconstructs from authoritative state
        ↓
B continues to a verified outcome
```

Success targets:

```text
owner retelling = 0
lost critical state = 0
provider-specific durable dependency = 0
```

Different providers may use different internal plans and agent topologies.

---

## 14. Relationship to target repositories

Anwisa supplies checks and shared pipeline mechanics at `anwisa@pin`; the target supplies
domain-specific implementation and policy. A game carries `.anwisa/factory.json`, game
commands invoking gates by contract, and generated files. A consumer's host-side files
reach its install as a profile directory (`render.py --profile-dir`): a manifest of files and
the generic hook points they attach to, not hand-maintained overlays. The game kit owns its external profile.
The operator version update described in [ADR-007](docs/decisions/ADR-007-zero-copy-gate-execution.md)
delivers the generated tree after supplier and consumer required CI; [ADR-012](docs/decisions/ADR-012-library-code-delivery-to-game-repos.md)
continues to govern shared library checkouts. Kit keeps its own delivery mechanism.

Historical contract examples with a consumer (not a current execution sequence):

```text
Anwisa Module Contract
        ↓
a consumer adapts existing game architecture representation
        │
        ├── a consumer task scope / architecture-change enforcement
        └── a consumer dependency extraction hardening

Anwisa Evaluator Contract
        ↓
a consumer runtime-specific evaluator pilots
```

If another target is Java/Maven or a corporate Git/Jira environment, it should implement its own consumer semantics without forcing domain or provider concepts into Anwisa core.

---

## 15. Documentation ownership

```text
README.md       = short project entrypoint / principles
ARCHITECTURE.md = current human-readable architecture
ROADMAP.md      = durable sequencing / what is conditional
GitHub Issues   = live task state / detailed AC / current evidence
ADRs            = why durable decisions were made
roles/protocol  = execution contracts read at point of use
```

Do not maintain the same fact in several mandatory documents.

Historical `docs/factory.md` and `docs/roadmap.md` paths remain only as compatibility pointers while old references are removed; they are not parallel architecture/roadmap sources.
