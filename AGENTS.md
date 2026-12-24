# Anwisa

[Sortie executes tasks](docs/decisions/ADR-013-sortie-execution-layer.md).

## Required Reading Order

Read one role: [worker](docs/roles/worker.md), [reviewer](docs/roles/reviewer.md), or [pm](docs/roles/pm.md).

## Scope

Anwisa, its tests, fixtures, docs and issues name no consumer repository or real install, take no data from one, and prove nothing on one; tests use made-up inputs. Anwisa must not know where it is used: a rule or test tied to one install does not hold for the next.

## Queue

Use [sortie-task](.github/ISSUE_TEMPLATE/sortie-task.md).

## Language

English in everything the repository holds; Russian is allowed only in owner chat. `comment-language` rejects Cyrillic in any tracked file.

## Verification

CI: `scripts/verify.ps1`; workers follow their role. Missing tool = failure.
