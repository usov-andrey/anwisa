# Regression test: docs/protocol.md's `task-brief-v1` schema must never again carry
# a dispatcher-supplied `protected_paths` field.
#
# Background: docs/protocol.md used to document `task-brief-v1` as passing `protected_paths` -
# "files owned by other in-flight work" - from dispatcher to worker. That responsibility was
# retired (the dispatcher should not act as a relay for data the worker can fetch itself):
# the worker now looks up live file ownership itself, immediately before its first edit
# (an owners lookup since removed; see tag `anwisa-2.x-final`), because a list assembled at brief time is already stale
# by the time the worker acts on it. `docs/roles/worker.md` and `docs/roles/dispatcher.md` both (Historical: tag anwisa-2.x-final.)
# moved to that rule; `docs/protocol.md` did not, and kept asserting the opposite contract - the
# drift this file exists to catch.
#
# What this file checks, directly against the real repository files (not a fixture - the subject
# is this repo's own current documentation, the same reason label-dictionary-check.tests.ps1 and
# similar checks read real committed files rather than building a throwaway copy):
#
#   1. The `task-brief-v1` YAML block in docs/protocol.md carries no `protected_paths` key.
#      This is the actual regression guard AC-5 asks for: a future edit that copies the field
#      back in (e.g. "restoring" it while adding an unrelated key to the same schema) goes red
#      here instead of silently reintroducing the stale contract.
#   2. docs/protocol.md still explains, near the schema, that live ownership is the worker's own
#      lookup - so the explanation cannot be deleted independently of the field while leaving the
#      block looking unremarkable.
#
# Do Not Change (per the task's own "do not do" list): this file does not police
# `worker-result-v1`/`review-verdict-v1`'s other fields, does not touch bootstrap-mode.md's own (Historical: tag anwisa-2.x-final.)
# contract, and does not require any code producer/consumer for `task-brief-v1` to exist - AC-3
# found none exist today, which is exactly why this is a plain content check on the doc
# and not a schema-validator test.

. "$PSScriptRoot\_harness.ps1"

$protocolPath = Join-Path $script:RepoRoot "docs\protocol.md"
$protocolText = Get-Content -LiteralPath $protocolPath -Raw -Encoding UTF8

Write-Case "task-brief-v1's own YAML block carries no protected_paths key"

# The block runs from the task-brief-v1 header to the next level-2 header ("`n## ") - the same
# "next header" boundary a human skimming the file would use, so a field moved just outside the
# fenced ```yaml ... ``` (e.g. into the prose right below it) is still caught by this scope.
$blockMatch = [regex]::Match($protocolText, '(?s)## `task-brief-v1`.*?(?=\r?\n## |\z)')
Test-Case "task-brief-v1 section exists in docs/protocol.md" $blockMatch.Success "docs/protocol.md no longer has a '## \`task-brief-v1\`' section at all"

if ($blockMatch.Success) {
    $block = $blockMatch.Value
    $hasProtectedPaths = [regex]::IsMatch($block, '(?m)^\s*protected_paths\s*:')
    Test-Case "no 'protected_paths:' key inside the task-brief-v1 section" (-not $hasProtectedPaths) `
        "found 'protected_paths:' back inside task-brief-v1 - this field was removed because the worker computes live ownership itself, not the dispatcher"
}

Write-Case "the removal is explained, not just silently absent"

$explainsRemoval = $protocolText -match '(?i)protected_paths.{0,80}removed' -or
    $protocolText -match '(?i)removed.{0,80}protected_paths'
Test-Case "docs/protocol.md names the removal reason near task-brief-v1" $explainsRemoval `
    "expected prose explaining that protected_paths was removed - found none; the field's absence should not look accidental to a future reader"

Complete-Tests
