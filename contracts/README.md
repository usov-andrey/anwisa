# Anwisa generic contracts

Model dispatcher session references below are historical. Sortie on the owner's Mac
selects tasks and launches sessions, one process per repository (`scripts/anwisa/mac/README.md`).
The older loop and its agent launcher were deleted (tag `anwisa-2.x-final` keeps them).

Small, provider- and product-neutral machine-readable contracts that multiple consumers
need the same safety semantics for (`ARCHITECTURE.md`, dependency class B). A contract here
is not a plan, not a scheduler, not a second tracker, and it never encodes any specific
target's domain vocabulary.

| File | Status |
|---|---|
| [`evaluator-result-v1.schema.json`](evaluator-result-v1.schema.json) | accepted |
| [`module-contract-v1.schema.json`](module-contract-v1.schema.json) | proposed |
| [`verify-selection-v1.schema.json`](verify-selection-v1.schema.json) | proposed |
| [`task-scope-v1.schema.json`](task-scope-v1.schema.json) | proposed |
| [`factory-config-v2.schema.json`](factory-config-v2.schema.json) | accepted — see `docs/factory-config-v2.md` |

## Evaluator Result v1

Generic outcome envelope for a consumer's own probe/evaluator:

```text
task / acceptance context
        ↓
consumer probe / capture
        ↓
evidence bundle
        ↓
consumer evaluator/judge
        ↓
PASS | FAIL | BLOCKED
        + stable reason codes
        + evidence refs
        + bounded retry hint
```

Anwisa does not implement the probe or the judge - only the shape of the result they hand
back, so that a modular-verify consumer, a task-scope consumer, and a
target-repo pilot do not each invent an incompatible result format.

Validate a candidate result against the schema (PowerShell 7+, `Test-Json` is built in, no
extra dependency):

```powershell
Test-Json -Json (Get-Content -Raw contracts/fixtures/evaluator-result/deterministic-pass.json) `
  -SchemaFile contracts/evaluator-result-v1.schema.json
```

`scripts/tests/evaluator-result-contract.tests.ps1` runs this over every fixture under
`contracts/fixtures/evaluator-result/` as part of the normal `scripts/tests` infra-tests
stage (AC-9).

**Not yet real-consumer-proven (AC-10):** these fixtures are synthetic, mirroring the shape
the target-repo pilots are expected to produce. AC-10 closes once one of those pilots actually
emits and validates a real result against this schema - that is target-repo work, out of
this repository's own scope (`ARCHITECTURE.md` system boundary), tracked in the target
repository, not here.

## Module Contract v1

Minimal provider-neutral model of a repository's modules: multi-path ownership, coverage
roots, a declarative dependency allow-list, and public/internal/shared surfaces - a safety/
verification primitive, not an agent handbook or module-memory container (the proposal's
"Anti-overdesign" section). One module can own several path/resource patterns; a `roots`
entry declares where every resource must resolve to exactly one owning module.

```text
schema: module-contract-v1
roots: [ ... coverage-root globs ... ]
modules:
  <id>:
    paths: [ ... one or more owned glob patterns ... ]
    dependencies: [ ... other module ids ... ]
    public / internal: [ ... policy-only surface globs ... ]
shared: [ ... explicitly shared resource globs, never silently owned ... ]
```

Validate a candidate contract's structural shape (PowerShell 7+, `Test-Json` built in):

```powershell
Test-Json -Json (Get-Content -Raw contracts/fixtures/module-contract/valid.json) `
  -SchemaFile contracts/module-contract-v1.schema.json
```

Structural schema validation alone cannot prove exact-one ownership resolution (AC-3) or
dependency-reference validity (AC-4) - those are cross-field facts a JSON Schema cannot
express against its own sibling keys. `scripts/tests/module-contract-contract.tests.ps1`
proves both with a small deterministic resolver, over a fixture set that includes one
UNOWNED case, one AMBIGUOUS case, and one invalid-dependency-reference case (AC-6/AC-9).

**Not a consumer yet (AC-7/AC-8 not closed here):** modular verify and task scope (the
contracts below) do not yet read this contract to select verification or enforce scope, and
module memory (v1.9) does not yet address a module id from it - that consumer wiring is
each of those features' own scope, not this reference implementation's.

## Verify Selection v1

