#Requires -Version 7
# Validator for a consumer's `.anwisa/factory.json`, format v2.
#
# Two layers, both mechanical - the format is checked by code, never by prose (AC-1):
#   1. Structure: Test-Json against contracts/factory-config-v2.schema.json.
#   2. Cross-field facts a JSON Schema cannot express:
#        - every requiredChecks id exists in scripts/gates.json;
#        - every pathRules[].checks id is in requiredChecks or is a productChecks id;
#        - a productChecks id never collides with an anwisa check id;
#        - ids are unique inside pathRules, productChecks, machineResources, evidence;
#        - a domainLabels name never shadows a label of scripts/label-dictionary.json;
#        - domainLabels[].requiresResource names a declared machineResources id;
#        - evidence[].requiredForLabels names declared domainLabels;
#        - every baselines key and every checkClasses key is in requiredChecks;
#        - a glob uses `**` only as a whole path segment;
#        - ciHosts (AC-4): host ids and runner names are unique, a runner names a declared host,
#          every workflow lane label is carried by some runner; with a repo root (default: the
#          parent of a `.anwisa/` directory) also: addressFile exists, each declared workflow's
#          real `runs-on` lists equal the declared labels, and no workflow with a `runs-on`
#          list is left undeclared.
#        - every ownedWorkflows entry is a generated workflow (scripts/onboard/generated-workflows.json)
#          and, with a repo root, exists;
#        - privateRunners, the form of a manifest whose runner inventory lives in a
#          private ops repository: opsRepo is not the repository itself, and with a repo root every
#          workflow's runs-on names `self-hosted` or one of its labels (no GitHub-hosted runner).
#   Warnings (exit stays 0): empty requiredChecks; a requiredChecks id that no pathRule mentions
#   (it then runs only through the fallback "no rule matched -> run everything").
#
# Usage:
#   pwsh -File scripts/factory-config-check.ps1 -ConfigPath <path to factory.json> [-ConsumerRoot <repo root>]
# Exit codes: 0 valid, 1 invalid (findings printed), 2 usage error (missing file, unreadable JSON).
#
# Read-only: never writes anything. Dot-sourcing this file defines Test-FactoryConfig without
# running the CLI (used by scripts/tests/factory-config-check.tests.ps1 and by
# scripts/factory-config-dryrun.ps1).
[CmdletBinding()]
param(
    [string]$ConfigPath,
    # Not named RepoRoot: test files dot-source this script and own $script:RepoRoot.
    [string]$ConsumerRoot,
    [string]$SchemaPath,
    [string]$GatesPath,
    [string]$LabelDictionaryPath
)

$ErrorActionPreference = 'Stop'

function Get-FactoryConfigDefaultPath([string]$Name) {
    $scriptsDir = Split-Path -Parent $PSCommandPath
    switch ($Name) {
        'schema' { return Join-Path (Split-Path -Parent $scriptsDir) 'contracts/factory-config-v2.schema.json' }
        'gates'  { return Join-Path $scriptsDir 'gates.json' }
        'labels' { return Join-Path $scriptsDir 'label-dictionary.json' }
    }
}

# Checks whose script takes a baseline file (-BaselinePath). A baselines entry for any other check
# would be silently ignored, so the validator rejects it.
$script:BaselineCapableChecks = @('link-check', 'function-duplication-check')

function Test-FactoryConfigGlob([string]$Glob) {
    # `**` is legal only as a complete segment: `a/**/b`, `**/x`, `a/**`. `a**b` is a typo.
    foreach ($segment in ($Glob -split '/')) {
        if ($segment.Contains('**') -and $segment -ne '**') { return $false }
    }
    return $true
}

