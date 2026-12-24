# Regression/proof for the v1.8 gate Task Scope Contract (minimal mechanical write-boundary
# enforcement). This does not build a scheduler, a decomposition engine, or a second module
# registry - it proves the generic contract validates, and that the deterministic
# diff-compliance check AC-3/AC-4/AC-5/AC-6/AC-8 ask for actually distinguishes an allowed write
# from a forbidden one, over a small fixture set. Module ids are resolved against
# module-contract-v1 fixtures already checked by
# scripts/tests/module-contract-contract.tests.ps1 - this file adds no second module registry
# (consumer-specific path/layout/domain semantics are not copied into Anwisa, and the schema
# references module-contract-v1 ids and keeps no registry of its own).
#
# AC-1 (single canonical schema): same "exactly one definition" shape
# scripts/tests/evaluator-result-contract.tests.ps1 and
# scripts/tests/module-contract-contract.tests.ps1 already use for their own schema
# files - here for task-scope-v1, so a second, competing schema quietly appearing elsewhere
# under contracts/ fails this file, not just goes unnoticed.

. "$PSScriptRoot\_harness.ps1"

$script:ContractsRoot = Join-Path $script:RepoRoot "contracts"
$script:SchemaPath = Join-Path $script:ContractsRoot "task-scope-v1.schema.json"
$script:FixturesRoot = Join-Path $script:ContractsRoot "fixtures\task-scope"
$script:ModuleContractFixture = Join-Path $script:ContractsRoot "fixtures\module-contract\valid.json"

Write-Case "AC-1: exactly one canonical task-scope-v1 schema file"

$schemaFiles = @(Get-TrackedFiles -RepoRoot $script:RepoRoot -ScopeRelative "contracts" -Filter "task-scope-v1.schema.json")
Test-Case "exactly one task-scope-v1.schema.json under contracts/" (
    $schemaFiles.Count -eq 1
) "found $($schemaFiles.Count): $(($schemaFiles | ForEach-Object { $_.FullName }) -join ', ') - a second contract schema recreates the exact fragmentation a single canonical contract exists to prevent"

Test-Case "schema file exists at the documented canonical path" (
    Test-Path -LiteralPath $script:SchemaPath
) "expected contracts/task-scope-v1.schema.json (contracts/README.md's own documented path)"

Write-Case "AC-10/AC-11: schema carries no product vocabulary and no agent/session identity"

$schemaText = Get-Content -LiteralPath $script:SchemaPath -Raw
$forbiddenProductTerms = @("previewapp", "previewlang", "matter", "maven", "java", "jira")
foreach ($term in $forbiddenProductTerms) {
    Test-Case "schema text does not mention product term '$term'" (
        $schemaText -notmatch "(?i)$term"
    ) "found '$term' in contracts/task-scope-v1.schema.json - core schema must stay consumer-neutral (AC-10)"
}
# AC-11: completion of a task/session must not leave a permanent agent owner of a module - the
# contract itself must carry no identity field an implementation could (ab)use to record one.
$forbiddenIdentityTerms = @("agent_id", "session_id", "claude", "codex", "antigravity", "resume_token", "team_id")
foreach ($term in $forbiddenIdentityTerms) {
    Test-Case "schema text does not mention identity term '$term'" (
        $schemaText -notmatch "(?i)$term"
    ) "found '$term' in contracts/task-scope-v1.schema.json - AC-11: no permanent agent ownership, no session/team identity field (AC-10: provider neutral)"
}

Write-Case "AC-14: schema exposes only the write-boundary fields it needs - no scheduler/decomposition surface"

$schemaJson = $schemaText | ConvertFrom-Json
$declaredProps = @($schemaJson.properties.PSObject.Properties.Name | Sort-Object)
$expectedProps = @("architecture_change", "modules", "primary_module", "schema", "shared", "write") | Sort-Object
Test-Case "schema declares exactly the expected 6 top-level fields, nothing else" (
    ($declaredProps -join ',') -eq ($expectedProps -join ',')
) "declared: $($declaredProps -join ', ') / expected: $($expectedProps -join ', ') - any extra field (steps/sequence/files_to_open/decomposition/plan/context_routing/reviewer_instructions/...) would turn this into an execution plan, and scope != execution plan"
Test-Case "schema forbids any property not explicitly declared (additionalProperties: false)" (
    $schemaJson.additionalProperties -eq $false
) "additionalProperties=$($schemaJson.additionalProperties) - without this, a consumer could silently smuggle a decomposition/scheduler field into a task-scope-v1 instance and no check here would catch it"