Minimal provider-neutral coverage-evidence envelope for one modular-verify selection decision
over one diff: given a set of changed resources, module-contract-v1's own ownership and
dependency data resolve a deterministic impact/dependency closure, and that closure decides
which consumer-defined checks/evaluators were required (`selected_checks`) versus provably safe
to omit (`skipped_checks`) - a safety/coverage record, not a build system or scheduler (the
proposal's "Do not change" section). References module ids from Module Contract v1 - no second
module registry.

```text
Module Contract v1
        ↓
changed resources
        ↓
impact/dependency closure
        ↓
required checks/evaluators

schema: verify-selection-v1
mode: narrowed | full
impacted_modules: [ ... module ids in the closure ... ]
selected_checks: [ { check, modules, reason }, ... ]
skipped_checks: [ { check, reason: SAFE_NO_IMPACT, evidence }, ... ]
fallback_reason: null | UNOWNED_PATH | AMBIGUOUS_OWNERSHIP | SHARED_RESOURCE_CHANGED | NO_MODULE_CONTRACT
```

Validate a candidate selection envelope's structural shape (PowerShell 7+, `Test-Json` built
in):

```powershell
Test-Json -Json (Get-Content -Raw contracts/fixtures/verify-selection/valid-narrowed.json) `
  -SchemaFile contracts/verify-selection-v1.schema.json
```

Structural schema validation alone cannot prove the deterministic selection question the
proposal names - "for this diff, is the required verification set correct, and is every
omission provably safe" (AC-2/AC-3) - or the `mode`/`skipped_checks`/`fallback_reason`
cross-field invariant (a fail-closed `full` run must omit nothing and must state why).
`scripts/tests/verify-selection-contract.tests.ps1` proves both: a small deterministic
resolver computes the dependency/impact closure and the selected/skipped split directly from
a module-contract-v1 instance and a consumer's own check registry, over a fixture set that
includes a single-module narrowed case, a dependency-closure case, and one fail-closed case
each for UNOWNED, AMBIGUOUS, and SHARED (AC-3/AC-6).

**Full merge-eligibility run stays required (AC-4):** this envelope records a fast-loop
selection decision. It never substitutes for the full, always-required verification run
before merge - a `narrowed` verdict here is not a merge-equivalent PASS on its own, and
nothing in this contract or its resolver changes what `verify.ps1`/`verify` in Actions
require.

**Not a consumer yet (AC-8/AC-9/AC-10 not closed here):** no gate in this repository wires
`scripts/verify.ps1` or `scripts/gates.json` into this selection resolver yet, no real
before/after timing has been measured (AC-8), and no target repository has emitted a real
selection envelope against a live diff (AC-10) - that consumer wiring and measurement is
target-repo/future-gate work, out of this reference implementation's own scope, the same
boundary Module Contract v1 (AC-7/AC-8) and Task Scope Contract v1 (AC-9/AC-12) already draw
for their own not-yet-closed ACs.

## Task Scope Contract v1

Minimal provider-neutral write-boundary declaration for one task: which module-contract-v1
 module ids the task may write inside, plus optional narrowing/widening `write`
patterns, an explicit `shared` declaration, and an `architecture_change` acknowledgement flag
- a safety capability, not an execution plan, file-open list, or second tracker (the proposal's
"scope != execution plan" section). References module ids from Module Contract v1 - no second
module registry.

```text
schema: task-scope-v1
primary_module: <module id, must also be a member of modules>
modules: [ ... module ids this task may write inside ... ]
write: [ ... optional narrowing/widening resource glob patterns ... ]
shared: [ ... explicitly declared shared resources this task may touch ... ]
architecture_change: <true|false, default false>
```

Validate a candidate task-scope instance's structural shape (PowerShell 7+, `Test-Json`
built in):

```powershell
Test-Json -Json (Get-Content -Raw contracts/fixtures/task-scope/valid.json) `
  -SchemaFile contracts/task-scope-v1.schema.json
```

Structural schema validation alone cannot prove that the changed resources fall within
the declared write/shared capability or that
`primary_module` is itself a member of `modules`. `scripts/tests/task-scope-contract.tests.ps1`
proves both with a small deterministic resolver (reusing module-contract-v1's own ownership
resolution read-only, never a second ownership model), over a fixture set that includes a
red/green canary (AC-4), a cross-module case with an undeclared-expansion negative (AC-5), a
shared-surface case with an undeclared-shared negative (AC-6), and an architecture-change
acknowledgement case (AC-8).

**Authoritative home (AC-2):** this repository stores only the schema, fixtures, and the
diff-compliance check - never a per-task instance. A task's own scope instance lives in that
task's own authoritative tracker record (e.g. a fenced `task-scope-v1` code block inside the
owning GitHub Issue body); a dispatcher/worker brief is never a second copy of it.

**Integration status (AC-7/AC-9/AC-12):** the fixture suite exercises the diff-compliance
check. Running it as a required check on pull requests and adopting it end to end are
future integration work.