# The runs-on values of one workflow file's job lines, comments stripped. A value in the public-CI
# switch form (lib/hosted-runners.ps1) is replaced by its fallback branch: the lane a
# job takes in every repository but the public one.
function Get-WorkflowRunsOnValues([string]$Path) {
    foreach ($line in (Get-Content -LiteralPath $Path)) {
        if ($line -match '^\s+runs-on:(?<value>.*)$') {
            ConvertTo-SelfHostedRunsOn (($Matches.value -replace '\s+#.*$', '').Trim())
        }
    }
}

# The distinct `runs-on: [a, b]` label sets of one workflow file, each as a sorted lower-case
# array. Only the inline-array form is read (every anwisa workflow uses it, directly or as the
# switch's fallback); a line inside a comment never matches because the pattern is anchored at the
# start of the line.
function Get-WorkflowRunsOn([string]$Path) {
    $sets = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($value in @(Get-WorkflowRunsOnValues $Path)) {
        if ($value -match '^\[(?<labels>[^\]]*)\]$') {
            $labels = @($Matches.labels -split ',' | ForEach-Object { $_.Trim().Trim('"', "'").ToLowerInvariant() } | Where-Object { $_ } | Sort-Object)
            [void]$sets.Add($labels -join ',')
        }
    }
    return @($sets)
}

# Runs-on values that Get-WorkflowRunsOn cannot read (scalar, block list, expression).
# Such a line would let a workflow escape the lane check, so it is reported as an error.
function Get-WorkflowUnsupportedRunsOn([string]$Path) {
    return @(Get-WorkflowRunsOnValues $Path | Where-Object { $_ -notmatch '^\[[^\]]*\]$' })
}

# Get-WorkflowHostedRunsOn lives in lib/hosted-runners.ps1, shared with the
# hosted-runner-check gate: owner rule, no GitHub-hosted compute, temporary or not.
. "$PSScriptRoot/lib/hosted-runners.ps1"

# Pipeline onboarding rules: every repository of the pipeline has at least one
# runner in ciHosts.runners before its first PR, and no workflow of the repo root is GitHub-hosted.
function Test-FactoryConfigPipelineRunners {
    param($Config, [string]$RepoRoot)
    $errs = [System.Collections.Generic.List[string]]::new()
    $repos = @(@($Config.targetRepo) + @($Config.ciHosts.repos) | Where-Object { $_ } | Select-Object -Unique)
    $withRunner = @($Config.ciHosts.runners | ForEach-Object { $_.repo })
    foreach ($repo in $repos) {
        if ($withRunner -notcontains $repo) { $errs.Add("ciHosts: repository '$repo' has no runner in ciHosts.runners (register the VPS runners and record them before its first PR; GitHub-hosted is forbidden)") }
    }
    if ($RepoRoot) {
        $wfDir = Join-Path $RepoRoot '.github/workflows'
        $declaredLabels = @($Config.ciHosts.runners | Where-Object { $_ } | ForEach-Object { $_.labels } | Where-Object { $_ })
        if (Test-Path -LiteralPath $wfDir) {
            foreach ($f in @(Get-ChildItem -LiteralPath $wfDir -File | Where-Object { $_.Extension -in '.yml', '.yaml' })) {
                foreach ($h in @(Get-WorkflowHostedRunsOn $f.FullName $declaredLabels)) {
                    $errs.Add("ciHosts: '.github/workflows/$($f.Name)' may run on a GitHub-hosted runner ($h); only the VPS runners of ciHosts.runners are allowed")
                }
            }
        }
    }
    return @($errs)
}

