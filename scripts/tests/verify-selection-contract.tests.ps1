# Regression/proof for the v1.8 gate: modular verify - the price of a verification circle must
# not depend on the size of the change. This does not build a build
# system, a scheduler, or a second module registry - it proves the generic coverage-evidence
# contract validates, and that a small deterministic selection resolver actually computes the
# dependency/impact closure AC-2/AC-3 ask for over module-contract-v1, fail-closing to a full
# run whenever the diff cannot be proven safe to narrow. Module ids are resolved against
# module-contract-v1 fixtures already checked by scripts/tests/module-contract-contract.tests.ps1
# - this file adds no second module registry (the Module Contract is not duplicated inside
# verify), the same reuse choice scripts/tests/task-scope-contract.tests.ps1 already made for its
# own module-contract read.
#
# What this PR does NOT do (see proposals/2026-08-30-verify-selection-v1.md for the full
# account): it does not wire scripts/verify.ps1 or scripts/gates.json into narrowed selection,
# it does not measure real before/after timing (AC-8), and it does not prove
# a target repository consuming this end-to-end (AC-10) - all three are consumer/wiring work
# out of this reference implementation's own scope, the same boundary the Module Contract draws
# for its own not-yet-closed ACs.
#
# AC-1 (single canonical schema): same "exactly one definition" shape
# scripts/tests/evaluator-result-contract.tests.ps1,
# scripts/tests/module-contract-contract.tests.ps1 and
# scripts/tests/task-scope-contract.tests.ps1 already use for their own schema files -
# here for verify-selection-v1, so a second, competing schema quietly appearing elsewhere under
# contracts/ fails this file, not just goes unnoticed.

. "$PSScriptRoot\_harness.ps1"

$script:ContractsRoot = Join-Path $script:RepoRoot "contracts"
$script:SchemaPath = Join-Path $script:ContractsRoot "verify-selection-v1.schema.json"
$script:FixturesRoot = Join-Path $script:ContractsRoot "fixtures\verify-selection"
$script:ModuleContractFixture = Join-Path $script:ContractsRoot "fixtures\module-contract\valid.json"
$script:ModuleContractAmbiguousFixture = Join-Path $script:ContractsRoot "fixtures\module-contract\ambiguous-ownership.json"
$script:ModuleContractUnownedFixture = Join-Path $script:ContractsRoot "fixtures\module-contract\unowned-resource.json"

Write-Case "AC-1: exactly one canonical verify-selection-v1 schema file"

$schemaFiles = @(Get-TrackedFiles -RepoRoot $script:RepoRoot -ScopeRelative "contracts" -Filter "verify-selection-v1.schema.json")
Test-Case "exactly one verify-selection-v1.schema.json under contracts/" (
    $schemaFiles.Count -eq 1
) "found $($schemaFiles.Count): $(($schemaFiles | ForEach-Object { $_.FullName }) -join ', ') - a second contract schema recreates the exact fragmentation this contract exists to prevent"

Test-Case "schema file exists at the documented canonical path" (
    Test-Path -LiteralPath $script:SchemaPath
) "expected contracts/verify-selection-v1.schema.json (contracts/README.md's own documented path)"

Write-Case "AC-1/AC-9: schema carries no product vocabulary and no second module registry shape"

