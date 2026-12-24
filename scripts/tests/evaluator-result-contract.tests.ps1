# Regression/proof for the v1.8 Evaluator Contract: a minimal, provider- and
# product-neutral PASS/FAIL/BLOCKED + evidence envelope, one canonical schema file, proven
# against a small fixture set. This does not implement any product-specific
# probe/judge (a consumer repository does that on its own side) - it only proves the
# generic envelope itself validates, rejects, and distinguishes what the contract's AC list
# requires.
#
# AC-1 (single canonical envelope): checked first, the same "exactly one definition" pattern
# scripts/tests/gh-output-encoding-single-source.tests.ps1 already uses for a duplicated
# function - here for a duplicated/competing schema file, so a second generic envelope
# quietly appearing elsewhere under contracts/ fails this file, not just goes unnoticed.

. "$PSScriptRoot\_harness.ps1"

$script:ContractsRoot = Join-Path $script:RepoRoot "contracts"
$script:SchemaPath = Join-Path $script:ContractsRoot "evaluator-result-v1.schema.json"
$script:FixturesRoot = Join-Path $script:ContractsRoot "fixtures\evaluator-result"

Write-Case "AC-1: exactly one canonical evaluator-result-v1 schema file"

$schemaFiles = @(Get-TrackedFiles -RepoRoot $script:RepoRoot -ScopeRelative "contracts" -Filter "evaluator-result-v1.schema.json")
Test-Case "exactly one evaluator-result-v1.schema.json under contracts/" (
    $schemaFiles.Count -eq 1
) "found $($schemaFiles.Count): $(($schemaFiles | ForEach-Object { $_.FullName }) -join ', ') - a second envelope schema recreates the exact fragmentation this contract exists to prevent"

Test-Case "schema file exists at the documented canonical path" (
    Test-Path -LiteralPath $script:SchemaPath
) "expected contracts/evaluator-result-v1.schema.json (contracts/README.md's own documented path)"

Write-Case "AC-8: schema carries no product/runtime-specific vocabulary"

# One of the harness-canon gates in scripts/verify.ps1 ($canonForbiddenTermPatterns) already
# forbids one specific game-platform term anywhere under docs/ or scripts/, repo-wide, with
# scripts/verify.ps1 itself as the sole exemption because it has to name what it forbids - so
# this file cannot also spell that same term out literally without becoming a second,
# unauthorized exemption (it would fail that gate on itself, checking for it here would be
# self-defeating anyway). Every other product/runtime term this schema must stay free of is
# still checked directly below.
$schemaText = Get-Content -LiteralPath $script:SchemaPath -Raw
$forbiddenTerms = @("previewapp", "previewlang", "maven", "java", "jira")
foreach ($term in $forbiddenTerms) {
    Test-Case "schema text does not mention '$term'" (
        $schemaText -notmatch "(?i)$term"
    ) "found '$term' in contracts/evaluator-result-v1.schema.json - core schema must stay runtime/product neutral (AC-8); a target-specific term belongs in a consumer repo, not here"
}

Write-Case "AC-9: fixture set proves validation, FAIL, BLOCKED, evidence, retry"

function Test-FixtureValid([string]$name) {
    $path = Join-Path $script:FixturesRoot $name
    if (-not (Test-Path -LiteralPath $path)) {
        Test-Case "fixture '$name' exists" $false "expected contracts/fixtures/evaluator-result/$name"
        return $null
    }
    $json = Get-Content -LiteralPath $path -Raw
    $valid = $false
    $err = $null
    try {
        $valid = Test-Json -Json $json -SchemaFile $script:SchemaPath
    }
    catch {
        $valid = $false
        $err = $_.Exception.Message
    }
    Test-Case "fixture '$name' validates against evaluator-result-v1.schema.json" $valid $err
    if ($valid) { return ($json | ConvertFrom-Json) }
    return $null
}

$pass = Test-FixtureValid "deterministic-pass.json"
Test-Case "deterministic-pass.json: verdict is PASS" ($pass -and $pass.verdict -eq "PASS") "verdict was: $($pass.verdict)"
Test-Case "deterministic-pass.json: kind is deterministic" ($pass -and $pass.kind -eq "deterministic") "kind was: $($pass.kind)"
Test-Case "deterministic-pass.json: carries at least one evidence ref" ($pass -and @($pass.evidence).Count -ge 1) "evidence count: $(@($pass.evidence).Count)"

$fail = Test-FixtureValid "deterministic-fail.json"
Test-Case "deterministic-fail.json: verdict is FAIL" ($fail -and $fail.verdict -eq "FAIL") "verdict was: $($fail.verdict)"
Test-Case "deterministic-fail.json: carries a bounded retry hint" (
    $fail -and $fail.retry -and $fail.retry.recommended -eq $true -and
    ($fail.retry.max_attempts -match '^\d+$') -and [int]$fail.retry.max_attempts -ge 0
) "retry block: $($fail.retry | ConvertTo-Json -Compress)"

$blocked = Test-FixtureValid "blocked.json"
Test-Case "blocked.json: verdict is BLOCKED, distinct from FAIL/PASS" ($blocked -and $blocked.verdict -eq "BLOCKED") "verdict was: $($blocked.verdict)"

$judgment = Test-FixtureValid "judgment-pass.json"
Test-Case "judgment-pass.json: kind is judgment, distinct from deterministic" ($judgment -and $judgment.kind -eq "judgment") "kind was: $($judgment.kind)"
Test-Case "judgment-pass.json: verdict PASS still carries evidence when evidence_required=true" (
    $judgment -and $judgment.evidence_required -eq $true -and @($judgment.evidence).Count -ge 1
) "evidence_required=$($judgment.evidence_required), evidence count=$(@($judgment.evidence).Count)"

Write-Case "AC-2: PASS with evidence_required=true and no evidence refs is invalid"

$invalidPath = Join-Path $script:FixturesRoot "invalid-pass-missing-evidence.json"
$invalidJson = Get-Content -LiteralPath $invalidPath -Raw
$invalidResult = $false
try {
    $invalidResult = Test-Json -Json $invalidJson -SchemaFile $script:SchemaPath
}
catch {
    $invalidResult = $false
}
Test-Case "invalid-pass-missing-evidence.json is rejected by the schema" (
    -not $invalidResult
) "Test-Json reported valid=$invalidResult - a PASS with evidence_required=true and an empty evidence array must fail schema validation (AC-2), otherwise the envelope lets a consumer silently claim PASS without the evidence it declared it needs"

Write-Case "the serialization/location decision is locked at 'accepted', not left as a draft"

# The canonical schema's accepted status is documented in the contracts README.
$script:ContractsReadmePath = Join-Path $script:ContractsRoot "README.md"

$readmeText = Get-Content -LiteralPath $script:ContractsReadmePath -Raw
Test-Case "contracts/README.md's status table row for evaluator-result-v1.schema.json reads 'accepted'" (
    $readmeText -match '(?i)evaluator-result-v1\.schema\.json.*\|[^|]*accepted'
) "expected the table row for evaluator-result-v1.schema.json to say 'accepted'"
Test-Case "contracts/README.md's status table row no longer says 'proposed' for evaluator-result-v1.schema.json" (
    $readmeText -notmatch 'evaluator-result-v1\.schema\.json.*\|[^|]*proposed'
) "found 'proposed' in the evaluator-result-v1.schema.json table row"

Complete-Tests