# Checks of the ciHosts section. Returns error strings. Without -RepoRoot only
# the internal consistency is checked; with it the section is also compared with the real files.
function Test-FactoryConfigCiHosts {
    param([Parameter(Mandatory)]$CiHosts, [string]$RepoRoot)
    $errs = [System.Collections.Generic.List[string]]::new()
    $hostIds = @($CiHosts.hosts | ForEach-Object { $_.id })
    foreach ($dup in @($hostIds | Group-Object | Where-Object { $_.Count -gt 1 })) { $errs.Add("ciHosts.hosts: duplicate id '$($dup.Name)'") }
    $names = @($CiHosts.runners | ForEach-Object { $_.name })
    foreach ($dup in @($names | Group-Object | Where-Object { $_.Count -gt 1 })) { $errs.Add("ciHosts.runners: duplicate name '$($dup.Name)'") }
    foreach ($r in @($CiHosts.runners)) {
        if ($hostIds -notcontains $r.host) { $errs.Add("ciHosts.runners '$($r.name)': host '$($r.host)' is not a declared hosts id") }
    }
    $heavy = @($CiHosts.heavyLabels | ForEach-Object { ([string]$_).ToLowerInvariant() })
    foreach ($h in @($CiHosts.hosts | Where-Object { $null -ne $_.heavyCeiling })) {
        $n = @(@($CiHosts.runners) | Where-Object { $_.host -eq $h.id -and @(@($_.labels) | Where-Object { $heavy -contains ([string]$_).ToLowerInvariant() }).Count -gt 0 }).Count
        if ($n -gt [int]$h.heavyCeiling) { $errs.Add("ciHosts.hosts '$($h.id)': $n runner(s) carry a heavy label but heavyCeiling is $($h.heavyCeiling)") }
    }
    $carried = @($CiHosts.runners | ForEach-Object { $_.labels } | ForEach-Object { $_.ToLowerInvariant() })
    $lanes = @($CiHosts.workflowLanes)
    foreach ($dup in @($lanes | ForEach-Object { $_.workflow } | Group-Object | Where-Object { $_.Count -gt 1 })) { $errs.Add("ciHosts.workflowLanes: duplicate workflow '$($dup.Name)'") }
    foreach ($lane in $lanes) {
        foreach ($label in @($lane.runsOn)) {
            if ($carried -notcontains $label.ToLowerInvariant()) { $errs.Add("ciHosts.workflowLanes '$($lane.workflow)': no runner carries label '$label'") }
        }
    }
    if ($RepoRoot) {
        foreach ($h in @($CiHosts.hosts)) {
            if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot $h.addressFile))) { $errs.Add("ciHosts.hosts '$($h.id)': addressFile '$($h.addressFile)' does not exist") }
        }
        foreach ($lane in $lanes) {
            $file = Join-Path $RepoRoot $lane.workflow
            if (-not (Test-Path -LiteralPath $file)) { $errs.Add("ciHosts.workflowLanes: workflow '$($lane.workflow)' does not exist"); continue }
            if ($lane.expression) {
                # An expression runs-on (verify.yml's expedite routing) cannot be parsed into a label set;
                # every declared label must appear as a quoted literal in it.
                $exprLines = @(Get-WorkflowUnsupportedRunsOn $file)
                if ($exprLines.Count -eq 0) { $errs.Add("ciHosts.workflowLanes '$($lane.workflow)': declared as expression but the file has no runs-on expression") }
                foreach ($label in @($lane.runsOn)) {
                    if (-not ($exprLines | Where-Object { $_.Contains("'$label'") })) { $errs.Add("ciHosts.workflowLanes '$($lane.workflow)': runs-on expression does not mention label '$label'") }
                }
                continue
            }
            $declared = (@($lane.runsOn | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object)) -join ','
            $actual = @(Get-WorkflowRunsOn $file)
            if ($actual.Count -eq 0) { $errs.Add("ciHosts.workflowLanes '$($lane.workflow)': the file has no inline runs-on list") }
            foreach ($set in $actual) {
                if ($set -ne $declared) { $errs.Add("ciHosts.workflowLanes '$($lane.workflow)': file runs on [$set] but the section says [$declared]") }
            }
        }
        $declaredFiles = @($lanes | ForEach-Object { $_.workflow })
        $wfDir = Join-Path $RepoRoot '.github/workflows'
        if (Test-Path -LiteralPath $wfDir) {
            foreach ($f in @(Get-ChildItem -LiteralPath $wfDir -File | Where-Object { $_.Extension -in '.yml', '.yaml' })) {
                $rel = ".github/workflows/$($f.Name)"
                $isExpressionLane = @($lanes | Where-Object { $_.workflow -eq $rel -and $_.expression }).Count -gt 0
                foreach ($u in @(Get-WorkflowUnsupportedRunsOn $f.FullName)) {
                    if ($isExpressionLane) { continue }
                    $errs.Add("ciHosts.workflowLanes: '$rel' has an unsupported runs-on form ($u); use an inline list like [verify]")
                }
                if ($declaredFiles -notcontains $rel -and @(Get-WorkflowRunsOn $f.FullName).Count -gt 0) {
                    $errs.Add("ciHosts.workflowLanes: '$rel' has a runs-on list but is not declared")
                }
            }
        }
    }
    return @($errs)
}

