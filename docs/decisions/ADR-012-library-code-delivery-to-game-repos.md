# ADR-012. Library code reaches game repositories by an `anwisa@pin` checkout, locally and in CI; no copies, no sync with a lock

**Status:** accepted (executor, ADR-009)
**Decision owner:** executor (ADR-009: a reversible engineering fork); the owner set the direction to settle the delivery method first
**Basis:** building on ADR-007 (CI gates run from `anwisa@pin`)

---

## Context

Factory library code had been copied into consuming repositories. Moving it to one copy in anwisa starts with a decision on delivery and an inventory. The choice among the three methods below is the executor's (ADR-009).

ADR-007 delivers **gates**: CI in a game repository checks out `anwisa@pin` and runs the gate scripts against the game. It does not deliver the **library** that the game's own local tests and gates call, such as the test runner and its harness, incremental selection, platform and changed-files helpers, and the git-hook installer. Gates and that library have the same need: one upstream version that every consumer reads. A library copied into each game drifts instead: each copy takes its own fixes and renames, nothing carries a fix from anwisa or from one copy to the others, so the same defect has to be found and fixed again in every copy. Copy plus lock is the other usual answer to this shape of problem, for example for engine code shared between games.

## Options

1. **Checkout `anwisa@pin`, locally and in CI** (continuation of ADR-007).
2. **Sync with a lock file**: copy files into the game, record the source sha, a check fails when the copy drifts.
3. **Copies with an expiry**: a copy carries provenance and a delete-by date.

## Decision

Option 1. A game repository holds no copy of anwisa library code. `.anwisa/factory.json` `pin` is the one version. A script in anwisa (written in the a consumer connection task) materialises `anwisa@pin` into an ignored directory (`.anwisa/checkout/`, a read-only clone cache keyed by the pin) for local runs; the CI step is the same checkout ADR-007 already uses. Game scripts reach the library as `$AnwisaRoot/scripts/lib/...`. What stays in the game is an **adapter**: the game's paths, tier lists and product gates, calling the checked-out core.

A fix to the core reaches a game at that game's next pin update (ADR-007 Decision item 3); until then the game keeps running the gates of its older pin.

### Why this, and not the others

- **Not a sync with a lock (2).** A lock detects drift but keeps the copy. The defect being fixed is the same logic edited in two places; a lock turns that into a red check on the game side instead of removing the second place. It also needs a tool to push a fix up and a second to pull it down. It fits code that has no single upstream and is shared between games; anwisa library code has one, so a checkout is cheaper. Such shared game code keeps its own mechanism and is out of scope here.
- **Not copies with an expiry (3).** An expiry is right for a stopgap whose removal is already planned. The harness copies are permanent working code; an expiry would be renewed every time, and a renewed expiry is a silent copy.
- **Cost of the choice.** Local tests depend on a network checkout and on the read PAT (`ANWISA_READ_PAT`) that ADR-007 already requires; an offline run needs the cache to exist. A game cannot patch the core locally; it opens a PR in anwisa. That is the intent: a game that patches a core helper locally recreates the fork this ADR removes.
- **Half-shared files** (core plus game adapter, e.g. `run-tests.ps1`): moved by displacement at the next touch, not as a wave (`docs/process/gate-canon.md`, Rule 2).

## Consequences

- The private archive holds the inventory of live copies and their dispositions. Each move is an intake task fingerprinted `copy:<repo>:<path>`: one PR in anwisa plus deletion of the game's copy.
- A project uses the shared pin once its `.anwisa/factory.json` carries a `pin`, it holds the read PAT, and its local runs call `scripts/anwisa-checkout.ps1` (cache `.anwisa/checkout/<pin12>/`, see `scripts/onboard.md`). Connecting a project that lacks these is a separate task and the precondition for moving any of its copies.
- If a game must run with no network at all, this ADR is revisited; the checkout assumes runners with network access and the PAT.
