# Factory Architecture — Compatibility Entry

**Status:** compatibility path — canon is [`../ARCHITECTURE.md`](../ARCHITECTURE.md) (system
model) and [`../ROADMAP.md`](../ROADMAP.md) (sequencing). This file used to be the canonical
architecture; after the 2026-08-29 re-scope most of it went stale.
Retained only so old role/ADR/history links resolve. **Do not add new architecture here.**

---

## Version chain (short)

```text
NOW: split / stabilize + restore hard context budget
v1.7 Native Autonomy: benchmark, thin semantic contracts
v1.8 Verification & Architecture Contracts: Module Contract, Task Scope,
     Modular Verify, generic Evaluator Contract when consumed
v1.9 Conditional Learning/Memory/Telemetry: grouping only, telemetry only for
     non-derivable facts, memory only after fresh-session knowledge gap,
     the rest only after measured repeated burden
v2.0 Durable Multi-Runtime Factory: forced provider-withdrawal / fresh reconstruction proof
```

Not a mandatory ladder — the benchmark and real evidence decide which layers are needed.
Queue/refill, Module Memory, telemetry, learning/skill extraction
 may close `not needed` if native/platform capabilities already solve it.

`../ARCHITECTURE.md`'s model, short: Git/GitHub/CI state → minimal generic Anwisa contracts +
hard safety → replaceable native runtime → target repository implementation. Historical
detail: Git history and the originating Issues/ADRs.