# Checks of the privateRunners section: the manifest's runner inventory is private
# ops data in another repository (ADR-014), so only the workflows can be judged here, against the
# declared labels. Hosts, runners and lanes are checked in the ops repository.
function Test-FactoryConfigPrivateRunners {
    param($Config, [string]$RepoRoot)
    $errs = [System.Collections.Generic.List[string]]::new()
    $private = $Config.privateRunners
    if ($private.opsRepo -eq $Config.targetRepo) { $errs.Add("privateRunners: opsRepo '$($private.opsRepo)' is the repository itself; the inventory belongs in ciHosts or in a separate private repository") }
    foreach ($label in @($private.labels | Where-Object { $_ -match '(?i)^(ubuntu|macos|windows)-' })) {
        $errs.Add("privateRunners.labels: '$label' is a GitHub-hosted label")
    }
    if ($RepoRoot) {
        $wfDir = Join-Path $RepoRoot '.github/workflows'
        if (Test-Path -LiteralPath $wfDir) {
            foreach ($f in @(Get-ChildItem -LiteralPath $wfDir -File | Where-Object { $_.Extension -in '.yml', '.yaml' })) {
                foreach ($h in @(Get-WorkflowHostedRunsOn $f.FullName @($private.labels))) {
                    $errs.Add("privateRunners: '.github/workflows/$($f.Name)' may run on a GitHub-hosted runner ($h); only self-hosted runners with the declared labels are allowed")
                }
            }
        }
    }
    return @($errs)
}

