# Regression/proof for the v1.8 Module Contract: a minimal, provider-neutral
# machine-readable model of a repository's modules - multi-path ownership, coverage roots,
# a dependency allow-list, and public/internal/shared surfaces. This does not implement any
# consumer (modular verify, module memory) - it only proves the
# generic contract itself validates, and that the deterministic checks its own
# AC-3/AC-4/AC-6 ask for (ownership resolution: UNOWNED vs AMBIGUOUS; dependency reference
# validity) actually distinguish what those AC require, over a small fixture set.
#
# AC-1 (single canonical contract): checked first, the same "exactly one definition" shape
# scripts/tests/evaluator-result-contract.tests.ps1 already uses for the Evaluator Contract's own
# schema file - here for a duplicated/competing module-contract schema, so a second one quietly
# appearing elsewhere under contracts/ fails this file, not just goes unnoticed.

. "$PSScriptRoot\_harness.ps1"

$script:ContractsRoot = Join-Path $script:RepoRoot "contracts"
$script:SchemaPath = Join-Path $script:ContractsRoot "module-contract-v1.schema.json"
$script:FixturesRoot = Join-Path $script:ContractsRoot "fixtures\module-contract"

Write-Case "AC-1: exactly one canonical module-contract-v1 schema file"

$schemaFiles = @(Get-TrackedFiles -RepoRoot $script:RepoRoot -ScopeRelative "contracts" -Filter "module-contract-v1.schema.json")
Test-Case "exactly one module-contract-v1.schema.json under contracts/" (
    $schemaFiles.Count -eq 1
) "found $($schemaFiles.Count): $(($schemaFiles | ForEach-Object { $_.FullName }) -join ', ') - a second contract schema recreates the exact fragmentation the Module Contract exists to prevent (one module-ownership fact must not appear in more than one manifest)"

Test-Case "schema file exists at the documented canonical path" (
    Test-Path -LiteralPath $script:SchemaPath
) "expected contracts/module-contract-v1.schema.json (contracts/README.md's own documented path)"

Write-Case "AC-9: schema carries no product/runtime-specific vocabulary"

# Same reasoning as evaluator-result-contract.tests.ps1: one game-platform term already has a
# repo-wide forbidden-term gate in scripts/verify.ps1 with that script as its own sole named
# exemption, so re-spelling it here would make this file a second, unauthorized exemption.
# Every other product/runtime term the task names (server/client/shared, Matter,
# Maven, Java) is checked directly below.
$schemaText = Get-Content -LiteralPath $script:SchemaPath -Raw
$forbiddenTerms = @("previewapp", "previewlang", "matter", "maven", "java", "jira")
foreach ($term in $forbiddenTerms) {
    Test-Case "schema text does not mention '$term'" (
        $schemaText -notmatch "(?i)$term"
    ) "found '$term' in contracts/module-contract-v1.schema.json - core schema must stay consumer-neutral (AC-9); a target-specific term belongs in a consumer repo's own contract instance, not here"
}

Write-Case "Module Contract fixtures validate/reject at the structural (JSON Schema) level"

function Test-FixtureStructurallyValid([string]$name) {
    $path = Join-Path $script:FixturesRoot $name
    if (-not (Test-Path -LiteralPath $path)) {
        Test-Case "fixture '$name' exists" $false "expected contracts/fixtures/module-contract/$name"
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
    Test-Case "fixture '$name' validates against module-contract-v1.schema.json" $valid $err
    if ($valid) { return ($json | ConvertFrom-Json) }
    return $null
}

# All four fixtures are structurally well-formed contracts (schema/roots/modules shape
# correct) - the three "negative" ones are invalid on the SEMANTIC checks below (ownership,
# dependency reference), not on JSON Schema alone, which is exactly why AC-6 asks for a
# deterministic validator beyond structural schema validation.
$valid = Test-FixtureStructurallyValid "valid.json"
$unowned = Test-FixtureStructurallyValid "unowned-resource.json"
$ambiguous = Test-FixtureStructurallyValid "ambiguous-ownership.json"
$badDep = Test-FixtureStructurallyValid "invalid-dependency-reference.json"

Write-Case "AC-2: a module owns more than one path/resource pattern"

Test-Case "valid.json: 'billing' module declares 2 path patterns, not reduced to one directory" (
    $valid -and @($valid.modules.billing.paths).Count -eq 2
) "paths: $(@($valid.modules.billing.paths) -join ', ')"

# --- AC-3: coverage-root ownership resolution (UNOWNED vs AMBIGUOUS vs single owner) --------
#
# Minimal glob support only ('**' matches any depth including '/', '*' matches within one
# segment) - enough to resolve the fixture set above deterministically, not a general-purpose
# glob library. A real consumer is free to pick a fuller glob engine; this proves
# the CONTRACT's own ownership semantics are resolvable at all, not a production matcher.
function ConvertTo-GlobRegex([string]$pattern) {
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $pattern.Length) {
        if ($i -le $pattern.Length - 2 -and $pattern.Substring($i, 2) -eq '**') {
            [void]$sb.Append('.*')
            $i += 2
        }
        elseif ($pattern[$i] -eq '*') {
            [void]$sb.Append('[^/]*')
            $i += 1
        }
        else {
            [void]$sb.Append([regex]::Escape([string]$pattern[$i]))
            $i += 1
        }
    }
    return "^$($sb.ToString())`$"
}