Write-Case "task-scope fixtures validate at the structural (JSON Schema) level"

function Test-FixtureStructurallyValid([string]$name) {
    $path = Join-Path $script:FixturesRoot $name
    if (-not (Test-Path -LiteralPath $path)) {
        Test-Case "fixture '$name' exists" $false "expected contracts/fixtures/task-scope/$name"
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
    Test-Case "fixture '$name' validates against task-scope-v1.schema.json" $valid $err
    if ($valid) { return ($json | ConvertFrom-Json) }
    return $null
}

# Every task-scope fixture is structurally well-formed (schema/primary_module/modules shape
# correct); the "primary-module-not-declared.json" fixture is invalid only on the SEMANTIC
# check below (primary_module must also be a member of modules), same layering
# module-contract-v1's own dependency-reference check uses - this is exactly why AC-3 asks for
# a deterministic validator beyond structural schema validation alone.
$valid = Test-FixtureStructurallyValid "valid.json"
$crossModule = Test-FixtureStructurallyValid "cross-module-valid.json"
$sharedDeclared = Test-FixtureStructurallyValid "shared-declared.json"
$narrowWrite = Test-FixtureStructurallyValid "narrow-write.json"
$archChange = Test-FixtureStructurallyValid "architecture-change.json"
$primaryNotDeclared = Test-FixtureStructurallyValid "primary-module-not-declared.json"

# module-contract-v1 fixture this file resolves ownership against - "core"/"billing"
# modules, "build.gradle" as SHARED. Not a second registry: this is the SAME fixture
# scripts/tests/module-contract-contract.tests.ps1 already validates, reused read-only here.
$moduleContractJson = Get-Content -LiteralPath $script:ModuleContractFixture -Raw
$moduleContract = $moduleContractJson | ConvertFrom-Json

Write-Case "primary_module must itself be a declared member of modules"

Test-Case "valid.json: primary_module 'billing' is a member of modules" (
    @($valid.modules) -contains $valid.primary_module
) "modules: $(@($valid.modules) -join ', '); primary_module: $($valid.primary_module)"

Test-Case "primary-module-not-declared.json: primary_module absent from modules is caught" (
    -not (@($primaryNotDeclared.modules) -contains $primaryNotDeclared.primary_module)
) "modules: $(@($primaryNotDeclared.modules) -join ', '); primary_module: $($primaryNotDeclared.primary_module)"

# --- AC-3/AC-4: deterministic diff-compliance check (actual changed resources subset of the --
# --- declared write/shared capability), plus a red/green canary over one allowed and one     --
# --- forbidden path (AC-4's own wording).                                                     --
#
# Minimal glob support only, same choice and same reasoning
# module-contract-contract.tests.ps1's own ConvertTo-GlobRegex gives: enough to resolve this
# fixture set deterministically, not a general-purpose glob engine.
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

function Test-AnyGlobMatch([string[]]$patterns, [string]$candidatePath) {
    foreach ($p in @($patterns)) {
        if ($p -and (Test-GlobMatch $p $candidatePath)) { return $true }
    }
    return $false
}

# Returns 'SHARED', 'UNOWNED', 'AMBIGUOUS', or the single owning module id - same resolver
# semantics as module-contract-contract.tests.ps1's own Resolve-ModuleOwnership, reused here
# read-only against a module-contract instance, never redefined as a second ownership model.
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

# The deterministic validator: actual changed resources must be a subset of the declared
# write/shared capability. Returns one verdict object per candidate path: ALLOWED, or
# a FAIL reason code a consumer gate can print/enforce on (UNDECLARED_MODULE, UNDECLARED_SHARED,
# OUT_OF_SCOPE, ARCHITECTURE_CHANGE_NOT_ACKNOWLEDGED). $ArchitectureContractPaths is an OPTIONAL
# caller-supplied glob list (AC-8: Anwisa core bakes in no specific label/path name - a consumer
# decides what counts as its own architecture-contract surface and passes it in).
function Test-TaskScopeCompliance($taskScope, $moduleContractInstance, [string]$candidatePath, [string[]]$ArchitectureContractPaths = @()) {
    if (Test-AnyGlobMatch $ArchitectureContractPaths $candidatePath) {
        if (-not $taskScope.architecture_change) {
            return [pscustomobject]@{ Path = $candidatePath; Verdict = "FAIL"; Reason = "ARCHITECTURE_CHANGE_NOT_ACKNOWLEDGED" }
        }
    }
    $hasWrite = @($taskScope.write | Where-Object { $_ }).Count -gt 0
    $ownership = Resolve-ModuleOwnership $moduleContractInstance $candidatePath
    if ($ownership -eq "SHARED") {
        if (Test-AnyGlobMatch $taskScope.shared $candidatePath) {
            return [pscustomobject]@{ Path = $candidatePath; Verdict = "ALLOWED"; Reason = "declared shared resource" }
        }
        return [pscustomobject]@{ Path = $candidatePath; Verdict = "FAIL"; Reason = "UNDECLARED_SHARED" }
    }
    if ($ownership -eq "UNOWNED" -or $ownership -eq "AMBIGUOUS") {
        # Module boundary alone cannot place this resource (file/resource patterns are needed
        # when the module boundary is not precise enough) - an explicit 'write' pattern is the
        # only way such a path can ever be granted.
        if ($hasWrite -and (Test-AnyGlobMatch $taskScope.write $candidatePath)) {
            return [pscustomobject]@{ Path = $candidatePath; Verdict = "ALLOWED"; Reason = "explicit write pattern (module boundary insufficient)" }
        }
        return [pscustomobject]@{ Path = $candidatePath; Verdict = "FAIL"; Reason = "OUT_OF_SCOPE ($ownership)" }
    }
    # $ownership is now a single module id.
    if (-not (@($taskScope.modules) -contains $ownership)) {
        # An explicit 'write' pattern can never stand in for declaring the module itself -
        # AC-5's own point is that scope expansion to a new module must be a declared,
        # mechanically distinct fact ('modules'), not something a write-pattern match can grant
        # by accident.
        return [pscustomobject]@{ Path = $candidatePath; Verdict = "FAIL"; Reason = "UNDECLARED_MODULE" }
    }
    if (-not $hasWrite) {
        # Module declared, no narrowing 'write' authored - AC-13's low-authoring-burden default:
        # the whole module's own paths (module-contract-v1) are the granted write surface.
        return [pscustomobject]@{ Path = $candidatePath; Verdict = "ALLOWED"; Reason = "declared module '$ownership'" }
    }
    # Module declared AND a 'write' pattern is present - 'write' now NARROWS the grant for this
    # module to exactly the declared patterns, it is not an additional grant on top of the
    # whole module (patterns are needed when the module boundary is not precise enough - once
    # authored, they are the precise boundary, not a superset add-on).
    if (Test-AnyGlobMatch $taskScope.write $candidatePath) {
        return [pscustomobject]@{ Path = $candidatePath; Verdict = "ALLOWED"; Reason = "explicit write pattern within declared module '$ownership'" }
    }
    return [pscustomobject]@{ Path = $candidatePath; Verdict = "FAIL"; Reason = "OUT_OF_SCOPE (narrowed below whole module '$ownership' by declared 'write')" }
}

Write-Case "AC-4: red/green canary - one allowed path, one forbidden path"

$allowedVerdict = Test-TaskScopeCompliance $valid $moduleContract "modules/billing/internal/x.ts"
Test-Case "valid.json: a path under the declared module's own paths is ALLOWED (green)" (
    $allowedVerdict.Verdict -eq "ALLOWED"
) "verdict: $($allowedVerdict.Verdict)/$($allowedVerdict.Reason)"

$forbiddenVerdict = Test-TaskScopeCompliance $valid $moduleContract "modules/core/api/thing.ts"
Test-Case "valid.json: a path owned by an UNDECLARED module is FAIL (red)" (
    $forbiddenVerdict.Verdict -eq "FAIL" -and $forbiddenVerdict.Reason -eq "UNDECLARED_MODULE"
) "verdict: $($forbiddenVerdict.Verdict)/$($forbiddenVerdict.Reason)"

Write-Case "AC-5: cross-module path - declared spans pass, undeclared expansion fails"

$crossOk1 = Test-TaskScopeCompliance $crossModule $moduleContract "modules/billing/internal/x.ts"
$crossOk2 = Test-TaskScopeCompliance $crossModule $moduleContract "modules/core/api/thing.ts"
Test-Case "cross-module-valid.json: both declared modules (billing, core) are ALLOWED" (
    $crossOk1.Verdict -eq "ALLOWED" -and $crossOk2.Verdict -eq "ALLOWED"
) "billing: $($crossOk1.Verdict); core: $($crossOk2.Verdict)"

# billing.json only declares 'billing' (not 'core') - the exact same 'core' path that passed
# under cross-module-valid.json above must FAIL here: this is the mechanical distinction AC-5
# asks for between a declared multi-module task and a silent, undeclared scope expansion.
$undeclaredExpansion = Test-TaskScopeCompliance $valid $moduleContract "modules/core/api/thing.ts"
Test-Case "valid.json (single-module 'billing'): the same path that passed under cross-module scope now FAILs as undeclared expansion" (
    $undeclaredExpansion.Verdict -eq "FAIL" -and $undeclaredExpansion.Reason -eq "UNDECLARED_MODULE"
) "verdict: $($undeclaredExpansion.Verdict)/$($undeclaredExpansion.Reason)"

Write-Case "AC-6: shared surface requires explicit declaration, primary_module ownership does not imply it"

$sharedOk = Test-TaskScopeCompliance $sharedDeclared $moduleContract "build.gradle"
Test-Case "shared-declared.json: declared shared resource 'build.gradle' is ALLOWED" (
    $sharedOk.Verdict -eq "ALLOWED"
) "verdict: $($sharedOk.Verdict)/$($sharedOk.Reason)"

$sharedUndeclared = Test-TaskScopeCompliance $valid $moduleContract "build.gradle"
Test-Case "valid.json (no 'shared' declared): the same shared resource FAILs as UNDECLARED_SHARED - 'billing' ownership grants no automatic right to it" (
    $sharedUndeclared.Verdict -eq "FAIL" -and $sharedUndeclared.Reason -eq "UNDECLARED_SHARED"
) "verdict: $($sharedUndeclared.Verdict)/$($sharedUndeclared.Reason)"

Write-Case "AC-13: low authoring burden - module-level declaration alone is enough for a whole-module diff"

# 'valid.json' declares no 'write' patterns at all, yet every resource module-contract-v1
# assigns to 'billing' still resolves ALLOWED purely from the module declaration - a normal
# single-module task never has to pre-list its own future changed files.
$wholeModuleOk1 = Test-TaskScopeCompliance $valid $moduleContract "modules/billing/api/y.ts"
$wholeModuleOk2 = Test-TaskScopeCompliance $valid $moduleContract "tests/billing/y.test.ts"
Test-Case "valid.json: two different resources under the declared module both resolve ALLOWED with zero 'write' patterns authored" (
    $wholeModuleOk1.Verdict -eq "ALLOWED" -and $wholeModuleOk2.Verdict -eq "ALLOWED"
) "1: $($wholeModuleOk1.Verdict); 2: $($wholeModuleOk2.Verdict)"

Write-Case "AC-13 (narrowing): an explicit 'write' pattern can narrow scope below the whole module"

$narrowOk = Test-TaskScopeCompliance $narrowWrite $moduleContract "tests/billing/y.test.ts"
$narrowFail = Test-TaskScopeCompliance $narrowWrite $moduleContract "modules/billing/internal/x.ts"
Test-Case "narrow-write.json: the explicitly declared write pattern is ALLOWED" (
    $narrowOk.Verdict -eq "ALLOWED"
) "verdict: $($narrowOk.Verdict)/$($narrowOk.Reason)"
Test-Case "narrow-write.json: a path inside the SAME module but outside the narrower 'write' pattern FAILs, not silently widened back to the whole module" (
    $narrowFail.Verdict -eq "FAIL" -and $narrowFail.Reason -like "OUT_OF_SCOPE (narrowed*"
) "verdict: $($narrowFail.Verdict)/$($narrowFail.Reason) - 'write' is a narrowing capability grant, not an alternate route back to whole-module ownership once declared"

Write-Case "AC-8: architecture-change hook - a consumer-named architecture-contract path requires explicit acknowledgement"

$archPaths = @("contracts/module-contract-v1.schema.json")
$archAckOk = Test-TaskScopeCompliance $archChange $moduleContract "contracts/module-contract-v1.schema.json" -ArchitectureContractPaths $archPaths
Test-Case "architecture-change.json: architecture_change=true allows a write to the consumer-named architecture-contract path" (
    $archAckOk.Verdict -eq "ALLOWED"
) "verdict: $($archAckOk.Verdict)/$($archAckOk.Reason)"

$archNoAck = Test-TaskScopeCompliance $valid $moduleContract "contracts/module-contract-v1.schema.json" -ArchitectureContractPaths $archPaths
Test-Case "valid.json (architecture_change omitted/false): the same architecture-contract path is FAILed, even though the schema field itself names no specific consumer label" (
    $archNoAck.Verdict -eq "FAIL" -and $archNoAck.Reason -eq "ARCHITECTURE_CHANGE_NOT_ACKNOWLEDGED"
) "verdict: $($archNoAck.Verdict)/$($archNoAck.Reason) - core Anwisa enforces only the acknowledgement fact; which label/approval a consumer additionally requires stays consumer-side policy"

Complete-Tests