# Returns [pscustomobject]@{ Valid; Errors[]; Warnings[] }. $Json is the raw file text.
# -RepoRoot (optional) lets the ciHosts checks read the real workflow and address files.
function Test-FactoryConfig {
    param(
        [Parameter(Mandatory)][string]$Json,
        [string]$RepoRoot,
        [string]$SchemaPath,
        [string]$GatesPath,
        [string]$LabelDictionaryPath
    )
    if (-not $SchemaPath) { $SchemaPath = Get-FactoryConfigDefaultPath 'schema' }
    if (-not $GatesPath) { $GatesPath = Get-FactoryConfigDefaultPath 'gates' }
    if (-not $LabelDictionaryPath) { $LabelDictionaryPath = Get-FactoryConfigDefaultPath 'labels' }

    $errors = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()

    $structural = $false
    try {
        $structural = Test-Json -Json $Json -SchemaFile $SchemaPath -ErrorAction SilentlyContinue -ErrorVariable schemaErr
    }
    catch { $schemaErr = @($_) }
    if (-not $structural) {
        $detail = @($schemaErr | ForEach-Object { $_.ToString() }) -join '; '
        if (-not $detail) { $detail = 'not valid JSON or does not match the schema' }
        $errors.Add("schema: $detail")
        return [pscustomobject]@{ Valid = $false; Errors = @($errors); Warnings = @($warnings) }
    }

    $cfg = $Json | ConvertFrom-Json
    $gateIds = @((Get-Content -LiteralPath $GatesPath -Raw | ConvertFrom-Json).gates | ForEach-Object { $_.id })
    $anwisaLabels = @((Get-Content -LiteralPath $LabelDictionaryPath -Raw | ConvertFrom-Json).labels | ForEach-Object { $_.label })

    $required = @($cfg.requiredChecks)
    $productIds = @($cfg.productChecks | Where-Object { $_ } | ForEach-Object { $_.id })

    foreach ($id in $required) {
        if ($gateIds -notcontains $id) { $errors.Add("requiredChecks: '$id' is not an anwisa check id (scripts/gates.json)") }
    }
    foreach ($id in $productIds) {
        if ($gateIds -contains $id) { $errors.Add("productChecks: '$id' collides with an anwisa check id") }
        if ($required -contains $id) { $errors.Add("productChecks: '$id' is also listed in requiredChecks") }
    }

    foreach ($section in 'pathRules', 'productChecks', 'machineResources', 'evidence') {
        $ids = @($cfg.$section | Where-Object { $_ } | ForEach-Object { $_.id })
        foreach ($dup in @($ids | Group-Object | Where-Object { $_.Count -gt 1 })) {
            $errors.Add("${section}: duplicate id '$($dup.Name)'")
        }
    }

    $known = @($required) + @($productIds)
    $mentioned = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($rule in @($cfg.pathRules | Where-Object { $_ })) {
        foreach ($id in @($rule.checks)) {
            [void]$mentioned.Add($id)
            if ($known -notcontains $id) { $errors.Add("pathRules '$($rule.id)': check '$id' is neither in requiredChecks nor a productChecks id") }
        }
        foreach ($g in @($rule.paths)) {
            if (-not (Test-FactoryConfigGlob $g)) { $errors.Add("pathRules '$($rule.id)': glob '$g' uses ** inside a segment") }
        }
    }
    if ($cfg.baselines) {
        foreach ($key in @($cfg.baselines.PSObject.Properties.Name | Where-Object { $_ })) {
            if ($required -notcontains $key) { $errors.Add("baselines: '$key' is not in requiredChecks") }
            elseif ($script:BaselineCapableChecks -notcontains $key) { $errors.Add("baselines: check '$key' has no baseline mechanism (only $($script:BaselineCapableChecks -join ', ') take one)") }
        }
    }
    if ($cfg.checkClasses) {
        foreach ($key in @($cfg.checkClasses.PSObject.Properties.Name | Where-Object { $_ })) {
            if ($required -notcontains $key) { $errors.Add("checkClasses: '$key' is not in requiredChecks") }
        }
        # One class per required check: a map that can drift from requiredChecks is a second registry.
        $classed = @($cfg.checkClasses.PSObject.Properties.Name)
        foreach ($check in $required) {
            if ($classed -notcontains $check) { $errors.Add("checkClasses: required check '$check' has no class") }
        }
    }
    foreach ($ev in @($cfg.evidence | Where-Object { $_ })) {
        if (-not (Test-FactoryConfigGlob $ev.path)) { $errors.Add("evidence '$($ev.id)': glob '$($ev.path)' uses ** inside a segment") }
    }

    $domainNames = @($cfg.domainLabels | Where-Object { $_ } | ForEach-Object { $_.name })
    foreach ($dup in @($domainNames | Group-Object | Where-Object { $_.Count -gt 1 })) {
        $errors.Add("domainLabels: duplicate name '$($dup.Name)'")
    }
    foreach ($name in $domainNames) {
        if ($anwisaLabels -contains $name) { $errors.Add("domainLabels: '$name' redefines an anwisa label (scripts/label-dictionary.json)") }
    }
    $resourceIds = @($cfg.machineResources | Where-Object { $_ } | ForEach-Object { $_.id })
    foreach ($label in @($cfg.domainLabels | Where-Object { $_ })) {
        if ($label.requiresResource -and $resourceIds -notcontains $label.requiresResource) {
            $errors.Add("domainLabels '$($label.name)': requiresResource '$($label.requiresResource)' is not a declared machineResources id")
        }
    }
    foreach ($ev in @($cfg.evidence | Where-Object { $_ })) {
        foreach ($l in @($ev.requiredForLabels | Where-Object { $_ })) {
            if ($domainNames -notcontains $l) { $errors.Add("evidence '$($ev.id)': requiredForLabels '$l' is not a declared domainLabels name") }
        }
    }

    $generated = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'onboard/generated-workflows.json') -Raw | ConvertFrom-Json).workflows)
    foreach ($path in @($cfg.ownedWorkflows | Where-Object { $null -ne $_ })) {
        if ($generated -cnotcontains $path) { $errors.Add("ownedWorkflows: '$path' is not a generated workflow (generated: $($generated -join ', '))") }
        elseif ($RepoRoot -and -not (Test-Path -LiteralPath (Join-Path $RepoRoot $path) -PathType Leaf)) { $errors.Add("ownedWorkflows: '$path' does not exist") }
    }

    if ($cfg.ciHosts -and $cfg.privateRunners) { $errors.Add("privateRunners: declared together with ciHosts; keep the inventory in one place") }
    elseif ($cfg.ciHosts) {
        foreach ($msg in (Test-FactoryConfigCiHosts -CiHosts $cfg.ciHosts -RepoRoot $RepoRoot)) { $errors.Add($msg) }
        foreach ($msg in (Test-FactoryConfigPipelineRunners -Config $cfg -RepoRoot $RepoRoot)) { $errors.Add($msg) }
    }
    elseif ($cfg.privateRunners) {
        foreach ($msg in (Test-FactoryConfigPrivateRunners -Config $cfg -RepoRoot $RepoRoot)) { $errors.Add($msg) }
    }
    else { $errors.Add("ciHosts: missing; the VPS runners of '$($cfg.targetRepo)' must be registered and recorded in ciHosts.runners (or, for a private inventory, privateRunners) before its first PR (GitHub-hosted is forbidden)") }

    if ($required.Count -eq 0) { $warnings.Add('requiredChecks is empty: no anwisa check is required (allowed only while onboarding)') }
    foreach ($id in $required) {
        if (-not $mentioned.Contains($id) -and @($cfg.pathRules | Where-Object { $_ }).Count -gt 0) {
            $warnings.Add("requiredChecks '$id' is in no pathRule: it runs only through the fallback (no rule matched -> run everything)")
        }
    }

    return [pscustomobject]@{ Valid = ($errors.Count -eq 0); Errors = @($errors); Warnings = @($warnings) }
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $ConfigPath) { Write-Host 'usage: factory-config-check.ps1 -ConfigPath <.anwisa/factory.json>'; exit 2 }
    if (-not (Test-Path -LiteralPath $ConfigPath)) { Write-Host "config not found: $ConfigPath"; exit 2 }
    $text = Get-Content -LiteralPath $ConfigPath -Raw
    # A config at <root>/.anwisa/factory.json is checked against that root unless -ConsumerRoot says otherwise.
    if (-not $ConsumerRoot) {
        $configDir = Split-Path -Parent (Resolve-Path -LiteralPath $ConfigPath).Path
        if ((Split-Path -Leaf $configDir) -eq '.anwisa') { $ConsumerRoot = Split-Path -Parent $configDir }
    }
    $result = Test-FactoryConfig -Json $text -RepoRoot $ConsumerRoot -SchemaPath $SchemaPath -GatesPath $GatesPath -LabelDictionaryPath $LabelDictionaryPath
    Write-Host "== Factory config v2 check: $ConfigPath"
    foreach ($w in $result.Warnings) { Write-Host "warning: $w" -ForegroundColor Yellow }
    foreach ($e in $result.Errors) { Write-Host "error: $e" -ForegroundColor Red }
    if ($result.Valid) { Write-Host 'ok: factory config is valid'; exit 0 }
    Write-Host "FAIL: $($result.Errors.Count) finding(s)"; exit 1
}