function Test-GlobMatch([string]$pattern, [string]$candidatePath) {
    return $candidatePath -match (ConvertTo-GlobRegex $pattern)
}

function Test-UnderAnyRoot($contract, [string]$candidatePath) {
    foreach ($root in @($contract.roots)) {
        if (Test-GlobMatch $root $candidatePath) { return $true }
    }
    return $false
}

# Returns 'SHARED', 'UNOWNED', 'AMBIGUOUS', or the single owning module id.
function Resolve-ModuleOwnership($contract, [string]$candidatePath) {
    foreach ($sharedPattern in @($contract.shared)) {
        if (Test-GlobMatch $sharedPattern $candidatePath) { return "SHARED" }
    }
    $owners = @()
    foreach ($moduleId in $contract.modules.PSObject.Properties.Name) {
        $module = $contract.modules.$moduleId
        foreach ($p in @($module.paths)) {
            if (Test-GlobMatch $p $candidatePath) { $owners += $moduleId; break }
        }
    }
    # @(...) is load-bearing, not decorative: PowerShell collapses a single-item pipeline
    # result back to a bare scalar, and a bare String is itself IEnumerable<char> - a caller
    # doing $owners[0] on a collapsed "core" would silently index into the STRING and get 'c'
    # back, not the module id (reproduced while writing this file - the exact class of "return
    # $x[0]" bug this contract's own resolver must not carry, since AC-6 asks this check to be
    # deterministic, not deterministic-except-when-there-is-exactly-one-owner).
    $owners = @($owners | Select-Object -Unique)
    if ($owners.Count -eq 0) { return "UNOWNED" }
    if ($owners.Count -gt 1) { return "AMBIGUOUS" }
    return $owners[0]
}

Test-Case "valid.json: a resource under a covered root resolves to exactly one owner" (
    (Resolve-ModuleOwnership $valid "modules/core/api/thing.ts") -eq "core"
) "resolved: $(Resolve-ModuleOwnership $valid "modules/core/api/thing.ts")"

Test-Case "valid.json: a second, disjoint resource resolves to its own single owner" (
    (Resolve-ModuleOwnership $valid "modules/billing/internal/x.ts") -eq "billing"
) "resolved: $(Resolve-ModuleOwnership $valid "modules/billing/internal/x.ts")"

Test-Case "valid.json: a declared shared resource is SHARED, not silently owned by any module" (
    (Resolve-ModuleOwnership $valid "build.gradle") -eq "SHARED"
) "resolved: $(Resolve-ModuleOwnership $valid "build.gradle")"

Test-Case "unowned-resource.json: a resource under a covered root with no claiming module is UNOWNED" (
    (Test-UnderAnyRoot $unowned "modules/core/thing.ts") -and
    (Resolve-ModuleOwnership $unowned "modules/core/thing.ts") -eq "UNOWNED"
) "resolved: $(Resolve-ModuleOwnership $unowned "modules/core/thing.ts")"

Test-Case "ambiguous-ownership.json: a resource claimed by two modules is AMBIGUOUS, not silently picked" (
    (Resolve-ModuleOwnership $ambiguous "modules/billing/foo.ts") -eq "AMBIGUOUS"
) "resolved: $(Resolve-ModuleOwnership $ambiguous "modules/billing/foo.ts")"

# --- AC-4: dependency reference validity (structural schema cannot check this on its own) ---

function Get-InvalidDependencyReferences($contract) {
    $moduleIds = @($contract.modules.PSObject.Properties.Name)
    $bad = @()
    foreach ($moduleId in $moduleIds) {
        $module = $contract.modules.$moduleId
        # @($module.dependencies) on an absent/omitted 'dependencies' property returns $null,
        # and @($null) in PowerShell is a ONE-element array containing $null, not an empty
        # array - without the guard below, every module with no declared dependencies at all
        # (like 'core' in valid.json) would report a phantom "-> (no such module)" finding.
        foreach ($dep in @($module.dependencies)) {
            if (-not $dep) { continue }
            if ($dep -eq $moduleId) {
                $bad += "$moduleId -> $dep (self-reference)"
            }
            elseif ($moduleIds -notcontains $dep) {
                $bad += "$moduleId -> $dep (no such module)"
            }
        }
    }
    return $bad
}

Test-Case "valid.json: every declared dependency resolves to a real module id" (
    @(Get-InvalidDependencyReferences $valid).Count -eq 0
) "invalid refs: $((Get-InvalidDependencyReferences $valid) -join '; ')"

$badRefs = Get-InvalidDependencyReferences $badDep
Test-Case "invalid-dependency-reference.json: dependency on an undefined module id is caught" (
    @($badRefs) -contains "billing -> core (no such module)"
) "invalid refs found: $($badRefs -join '; ')"

Complete-Tests