$schemaText = Get-Content -LiteralPath $script:SchemaPath -Raw
# The harness's own platform term is never typed as a literal here - same indirection
# scripts/tests/canon-gates.tests.ps1 uses for its own fixtures (`$script:ForbiddenTerm`,
# read out of scripts/verify.ps1's own $canonForbiddenTermPatterns array at runtime): this
# file reads the live canon pattern the same way, so a test proving the schema stays
# platform-neutral never itself becomes a second, unexempted occurrence the harness canon
# gate has to catch.
$script:VerifyPs1Text = Get-Content -LiteralPath (Join-Path $script:RepoRoot "scripts\verify.ps1") -Raw
if ($script:VerifyPs1Text -notmatch "(?m)^\s*'\(\?i\)(?<term>\S+)'\s*$") {
    throw "could not read the live canon platform-term pattern out of scripts/verify.ps1's `$canonForbiddenTermPatterns array"
}
$script:CanonPlatformTerm = $Matches['term']
$forbiddenProductTerms = @("previewapp", "previewlang", "matter", "maven", "java", "jira", $script:CanonPlatformTerm)
foreach ($term in $forbiddenProductTerms) {
    Test-Case "schema text does not mention product term '$term'" (
        $schemaText -notmatch "(?i)$term"
    ) "found '$term' in contracts/verify-selection-v1.schema.json - core schema must stay consumer-neutral"
}
# AC-1/AC-9: this envelope references module ids by bare string (same pattern as
# module-contract-v1/task-scope-v1) - it must never re-declare 'paths'/'dependencies' fields,
# which would recreate a second, competing module-ownership registry inside this schema.
foreach ($term in @("paths", "dependencies")) {
    Test-Case "schema does not declare a top-level or nested '$term' property (no second module registry)" (
        $schemaText -notmatch "`"$term`"\s*:\s*\{"
    ) "found a '$term' property definition - module ownership/dependencies belong only in module-contract-v1, never duplicated here"
}

Write-Case "AC-7: schema exposes only the coverage-evidence fields it needs"

$schemaJson = $schemaText | ConvertFrom-Json
$declaredProps = @($schemaJson.properties.PSObject.Properties.Name | Sort-Object)
$expectedProps = @("fallback_reason", "impacted_modules", "mode", "schema", "selected_checks", "skipped_checks") | Sort-Object
Test-Case "schema declares exactly the expected 6 top-level fields, nothing else" (
    ($declaredProps -join ',') -eq ($expectedProps -join ',')
) "declared: $($declaredProps -join ', ') / expected: $($expectedProps -join ', ') - any extra field would smuggle scheduler/build-system/consumer-specific surface into a core primitive"
Test-Case "schema forbids any property not explicitly declared (additionalProperties: false)" (
    $schemaJson.additionalProperties -eq $false
) "additionalProperties=$($schemaJson.additionalProperties)"

Write-Case "Fixtures validate at the structural (JSON Schema) level"

function Test-FixtureStructurallyValid([string]$name) {
    $path = Join-Path $script:FixturesRoot $name
    if (-not (Test-Path -LiteralPath $path)) {
        Test-Case "fixture '$name' exists" $false "expected contracts/fixtures/verify-selection/$name"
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
    Test-Case "fixture '$name' validates against verify-selection-v1.schema.json" $valid $err
    if ($valid) { return ($json | ConvertFrom-Json) }
    return $null
}

$validNarrowed = Test-FixtureStructurallyValid "valid-narrowed.json"
$validFull = Test-FixtureStructurallyValid "valid-full.json"
# Structurally valid (every field is the right TYPE) but semantically wrong per AC-3: mode='full'
# with a non-empty skipped_checks - a cross-field fact JSON Schema cannot express against its own
# sibling keys, same layering module-contract-v1's own AC-3/AC-4 and task-scope-v1's own
# primary_module-membership check already use.
$invalidFullWithSkips = Test-FixtureStructurallyValid "invalid-full-with-skips.json"

Write-Case "AC-3: mode/fallback_reason/skipped_checks invariants a schema alone cannot express"

function Test-VerifySelectionInvariants($envelope) {
    $violations = @()
    if ($envelope.mode -eq "full") {
        if (@($envelope.skipped_checks).Count -gt 0) {
            $violations += "mode=full but skipped_checks is non-empty - a fail-closed run must omit nothing (AC-3)"
        }
        if (-not $envelope.fallback_reason) {
            $violations += "mode=full but fallback_reason is null - AC-3 requires stating why fail-closed fired"
        }
    }
    if ($envelope.mode -eq "narrowed" -and $envelope.fallback_reason) {
        $violations += "mode=narrowed but fallback_reason is set ('$($envelope.fallback_reason)') - a proven-safe narrowing has no fallback to report"
    }
    return $violations
}

Test-Case "valid-narrowed.json satisfies the mode/fallback_reason invariant" (
    @(Test-VerifySelectionInvariants $validNarrowed).Count -eq 0
) "violations: $((Test-VerifySelectionInvariants $validNarrowed) -join '; ')"

Test-Case "valid-full.json satisfies the mode/skipped_checks/fallback_reason invariant" (
    @(Test-VerifySelectionInvariants $validFull).Count -eq 0
) "violations: $((Test-VerifySelectionInvariants $validFull) -join '; ')"

Test-Case "invalid-full-with-skips.json is caught by the invariant check despite being structurally valid" (
    @(Test-VerifySelectionInvariants $invalidFullWithSkips).Count -gt 0
) "expected at least one violation for mode=full with non-empty skipped_checks; got none - the invariant check would silently accept a run that claims fail-closed coverage while actually omitting a check"

# --- AC-2/AC-3: the deterministic selection resolver itself - diff -> module-contract-v1     --
# --- ownership -> dependency/impact closure -> required checks/evaluators, fail-closed on    --
# --- anything the diff/contract cannot resolve safely.                                       --
#
# Minimal glob support only, same choice and same reasoning
# module-contract-contract.tests.ps1's own ConvertTo-GlobRegex and
# task-scope-contract.tests.ps1's own copy already make: enough to resolve this fixture set
# deterministically, not a general-purpose glob engine.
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

# Returns 'SHARED', 'UNOWNED', 'AMBIGUOUS', or the single owning module id - same resolver
# semantics as module-contract-contract.tests.ps1's own Resolve-ModuleOwnership (the Module
# Contract's AC-3) and task-scope-contract.tests.ps1's own copy, reused here read-only, never
# redefined as a second ownership model.
function Resolve-ModuleOwnership($moduleContractInstance, [string]$candidatePath) {
    foreach ($sharedPattern in @($moduleContractInstance.shared)) {
        if (Test-GlobMatch $sharedPattern $candidatePath) { return "SHARED" }
    }
    $owners = @()
    foreach ($moduleId in $moduleContractInstance.modules.PSObject.Properties.Name) {
        $module = $moduleContractInstance.modules.$moduleId
        foreach ($p in @($module.paths)) {
            if (Test-GlobMatch $p $candidatePath) { $owners += $moduleId; break }
        }
    }
    $owners = @($owners | Select-Object -Unique)
    if ($owners.Count -eq 0) { return "UNOWNED" }
    if ($owners.Count -gt 1) { return "AMBIGUOUS" }
    return $owners[0]
}

# AC-2: dependency/impact closure. If module A declares a dependency on module B, and B is
# directly impacted, A joins the impacted set too (A's own correctness can depend on B) - this
# is the "impact/dependency closure" step the design diagram names between "changed
# resources" and "required checks/evaluators". Fixed-point over the whole module set so a
# multi-hop dependency chain (A -> B -> C) also closes correctly, not just one hop.
function Get-DependencyClosure($moduleContractInstance, [string[]]$directlyImpacted) {
    $impacted = [System.Collections.Generic.HashSet[string]]::new([string[]]$directlyImpacted)
    $allModuleIds = @($moduleContractInstance.modules.PSObject.Properties.Name)
    $changed = $true
    while ($changed) {
        $changed = $false
        foreach ($moduleId in $allModuleIds) {
            if ($impacted.Contains($moduleId)) { continue }
            $module = $moduleContractInstance.modules.$moduleId
            foreach ($dep in @($module.dependencies)) {
                if ($impacted.Contains($dep)) {
                    [void]$impacted.Add($moduleId)
                    $changed = $true
                    break
                }
            }
        }
    }
    return @($impacted | Sort-Object)
}

# AC-2/AC-3/AC-7: the full selection decision. $checkRegistry is a consumer-defined, opaque
# 'checks' map (check id -> module id array) - the last node in the design diagram
# ("required checks/evaluators"); Anwisa core assigns it no meaning beyond that mapping.
# Returns a verify-selection-v1-shaped object (schema fields only).
function Resolve-VerifySelection($moduleContractInstance, $checkRegistry, [string[]]$changedPaths) {
    $allModuleIds = @($moduleContractInstance.modules.PSObject.Properties.Name | Sort-Object)
    $allChecks = @($checkRegistry.checks.PSObject.Properties.Name | Sort-Object)

    $directlyImpacted = @()
    $fallbackReason = $null
    foreach ($p in $changedPaths) {
        $ownership = Resolve-ModuleOwnership $moduleContractInstance $p
        switch ($ownership) {
            "SHARED" { $fallbackReason = "SHARED_RESOURCE_CHANGED" }
            "UNOWNED" { $fallbackReason = "UNOWNED_PATH" }
            "AMBIGUOUS" { $fallbackReason = "AMBIGUOUS_OWNERSHIP" }
            default { $directlyImpacted += $ownership }
        }
        if ($fallbackReason) { break }
    }

    if ($fallbackReason) {
        # AC-3: unable to prove a safe narrowing - fail closed, select every known check,
        # omit nothing.
        $selected = @($allChecks | ForEach-Object {
                [pscustomobject]@{
                    check   = $_
                    modules = @($checkRegistry.checks.$_)
                    reason  = "FAIL_CLOSED ($fallbackReason): unable to prove a safe narrowing, every known check selected"
                }
            })
        return [pscustomobject]@{
            schema           = "verify-selection-v1"
            mode             = "full"
            impacted_modules = $allModuleIds
            selected_checks  = $selected
            skipped_checks   = @()
            fallback_reason  = $fallbackReason
        }
    }

    $impacted = Get-DependencyClosure $moduleContractInstance $directlyImpacted
    $selected = @()
    $skipped = @()
    foreach ($checkId in $allChecks) {
        $checkModules = @($checkRegistry.checks.$checkId)
        $intersects = @($checkModules | Where-Object { $impacted -contains $_ })
        if ($intersects.Count -gt 0) {
            $selected += [pscustomobject]@{
                check   = $checkId
                modules = $intersects
                reason  = "impacted module(s): $($intersects -join ', ')"
            }
        }
        else {
            $skipped += [pscustomobject]@{
                check    = $checkId
                reason   = "SAFE_NO_IMPACT"
                evidence = "check declares module(s) [$($checkModules -join ', ')]; none intersect impacted_modules [$($impacted -join ', ')]"
            }
        }
    }
    return [pscustomobject]@{
        schema           = "verify-selection-v1"
        mode             = "narrowed"
        impacted_modules = $impacted
        selected_checks  = $selected
        skipped_checks   = $skipped
        fallback_reason  = $null
    }
}

# --- Load the reused module-contract-v1 fixtures and the test-only check-registry fixtures. --
$moduleContract = (Get-Content -LiteralPath $script:ModuleContractFixture -Raw) | ConvertFrom-Json
$moduleContractAmbiguous = (Get-Content -LiteralPath $script:ModuleContractAmbiguousFixture -Raw) | ConvertFrom-Json
$moduleContractUnowned = (Get-Content -LiteralPath $script:ModuleContractUnownedFixture -Raw) | ConvertFrom-Json
$checkRegistry = (Get-Content -LiteralPath (Join-Path $script:FixturesRoot "check-registry.json") -Raw) | ConvertFrom-Json
$checkRegistryAmbiguous = (Get-Content -LiteralPath (Join-Path $script:FixturesRoot "check-registry-ambiguous.json") -Raw) | ConvertFrom-Json

Write-Case "AC-2/AC-4/AC-7: red/green canary - a narrowed single-module diff selects only that module's checks"

$singleModule = Resolve-VerifySelection $moduleContract $checkRegistry @("modules/billing/internal/x.ts")
Test-Case "single-module diff: mode is narrowed" ($singleModule.mode -eq "narrowed") "mode: $($singleModule.mode)"
Test-Case "single-module diff: impacted_modules is exactly ['billing']" (
    ($singleModule.impacted_modules -join ',') -eq "billing"
) "impacted_modules: $($singleModule.impacted_modules -join ', ')"
Test-Case "single-module diff: billing checks are selected (green)" (
    @($singleModule.selected_checks | Where-Object { $_.check -eq "billing-unit-tests" }).Count -eq 1 -and
    @($singleModule.selected_checks | Where-Object { $_.check -eq "billing-integration-tests" }).Count -eq 1
) "selected: $(($singleModule.selected_checks | ForEach-Object { $_.check }) -join ', ')"
Test-Case "single-module diff: core-unit-tests is safely skipped (red - proven not required)" (
    @($singleModule.skipped_checks | Where-Object { $_.check -eq "core-unit-tests" -and $_.reason -eq "SAFE_NO_IMPACT" }).Count -eq 1
) "skipped: $(($singleModule.skipped_checks | ForEach-Object { "$($_.check)/$($_.reason)" }) -join ', ')"
Test-Case "single-module diff: envelope satisfies the mode/fallback_reason invariant" (
    @(Test-VerifySelectionInvariants $singleModule).Count -eq 0
) "violations: $((Test-VerifySelectionInvariants $singleModule) -join '; ')"

Write-Case "AC-2: dependency closure - a change to a depended-on module also selects its dependent's checks"

# 'billing' declares 'dependencies: [core]' in the reused module-contract-v1 fixture - a core
# change must pull billing's own checks in too, since billing's correctness can depend on core.
$closure = Resolve-VerifySelection $moduleContract $checkRegistry @("modules/core/internal/y.ts")
Test-Case "core-only diff: impacted_modules closes over the dependent 'billing' too" (
    (@($closure.impacted_modules) | Sort-Object) -join ',' -eq (@("billing", "core") | Sort-Object) -join ','
) "impacted_modules: $($closure.impacted_modules -join ', ')"
Test-Case "core-only diff: every check in the registry is selected (core changed, billing depends on core)" (
    @($closure.selected_checks).Count -eq 3 -and @($closure.skipped_checks).Count -eq 0
) "selected: $(($closure.selected_checks | ForEach-Object { $_.check }) -join ', '); skipped: $(($closure.skipped_checks | ForEach-Object { $_.check }) -join ', ')"

Write-Case "AC-3: fail-closed fallback on an UNOWNED path - full run, nothing safely omitted"

$unownedFull = Resolve-VerifySelection $moduleContract $checkRegistry @("unrelated/not-a-module-path.ts")
Test-Case "UNOWNED path: mode falls back to full" ($unownedFull.mode -eq "full") "mode: $($unownedFull.mode)"
Test-Case "UNOWNED path: fallback_reason is UNOWNED_PATH" ($unownedFull.fallback_reason -eq "UNOWNED_PATH") "fallback_reason: $($unownedFull.fallback_reason)"
Test-Case "UNOWNED path: every known check is selected, none skipped" (
    @($unownedFull.selected_checks).Count -eq 3 -and @($unownedFull.skipped_checks).Count -eq 0
) "selected: $(@($unownedFull.selected_checks).Count); skipped: $(@($unownedFull.skipped_checks).Count)"

Write-Case "AC-3: fail-closed fallback on a SHARED resource - full run"

$sharedFull = Resolve-VerifySelection $moduleContract $checkRegistry @("build.gradle")
Test-Case "SHARED resource change: mode falls back to full" ($sharedFull.mode -eq "full") "mode: $($sharedFull.mode)"
Test-Case "SHARED resource change: fallback_reason is SHARED_RESOURCE_CHANGED" (
    $sharedFull.fallback_reason -eq "SHARED_RESOURCE_CHANGED"
) "fallback_reason: $($sharedFull.fallback_reason)"

Write-Case "AC-3: fail-closed fallback on AMBIGUOUS ownership - full run"

# ambiguous-ownership.json (Module Contract fixture) declares 'billing' and 'payments' both owning
# 'modules/billing/**' - reused read-only, same fixture module-contract-contract.tests.ps1
# already proves resolves AMBIGUOUS.
$ambiguousFull = Resolve-VerifySelection $moduleContractAmbiguous $checkRegistryAmbiguous @("modules/billing/x.ts")
Test-Case "AMBIGUOUS ownership: mode falls back to full" ($ambiguousFull.mode -eq "full") "mode: $($ambiguousFull.mode)"
Test-Case "AMBIGUOUS ownership: fallback_reason is AMBIGUOUS_OWNERSHIP" (
    $ambiguousFull.fallback_reason -eq "AMBIGUOUS_OWNERSHIP"
) "fallback_reason: $($ambiguousFull.fallback_reason)"

Write-Case "AC-3: an UNOWNED-only module-contract instance still fail-closes deterministically"

# unowned-resource.json (Module Contract fixture): 'billing' module declared, but the candidate path
# below is deliberately outside every declared module path while still under the declared 'roots' -
# same UNOWNED case module-contract-contract.tests.ps1 already proves for this fixture.
$unownedContractFull = Resolve-VerifySelection $moduleContractUnowned $checkRegistry @("modules/other/z.ts")
Test-Case "unowned-resource.json fixture + out-of-module path: mode falls back to full" (
    $unownedContractFull.mode -eq "full" -and $unownedContractFull.fallback_reason -eq "UNOWNED_PATH"
) "mode: $($unownedContractFull.mode); fallback_reason: $($unownedContractFull.fallback_reason)"

Write-Case "AC-6: two independent selection runs over the same fixtures never share mutable state"

# AC-6 (isolation): Resolve-VerifySelection takes every input as a parameter and returns a new
# object each call - re-running it twice back to back for different diffs must not leak state
# from one call into the other (e.g. a shared/static accumulator that would corrupt a second,
# concurrent narrowed run). Proven here by interleaving two calls against DIFFERENT diffs and
# asserting neither result reflects the other's impacted set.
$runA = Resolve-VerifySelection $moduleContract $checkRegistry @("modules/billing/internal/x.ts")
$runB = Resolve-VerifySelection $moduleContract $checkRegistry @("modules/core/internal/y.ts")
$runAAgain = Resolve-VerifySelection $moduleContract $checkRegistry @("modules/billing/internal/x.ts")
Test-Case "interleaved run A (billing-only) is unaffected by run B (core, wider closure) executing between calls" (
    ($runA.impacted_modules -join ',') -eq ($runAAgain.impacted_modules -join ',') -and
    ($runA.impacted_modules -join ',') -ne ($runB.impacted_modules -join ',')
) "runA: $($runA.impacted_modules -join ', '); runAAgain: $($runAAgain.impacted_modules -join ', '); runB: $($runB.impacted_modules -join ', ')"

Complete-Tests
