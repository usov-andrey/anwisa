#Requires -Version 7
# Consumer onboarding and deterministic pin artifacts (ADR-007).
# Full onboarding converges labels, protection and generated files from the consumer checkout.
# -GenerateOnly preserves the manifest, changes its pin and renders the thin workflow offline.
# The installation watchdog owns PR creation and conditional squash merging; no Actions bump
# workflow or repository-level auto-merge setting is generated. See scripts/anwisa/mac/README.md.

[CmdletBinding()]
param(
    # owner/repo of the consumer being onboarded. Required - checked at runtime inside
    # Invoke-OnboardMain, not declared [Parameter(Mandatory)] here: a top-level Mandatory
    # parameter blocks a bare dot-source (as scripts/tests/onboard.tests.ps1 performs, to reach
    # every function below without a top-level run) on a non-interactive host, which has no
    # prompt to answer. This script never guesses a target, and never loops over more than one
    # (ADR "Invariant: the arrow never reverses").
    [string]$TargetRepo,

    # Local checkout of the TARGET repository - files below are written here, never inside this
    # anwisa checkout. Defaults to the current directory, matching Decision item 4's own
    # invocation shape ("run by a human, from the consumer's own checkout").
    [string]$TargetPath = ".",

    # The anwisa repository this mechanism pins to. Never equal to -TargetRepo (checked below) -
    # this script has no self-onboarding mode.
    [string]$AnwisaRepo,

    # Commit SHA to pin (Decision item 1: "always a commit SHA, never a tag or branch"). Defaults
    # to this anwisa checkout's own current HEAD.
    [string]$Pin,

    # Root of the anwisa checkout onboard.ps1 itself lives in. Defaults to this script's own
    # repo root - overridable so scripts/tests/onboard.tests.ps1 can point it at a fixture.
    [string]$AnwisaRoot = (Split-Path -Parent $PSScriptRoot),

    # PR-level gates wired into the generated thin workflow and added to required branch
    # protection contexts. The default is the API-only, consumer-portable linked-issue gate
    # rather than all ADR-007 names (the milestone gate was removed).
    [string[]]$PrGateSet = @("linked-issue"),

    # Tree-reading gates wired in. Only gates that take -RepoRoot are generated (a tree gate must
    # judge the consumer's own checkout, never anwisa@pin's tree); the default is the hosted-runner gate every consumer gets.
    [string[]]$TreeGateSet = @("hosted-runner-check"),

    [int]$MaxPinAgeDays = 14,

    [string]$ProjectId,

    [string]$SecretName = "ANWISA_READ_PAT",

    [string]$GhPath,

    # The account the loop's reviewer posts verdicts as (scripts/gh-reviewer.ps1
    # -ExpectedLogin): onboarding checks, read-only, that it has write on -TargetRepo.
    # Required except with -GenerateOnly; there is no built-in account.
    [string]$ReviewerLogin,

    # Test seams for the environment-floor conformance check (ADR-007 AC-1) - see this file's
    # header, "TEST SEAMS".
    [string]$PwshVersionOverride,
    [string]$GitVersionOverride,
    [string]$GhVersionOverride,

    # Offline, deterministic artifact generation for explicit pin updates.
    # No label, protection, secret or reviewer API reads/writes; preserve the existing manifest.
    [switch]$GenerateOnly,

    # Runs every conformance check this file knows about (environment floor,
    # generated-file forbidden-pattern self-check, the preventive auto-merge guard, the pin-age
    # check) against an ALREADY-onboarded -TargetPath and reports, without writing or touching
    # any file. Useful to re-verify an existing onboarding without risking a rewrite - requires
    # -TargetPath to already carry .anwisa/factory.json from a prior real run.
    [switch]$ConformanceOnly,

    [ValidateSet('app')]
    [string]$AnwisaAccess
)

$ErrorActionPreference = "Stop"

# This dot-source of scripts/lib/proc.ps1 (now split into gh-encoding.ps1 /
# ports.ps1 / process-tree.ps1) was dead - this file defines and uses its own
# Resolve-GhExe/Invoke-Gh below and calls no function that any of the three modules provide.
# Removed rather than pointed at a new home, since a redundant dot-source is exactly the kind
# of thing that made 71 call sites hard to audit in the first place.

# ------------------------------------------------------------------------------------------
# Tool resolution and the mockable gh wrapper (Invoke-Gh / Resolve-GhExe - stdout/stderr split).
# ------------------------------------------------------------------------------------------

function Resolve-GhExe([string]$GhPath) {
    if ($GhPath) { return $GhPath }
    $cmd = Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "'gh' was not found on PATH. Install the GitHub CLI - onboarding needs it for branch protection, labels and the secret check."
}

function Invoke-Gh {
    param([string[]]$GhArgs)
    $ErrorActionPreference = "Continue"
    $global:LASTEXITCODE = $null
    try {
        $out = & $script:GhExe @GhArgs 2>&1
    }
    catch {
        throw "Invoke-Gh: '$script:GhExe' raised a terminating error before returning an exit code: $($_.Exception.Message)"
    }
    $code = $LASTEXITCODE
    if ($null -eq $code) {
        throw "'$script:GhExe' produced no exit code - the launch itself likely failed: $($out -join "`n")"
    }
    $stdoutLines = @($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })
    $stderrLines = @($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() })
    return [pscustomobject]@{
        ExitCode = $code
        Output   = ($stdoutLines -join "`n")
        StdErr   = ($stderrLines -join "`n")
    }
}

# ------------------------------------------------------------------------------------------
# Environment floor (ADR-007 AC-1, "Onboarding time"): pwsh 7, git >= 2.55.0 (a live-probed
# checkout floor), gh >= 2.96.0.
# This is the ONBOARDING MACHINE's floor only; the generated anwisa-gates.yml runner check has
# its own git floor, 2.43.0 (Ubuntu 24.04 apt, no gate script calls newer git).
# Blocks onboarding outright - not a warning - the same "converge or refuse" shape Decision
# item 4 already gives the manifest/label/branch-protection checks.
# ------------------------------------------------------------------------------------------

$script:OnboardFloor = @{
    pwsh = [version]"7.0.0"
    git  = [version]"2.55.0"
    gh   = [version]"2.96.0"
}

function Get-VersionFromString([string]$Text) {
    if (-not $Text) { return $null }
    if ($Text -match '(\d+\.\d+\.\d+)') { return [version]$Matches[1] }
    if ($Text -match '(\d+\.\d+)') { return [version]"$($Matches[1]).0" }
    return $null
}

function Test-OnboardEnvironmentFloor {
    param(
        [string]$PwshVersionOverride,
        [string]$GitVersionOverride,
        [string]$GhVersionOverride,
        [string]$GhExe
    )
    $findings = [System.Collections.Generic.List[string]]::new()

    $pwshRaw = if ($PwshVersionOverride) { $PwshVersionOverride } else { $PSVersionTable.PSVersion.ToString() }
    $pwshVer = if ($PwshVersionOverride) { Get-VersionFromString $PwshVersionOverride } else { $PSVersionTable.PSVersion }
    if (-not $pwshVer -or $pwshVer -lt $script:OnboardFloor.pwsh) {
        $findings.Add("pwsh $($script:OnboardFloor.pwsh)+ required, found '$pwshRaw'")
    }

    $gitRaw = if ($GitVersionOverride) { $GitVersionOverride } else {
        try { (& git --version 2>&1 | Out-String).Trim() } catch { "" }
    }
    $gitVer = Get-VersionFromString $gitRaw
    if (-not $gitVer -or $gitVer -lt $script:OnboardFloor.git) {
        $findings.Add("git $($script:OnboardFloor.git)+ required, found '$gitRaw'")
    }

    $ghRaw = if ($GhVersionOverride) { $GhVersionOverride } else {
        try { (& $GhExe --version 2>&1 | Out-String).Trim() } catch { "" }
    }
    $ghVer = Get-VersionFromString $ghRaw
    if (-not $ghVer -or $ghVer -lt $script:OnboardFloor.gh) {
        $findings.Add("gh $($script:OnboardFloor.gh)+ required, found '$ghRaw'")
    }

    return [pscustomobject]@{
        Pass     = ($findings.Count -eq 0)
        Findings = @($findings)
    }
}

# Consumer workflows execute gates; only the installation channel may merge pin PRs.
$script:ForbiddenAutoMergeMarkers = @(
    "gh pr merge",
    "--auto",
    "auto_merge",
    "allow_auto_merge",
    "enablePullRequestAutoMerge"
)

# The marker scan itself is shared between two very
# different callers - Test-OnboardNoForbiddenAutoMerge (below, THROWS: a freshly generated
# template containing one of these markers is a bug in this generator, never acceptable) and
# Test-OnDiskAutoMergeGuard (further down, REPORTS: a human editing the file this generator
# already wrote is exactly the "nothing notices a consumer later overriding by hand" gap
# ADR-007 Decision item 3 names, and -ConformanceOnly's whole job is to notice it, not throw
# on someone else's repository).
function Find-ForbiddenAutoMergeMarkers {
    param([string]$Content)
    # Comment lines (YAML '#') are excluded before matching - this generator's OWN comments
    # explain the prohibition using the forbidden words by name (e.g. "do not add
    # `gh pr merge --auto`"), which must not trip this check; only executable YAML/bash content
    # (a real `run:` step, a real `uses:`/`with:` block) is a genuine finding.
    $codeLines = @($Content -split "`n" | Where-Object { $_.TrimStart() -notlike '#*' })
    $normalized = ($codeLines -join ' ') -replace '\s+', ' '
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($marker in $script:ForbiddenAutoMergeMarkers) {
        $normalizedMarker = $marker -replace '\s+', ' '
        if ($normalized -match [regex]::Escape($normalizedMarker)) {
            $found.Add($marker)
        }
    }
    return @($found)
}

function Test-OnboardNoForbiddenAutoMerge {
    param([string]$Content, [string]$Label)
    $found = Find-ForbiddenAutoMergeMarkers -Content $Content
    if ($found.Count -gt 0) {
        throw "onboard.ps1 self-check failed: generated $Label contains a forbidden auto-merge marker ('$($found[0])') outside a comment - ADR-007 Decision item 3 permits merging only through the guarded installation channel. This is a template bug, not a runtime finding - fix the generator, never suppress this check."
    }
}

# Inspect on-disk consumer workflows too; a post-generation hand edit must red conformance.
function Test-OnDiskAutoMergeGuard {
    param([string]$TargetPath)
    $findings = [System.Collections.Generic.List[string]]::new()
    $candidates = @(
        @{ Path = (Join-Path $TargetPath ".github/workflows/anwisa-gates.yml"); Label = "anwisa-gates.yml" }
        @{ Path = (Join-Path $TargetPath ".github/workflows/anwisa-pin-bump.yml"); Label = "anwisa-pin-bump.yml" }
    )
    foreach ($c in $candidates) {
        if (-not (Test-Path -LiteralPath $c.Path)) { continue }
        $content = Get-Content -LiteralPath $c.Path -Raw
        $found = Find-ForbiddenAutoMergeMarkers -Content $content
        foreach ($marker in $found) {
            $findings.Add("$($c.Label) on disk at '$($c.Path)' contains a forbidden auto-merge marker ('$marker') outside a comment - consumer workflows may not merge outside the guarded installation channel (ADR-007 Decision item 3); revert this file to what onboard.ps1 generates")
        }
    }
    return [pscustomobject]@{ Pass = ($findings.Count -eq 0); Findings = @($findings) }
}

# ------------------------------------------------------------------------------------------
# Pin resolution (Decision item 1: "always a commit SHA, never a tag or branch").
# ------------------------------------------------------------------------------------------

function Resolve-AnwisaPin {
    param([string]$Pin, [string]$AnwisaRoot)
    if ($Pin) { return $Pin.Trim() }
    Push-Location $AnwisaRoot
    try {
        $sha = (& git rev-parse HEAD 2>$null | Out-String).Trim()
    }
    finally { Pop-Location }
    if (-not $sha) {
        throw "Could not resolve a pin: -Pin was not given and 'git rev-parse HEAD' in '$AnwisaRoot' returned nothing."
    }
    return $sha
}

function Get-DefaultProjectId([string]$TargetRepo) {
    return ($TargetRepo -replace '[^a-zA-Z0-9_.-]', '-').ToLowerInvariant()
}

# ------------------------------------------------------------------------------------------
# .anwisa/factory.json (Decision item 1). Read-merge-write: unrecognized existing top-level
# keys survive a re-run untouched, so a future field this script does not yet manage is never
# silently dropped by a later onboarding run.
# ------------------------------------------------------------------------------------------

function ConvertTo-OrderedHashtable {
    param($InputObject)
    $h = [ordered]@{}
    if ($null -ne $InputObject) {
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = $p.Value }
    }
    return $h
}

function New-FactoryManifestContent {
    param(
        [string]$ExistingJson,
        [string]$TargetRepo,
        [string]$AnwisaRepo,
        [string]$Pin,
        [int]$MaxPinAgeDays,
        [string]$ProjectId,
        [string[]]$PrGateSet,
        [string[]]$TreeGateSet,
        [string]$SecretName,
        $Access
    )
    $existing = $null
    if ($ExistingJson -and $ExistingJson.Trim()) {
        try { $existing = $ExistingJson | ConvertFrom-Json } catch { $existing = $null }
    }
    $h = ConvertTo-OrderedHashtable $existing
    $h["schemaVersion"] = 1
    $h["targetRepo"] = $TargetRepo
    $h["anwisaRepo"] = $AnwisaRepo
    $h["pin"] = $Pin
    $h["maxPinAgeDays"] = $MaxPinAgeDays
    $h["projectId"] = $ProjectId
    $h["gateSets"] = ConvertTo-OrderedHashtable $existing.gateSets
    $h["gateSets"]["prGates"] = @($PrGateSet)
    $h["gateSets"]["treeGates"] = @($TreeGateSet)
    $h["secretName"] = $SecretName
    if ($Access) { $h["anwisaAccess"] = $Access }
    $h["onboardedBy"] = "scripts/onboard.ps1 (ADR-007 Decision item 4)"
    if ($Access -and ($h | ConvertTo-Json -Depth 8) -ceq ($existing | ConvertTo-Json -Depth 8)) {
        return $ExistingJson
    }
    $h["lastOnboardRunUtc"] = (Get-Date).ToUniversalTime().ToString("o")
    return ($h | ConvertTo-Json -Depth 8)
}

# ------------------------------------------------------------------------------------------
# Thin workflow generation (Decision item 2). Deliberately thin: checkout, invoke anwisa's own
# unmodified gate scripts, publish the verdict - no gate logic lives in the generated file
# (same posture .github/workflows/pr-gates.yml and verify.yml already hold in THIS repository,
# gate-canon.md Rule 1).
# ------------------------------------------------------------------------------------------

# A Windows checkout can give the YAML templates CRLF line endings. Render with LF
# so the emitted workflows and their shell blocks are consistent across checkouts.
function ConvertTo-UnixNewlines {
    param([string]$Text)
    return $Text.Replace("`r`n", "`n").Replace("`r", "`n")
}

function New-AnwisaAppTokenStep {
    param([string]$AnwisaRepo, $Access)
    if ($null -eq $Access) { return '' }
    if ($Access.mode -cne 'app') { throw "anwisaAccess.mode must be 'app'" }
    foreach ($field in 'appIdVariable', 'privateKeySecret') {
        if ($Access.$field -isnot [string] -or $Access.$field -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
            throw "anwisaAccess.$field must be a GitHub Actions variable or secret name"
        }
    }
    if ($AnwisaRepo -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$') {
        throw 'anwisaRepo must be an owner/repo for app access'
    }
    if ($Access.readRepositories -isnot [array]) {
        throw 'anwisaAccess.readRepositories must be an array of owner/repo names'
    }
    $owner = $AnwisaRepo.Split('/')[0]
    $repositories = [System.Collections.Generic.List[string]]::new()
    foreach ($repository in (@($AnwisaRepo) + $Access.readRepositories)) {
        if ($repository -isnot [string] -or $repository -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$' -or $repository.Split('/')[0] -ine $owner) {
            throw "anwisaAccess.readRepositories must list owner/repo names in the '$owner' App installation"
        }
        $name = $repository.Split('/')[1]
        if ($repositories -notcontains $name) { $repositories.Add($name) }
    }
    $template = (Read-OnboardTemplate 'app-token.steps.yml').TrimEnd("`n")
    return $template.Replace('__OWNER__', $owner).Replace('__REPOSITORIES__', ($repositories -join ',')).
        Replace('__APP_ID_VARIABLE__', $Access.appIdVariable).Replace('__PRIVATE_KEY_SECRET__', $Access.privateKeySecret)
}

function Format-AnwisaWorkflowAccess {
    param([string]$Text, [string]$SecretName, [string]$AppTokenStep)
    if (-not $AppTokenStep) { return $Text.Replace('__SECRET_NAME__', $SecretName) }
    return $Text.Replace('token: ${{ secrets.__SECRET_NAME__ }}', 'token: ${{ steps.anwisa-read-token.outputs.token }}').
        Replace("    steps:`n", "    steps:`n" + (ConvertTo-UnixNewlines $AppTokenStep) + "`n")
}

$script:PrGateScriptMap = [ordered]@{
    "pr-body"           = "scripts/pr-body-check.ps1"
    "linked-issue"      = "scripts/linked-issue-check.ps1"
    "pr-overlap"        = "scripts/pr-overlap-gate.ps1"
    "rule-answer-check" = "scripts/rule-answer-check.ps1"
    "new-tests-check"   = "scripts/new-tests-check.ps1"
    "verify-evidence"   = "scripts/verify-evidence-check.ps1"
}

# Extra arguments a PR gate gets in the generated job. verify-evidence passes a body
# with no evidence line: a consumer's review policy, not this gate, requires the line.
$script:PrGateExtraArgs = @{
    "verify-evidence" = " -AllowMissing"
}

# Tree gates wired by the generator: each takes `-RepoRoot` and judges the consumer's
# own checkout, never anwisa@pin's tree.
$script:TreeGateScriptMap = [ordered]@{
    "hosted-runner-check" = "scripts/hosted-runner-check.ps1"
}

# Keep workflow YAML under scripts/onboard so the CI history policy scans its sources.
function Read-OnboardTemplate {
    param([string]$Name)
    return ConvertTo-UnixNewlines ([IO.File]::ReadAllText((Join-Path $PSScriptRoot "onboard/$Name")))
}

function Read-OnboardJobTemplate {
    param([string]$Name)
    $text = Read-OnboardTemplate $Name
    $jobsHeader = "jobs:`n"
    if (-not $text.StartsWith($jobsHeader, [StringComparison]::Ordinal)) {
        throw "Onboarding template '$Name' must start with a jobs mapping."
    }
    return $text.Substring($jobsHeader.Length)
}

# A consumer's workflows run only on its own VPS runners; GitHub-hosted compute is
# forbidden, temporary or not. The labels come from the target's ciHosts.runners.
# Gate jobs run on the gates lane alone (`runs-on: [gates]`): a 20-second gate must not
# queue behind a 12-minute verify on a runner that also carries the base labels.
$script:GateLaneLabels = @("gates")
$script:DefaultRunnerLabels = $script:GateLaneLabels

function Format-RunsOn {
    param([string[]]$RunnerLabels)
    return "[" + ((@($RunnerLabels) | Where-Object { $_ }) -join ", ") + "]"
}

# Gate-lane labels when any runner recorded for $TargetRepo in the manifest's ciHosts.runners
# carries `gates`, else the labels of its first runner, or $null when the target has none
# (onboarding is then BLOCKED: runners are registered before the first PR).
function Get-OnboardRunnerLabels {
    param([string]$ExistingJson, [string]$TargetRepo)
    if (-not ($ExistingJson -and $ExistingJson.Trim())) { return $null }
    try { $manifest = $ExistingJson | ConvertFrom-Json } catch { return $null }
    $runners = @($manifest.ciHosts.runners | Where-Object { $_ -and $_.repo -eq $TargetRepo })
    if ($runners.Count -eq 0) { return $null }
    if (@($runners | Where-Object { @($_.labels) -contains 'gates' }).Count -gt 0) { return $script:GateLaneLabels }
    $labels = @($runners[0].labels | Where-Object { $_ })
    if ($labels.Count -eq 0) { return $null }
    return $labels
}

function New-ThinWorkflowContent {
    param(
        [string]$TargetRepo,
        [string]$AnwisaRepo,
        [string]$Pin,
        [string]$SecretName,
        [string[]]$PrGateSet,
        [string[]]$RunnerLabels = $script:DefaultRunnerLabels,
        [string[]]$TreeGateSet = @(),
        [switch]$RunnerToolchain,
        $Access
    )
    $runsOn = Format-RunsOn $RunnerLabels
    foreach ($g in $TreeGateSet) {
        if (-not $script:TreeGateScriptMap.Contains($g)) {
            throw "New-ThinWorkflowContent: unknown tree gate id '$g' - known ids: $($script:TreeGateScriptMap.Keys -join ', ')"
        }
    }
    foreach ($g in $PrGateSet) {
        if (-not $script:PrGateScriptMap.Contains($g)) {
            throw "New-ThinWorkflowContent: unknown PR gate id '$g' - known ids: $($script:PrGateScriptMap.Keys -join ', ')"
        }
    }

    $header = (Read-OnboardTemplate 'gates-header.yml').Replace('__TARGET_REPO__', $TargetRepo).Replace('__ANWISA_REPO__', $AnwisaRepo).Replace('__PIN__', $Pin).Replace('__RUNS_ON__', $runsOn)

    # A consumer's existing runner action installs git before the credentialled checkout.
    # Keep that deployed floor and timeout during automatic regeneration.
    if ($RunnerToolchain) {
        $toolchain = (Read-OnboardTemplate 'runner-toolchain.steps.yml').TrimEnd("`n")
        $header = $header.Replace('timeout-minutes: 5', 'timeout-minutes: 10').Replace('2.43.0', '2.55.0')
        $header = $header.Replace('      - name: checkout anwisa@pin', $toolchain + "`n      - name: checkout anwisa@pin")
    }

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append($header)
    $prJob = Read-OnboardJobTemplate 'pr-gate-job.yml'
    foreach ($gate in $PrGateSet) {
        if ($gate -eq 'pr-body') { continue } # Own lightweight workflow.
        $scriptPath = $script:PrGateScriptMap[$gate]
        $gateArgs = if ($script:PrGateExtraArgs.ContainsKey($gate)) { $script:PrGateExtraArgs[$gate] } else { "" }
        $job = $prJob.Replace('__GATE_ARGS__', $gateArgs).Replace('__ANWISA_REPO__', $AnwisaRepo).Replace('__PIN__', $Pin).Replace('__GATE_ID__', $gate).Replace('__GATE_SCRIPT__', $scriptPath).Replace('__RUNS_ON__', $runsOn)
        [void]$sb.Append($job)
    }
    $treeJob = Read-OnboardJobTemplate 'tree-gate-job.yml'
    foreach ($gate in $TreeGateSet) {
        $scriptPath = $script:TreeGateScriptMap[$gate]
        $job = $treeJob.Replace('__ANWISA_REPO__', $AnwisaRepo).Replace('__PIN__', $Pin).Replace('__GATE_ID__', $gate).Replace('__GATE_SCRIPT__', $scriptPath).Replace('__RUNS_ON__', $runsOn)
        [void]$sb.Append($job)
    }

    return Format-AnwisaWorkflowAccess (ConvertTo-UnixNewlines $sb.ToString()) $SecretName (New-AnwisaAppTokenStep $AnwisaRepo $Access)
}

function Write-ConsumerPrBodyWorkflow {
    param([string]$TargetPath, [string]$AnwisaRepo, [string]$Pin, [string]$SecretName,
          [string[]]$PrGateSet, [string[]]$RunnerLabels, [string[]]$OwnedWorkflows = @(), [string]$OldPin, $Access)
    if ($PrGateSet -notcontains 'pr-body') { return }
    $template = Read-OnboardTemplate 'pr-body.yml'
    $text = $template.Replace('__ANWISA_REPO__', $AnwisaRepo).Replace('__PIN__', $Pin).Replace('__RUNS_ON__', (Format-RunsOn $RunnerLabels))
    $text = Format-AnwisaWorkflowAccess (ConvertTo-UnixNewlines $text) $SecretName (New-AnwisaAppTokenStep $AnwisaRepo $Access)
    Test-OnboardNoForbiddenAutoMerge -Content $text -Label 'pr-body workflow'
    Write-GeneratedWorkflow -TargetPath $TargetPath -Path '.github/workflows/pr-body.yml' -Content $text -Label 'pr-body workflow' -OwnedWorkflows $OwnedWorkflows -OldPin $OldPin -Pin $Pin
}

# ------------------------------------------------------------------------------------------
# Consumer-owned generated workflows. A consumer that extends a generated workflow with its
# own gates lists it in the manifest's top-level `ownedWorkflows`; regeneration then moves
# only the anwisa pin references in that file and keeps every other byte. Without the
# declaration the generated file is written as before.
# ------------------------------------------------------------------------------------------

# The validated `ownedWorkflows` of a manifest. Each name must be a workflow this manifest
# generates and must already exist in the consumer checkout; a failure names the entry.
function Get-OwnedWorkflows {
    param($Manifest, [string[]]$PrGateSet, [string]$TargetPath)
    if ($null -eq $Manifest -or $Manifest.PSObject.Properties.Name -notcontains 'ownedWorkflows') { return @() }
    # The workflows this generator writes; scripts/factory-config-check.ps1 reads the same list.
    $generated = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'onboard/generated-workflows.json') -Raw | ConvertFrom-Json).workflows)
    $owned = @($Manifest.ownedWorkflows)
    foreach ($path in $owned) {
        if ($path -isnot [string] -or $generated -cnotcontains $path) {
            throw "ownedWorkflows: '$path' is not a generated workflow (generated: $($generated -join ', '))"
        }
        if ($path -eq '.github/workflows/pr-body.yml' -and @($PrGateSet) -notcontains 'pr-body') {
            throw "ownedWorkflows: '$path' is not generated for this manifest (gateSets.prGates has no pr-body)"
        }
        if (-not (Test-Path -LiteralPath (Join-Path $TargetPath $path) -PathType Leaf)) {
            throw "ownedWorkflows: '$path' does not exist in the consumer checkout; an owned workflow keeps its committed content"
        }
    }
    return [string[]]$owned
}

# Moves the anwisa pin references of an owned workflow: every occurrence of the manifest's
# current pin SHA ($OldPin) as exact text becomes $Pin. Nothing else changes, line endings and
# any other SHA included; the file is not parsed. scripts/anwisa/mac/pin-channel.py (pin_only)
# checks the same replacement.
function Update-OwnedWorkflowPins {
    param([string]$Text, [string]$OldPin, [string]$Pin, [string]$Label)
    if ([string]::IsNullOrEmpty($OldPin) -or -not $Text.Contains($OldPin)) {
        throw "ownedWorkflows: '$Label' has no anwisa pin reference (no occurrence of the manifest pin '$OldPin')"
    }
    return $Text.Replace($OldPin, $Pin)
}

# Writes one generated workflow, or for an owned one only its moved pin references.
function Write-GeneratedWorkflow {
    param([string]$TargetPath, [string]$Path, [string]$Content, [string]$Label,
          [string[]]$OwnedWorkflows = @(), [string]$OldPin, [string]$Pin)
    $full = Join-Path $TargetPath $Path
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    if (@($OwnedWorkflows) -ccontains $Path) {
        $before = $utf8.GetString([IO.File]::ReadAllBytes($full))
        $Content = Update-OwnedWorkflowPins -Text $before -OldPin $OldPin -Pin $Pin -Label $Path
        Test-OnboardNoForbiddenAutoMerge -Content $Content -Label "$Label (consumer-owned)"
        if ($Content -ceq $before) { return }
    }
    [IO.Directory]::CreateDirectory((Split-Path -Parent $full)) | Out-Null
    [IO.File]::WriteAllText($full, $Content, $utf8)
}

# ------------------------------------------------------------------------------------------
# Label dictionary (ADR "Left open", extended to the consumer).
# ------------------------------------------------------------------------------------------

function Get-LabelColorForName([string]$Name) {
    if ($Name -like "status:*") { return "fbca04" }
    if ($Name -like "type:*") { return "0e8a16" }
    if ($Name -like "area:*") { return "1d76db" }
    if ($Name -like "wave:*") { return "c2e0c6" }
    return "ededed"
}

function Get-LabelDictionaryEntries {
    param([string]$AnwisaRoot)
    $path = Join-Path $AnwisaRoot "scripts/label-dictionary.json"
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Could not find anwisa's own label dictionary at '$path'."
    }
    $doc = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $entries = @()
    foreach ($l in $doc.labels) {
        $entries += [pscustomobject]@{
            Name        = $l.label
            Color       = Get-LabelColorForName $l.label
            Description = if ($l.purpose) { [string]$l.purpose } else { "" }
        }
    }
    return $entries
}

function Sync-ConsumerLabels {
    param([string]$TargetRepo, [object[]]$Entries)
    $results = @()
    foreach ($e in $Entries) {
        $ghArgs = @("label", "create", $e.Name, "--repo", $TargetRepo, "--color", $e.Color, "--force")
        if ($e.Description) { $ghArgs += @("--description", $e.Description) }
        $r = Invoke-Gh -GhArgs $ghArgs
        $results += [pscustomobject]@{ Label = $e.Name; ExitCode = $r.ExitCode; StdErr = $r.StdErr }
    }
    return $results
}

# ------------------------------------------------------------------------------------------
# Branch protection (Decision item 4: "configures branch protection with the required
# contexts"). Read-modify-write: only ADDS this mechanism's own contexts to whatever the
# consumer's own required_status_checks.contexts already lists - never a wipe, matching the
# same "remove exactly the ones this mechanism added, never all" discipline the
# offboard.ps1 spec states for the reverse direction.
# ------------------------------------------------------------------------------------------

function Get-RequiredContexts {
    param([string[]]$PrGateSet, [string[]]$TreeGateSet)
    return @("environment-contract") + @($PrGateSet) + @($TreeGateSet)
}

function Sync-BranchProtection {
    param([string]$TargetRepo, [string[]]$RequiredContexts, [string]$Branch = "main")
    $readResult = Invoke-Gh -GhArgs @("api", "repos/$TargetRepo/branches/$Branch/protection")
    if ($readResult.ExitCode -ne 0) {
        return [pscustomobject]@{
            Ok      = $false
            Message = "could not read branch protection for $TargetRepo`:$Branch - $($readResult.StdErr)"
        }
    }
    $protection = $readResult.Output | ConvertFrom-Json
    $existingContexts = @()
    if ($protection.required_status_checks -and $protection.required_status_checks.contexts) {
        $existingContexts = @($protection.required_status_checks.contexts)
    }
    $union = @($existingContexts + $RequiredContexts | Select-Object -Unique)

    $strict = $true
    if ($protection.required_status_checks -and $null -ne $protection.required_status_checks.strict) {
        $strict = [bool]$protection.required_status_checks.strict
    }

    $payload = [ordered]@{
        strict   = $strict
        contexts = $union
    }
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($tmp, ($payload | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding $false))
        $writeResult = Invoke-Gh -GhArgs @(
            "api", "--method", "PATCH", "repos/$TargetRepo/branches/$Branch/protection/required_status_checks",
            "--input", $tmp
        )
    }
    finally {
        Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
    if ($writeResult.ExitCode -ne 0) {
        return [pscustomobject]@{
            Ok      = $false
            Message = "branch protection PATCH failed for $TargetRepo`:$Branch - $($writeResult.StdErr)"
        }
    }
    return [pscustomobject]@{
        Ok       = $true
        Message  = "required contexts: $($union -join ', ')"
        Contexts = $union
    }
}

# ------------------------------------------------------------------------------------------
# PAT secret check (Decision item 4: "checks for (and if missing, walks the human through
# creating) the PAT secret - the token value itself is entered by a person, never generated or
# handled by the agent"). Advisory: reported in the "still manual" section, never blocking.
# ------------------------------------------------------------------------------------------

function Test-ConsumerSecret {
    param([string]$TargetRepo, [string]$SecretName)
    $r = Invoke-Gh -GhArgs @("api", "repos/$TargetRepo/actions/secrets")
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Present = $false; Checked = $false; Message = "could not list secrets - $($r.StdErr)" }
    }
    $doc = $r.Output | ConvertFrom-Json
    $names = @($doc.secrets | ForEach-Object { $_.name })
    $present = $names -contains $SecretName
    return [pscustomobject]@{ Present = $present; Checked = $true; Message = "" }
}

function Test-ConsumerAppAccess {
    param([string]$TargetRepo, $Access)
    $present = $true
    foreach ($setting in @(
        @{ Kind = 'variable'; Endpoint = 'variables'; Name = $Access.appIdVariable }
        @{ Kind = 'secret'; Endpoint = 'secrets'; Name = $Access.privateKeySecret }
    )) {
        $r = Invoke-Gh -GhArgs @('api', "repos/$TargetRepo/actions/$($setting.Endpoint)", '--paginate', '--jq', ".$($setting.Endpoint)[].name")
        $label = "Actions $($setting.Kind) '$($setting.Name)' on $TargetRepo"
        if ($r.ExitCode -eq 0 -and ($r.Output -split '\r?\n') -contains $setting.Name) {
            Write-Host "DONE: $label is present"
        }
        else {
            $present = $false
            Write-Host "STILL MANUAL: check that $label is set by a person"
        }
    }
    return $present
}

# ------------------------------------------------------------------------------------------
# Reviewer account access. The loop's reviewer posts verdicts through
# scripts/gh-reviewer.ps1 as -ExpectedLogin (-ReviewerLogin here), which refuses on a repository that account
# cannot reach, so every review run there ends without a verdict and no PR can merge until the
# invitation is accepted. READ ONLY: this never invites or accepts; the owner does, under their own
# account (scripts/onboard.md, "Reviewer account"). A pending, not yet accepted invitation is not a
# collaborator, so the collaborator-permission read answers 404 for it - the same red as no invitation.
# ------------------------------------------------------------------------------------------

function Test-OnboardReviewerAccess {
    param([string]$TargetRepo, [string]$ReviewerLogin)
    $r = Invoke-Gh -GhArgs @("api", "repos/$TargetRepo/collaborators/$ReviewerLogin/permission", "--jq", ".permission")
    $permission = if ($r.ExitCode -eq 0) { ([string]$r.Output).Trim() } else { "" }
    if ($permission -in @("admin", "maintain", "write")) {
        return [pscustomobject]@{ Pass = $true; Findings = @() }
    }
    $why = if ($r.ExitCode -ne 0) { "the read failed or the account is not a collaborator ($($r.StdErr.Trim()))" } else { "its permission is '$permission'" }
    return [pscustomobject]@{ Pass = $false; Findings = @("reviewer account '$ReviewerLogin' has no write access to $TargetRepo - $why. Owner step, under the OWNER's gh account (agents never run it): gh api -X PUT repos/$TargetRepo/collaborators/$ReviewerLogin -f permission=push ; then '$ReviewerLogin' must accept the invitation at https://github.com/$TargetRepo/invitations (or: gh api -X PATCH user/repository_invitations/<id> under that account). Until then the loop's reviewer cannot post a verdict there (scripts/onboard.md).") }
}

# ------------------------------------------------------------------------------------------
# Preventive auto-merge guard and max-pin-age check (ADR-007 Decision item 3).
# Pin updates use anwisa-update and consumer review policy; no scheduled PR audit.
function Test-OnboardPreventiveAutoMergeGuard {
    param([string]$TargetRepo, [string]$TargetPath)
    $findings = [System.Collections.Generic.List[string]]::new()

    # GitHub reads a CODEOWNERS file from exactly one of three locations, in this precedence
    # order, and uses only the first one found - it does not merge entries across locations
    # (https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-code-owners#codeowners-file-location).
    # The detector used to read only .github/CODEOWNERS, missing a consumer that
    # legitimately placed it at the repo root or under docs/.
    $codeownersCandidates = @(".github/CODEOWNERS", "CODEOWNERS", "docs/CODEOWNERS")
    $codeownersPath = $null
    foreach ($candidate in $codeownersCandidates) {
        $candidatePath = Join-Path $TargetPath $candidate
        if (Test-Path -LiteralPath $candidatePath) {
            $codeownersPath = $candidatePath
            break
        }
    }
    if (-not $codeownersPath) {
        # No CODEOWNERS file at all yet - name the conventional location in the finding, same
        # as before, so the suggested fix has somewhere concrete to land.
        $codeownersPath = Join-Path $TargetPath ".github/CODEOWNERS"
    }

    # A factory.json-only entry leaves every other PR CLEAN with no required
    # code-owner review, so the dispatcher never launches a reviewer and PRs outside that path
    # merge unreviewed. Require a catch-all entry ("*" or "/**") as well.
    $hasCatchAll = $false
    if (Test-Path -LiteralPath $codeownersPath) {
        $hasCatchAll = [bool]((Get-Content -LiteralPath $codeownersPath) | Where-Object { $_ -match '^\s*(?:\*|/\*\*?|\*\*)\s+@\S' })
    }
    if (-not $hasCatchAll) {
        $findings.Add("no catch-all CODEOWNERS entry for all files - without it a PR outside .anwisa/ has no required code-owner review and merges with no reviewer run - add a line to ${codeownersPath}, e.g.:`n    *  @<reviewer>")
    }

    return [pscustomobject]@{ Pass = ($findings.Count -eq 0); Findings = @($findings) }
}

function Test-OnboardMaxPinAge {
    param(
        [string]$TargetPath,
        [string]$AnwisaRepo,
        # This is a FALLBACK only, used when the manifest
        # itself carries no maxPinAgeDays field - never the bound actually checked when the
        # field is present. ADR-007: "The manifest's maximum pin age (Decision 1) is checked
        # by the consumer's own onboarding conformance check" - the manifest's own value, not
        # this parameter's default, which a consumer that chose a non-default window (e.g. 90
        # days) would otherwise be silently judged against instead (false red above 14, false
        # green below it).
        [int]$MaxPinAgeDays,
        [Nullable[datetime]]$NowUtc
    )
    if (-not $NowUtc) { $NowUtc = (Get-Date).ToUniversalTime() }
    $manifestPath = Join-Path $TargetPath ".anwisa/factory.json"
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        return [pscustomobject]@{ Pass = $false; Findings = @("no .anwisa/factory.json found at '$manifestPath' - cannot check pin age") }
    }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $pin = $manifest.pin
    if (-not $pin) {
        return [pscustomobject]@{ Pass = $false; Findings = @("'$manifestPath' carries no pin - cannot check pin age") }
    }
    # The manifest's OWN field wins whenever present - only an absent/non-numeric field falls
    # back to -MaxPinAgeDays's own default (see the parameter's own comment above).
    $effectiveMaxAge = $MaxPinAgeDays
    if ($null -ne $manifest.maxPinAgeDays) {
        $parsed = 0
        if ([int]::TryParse([string]$manifest.maxPinAgeDays, [ref]$parsed)) {
            $effectiveMaxAge = $parsed
        }
    }
    $r = Invoke-Gh -GhArgs @("api", "repos/$AnwisaRepo/commits/$pin", "--jq", ".commit.committer.date")
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Pass = $false; Findings = @("could not resolve pin '$pin' on $AnwisaRepo to a commit date - $($r.StdErr)") }
    }
    $committed = [datetime]::Parse($r.Output.Trim(), [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)
    $ageDays = ($NowUtc - $committed).TotalDays
    if ($ageDays -gt $effectiveMaxAge) {
        return [pscustomobject]@{ Pass = $false; Findings = @("pin '$pin' is $([math]::Round($ageDays, 1)) day(s) old, past this manifest's own maxPinAgeDays ($effectiveMaxAge) - ADR-007 Decision item 3: 'No pin may go stale unnoticed'. Run anwisa-update --version latest; do not silently ignore an old pin.") }
    }
    return [pscustomobject]@{ Pass = $true; Findings = @() }
}

# ------------------------------------------------------------------------------------------
# Main orchestration.
# ------------------------------------------------------------------------------------------

function Initialize-ConsumerLanguage([string]$TargetPath) {
    & python3 -IB (Join-Path $PSScriptRoot 'consumer-language.py') init $TargetPath
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the consumer language policy.' }
}

function Test-ConsumerLanguageDeployment {
    param([string]$TargetPath, [string[]]$TreeGates, [string[]]$OwnedWorkflows, [string]$Supplier, [string]$OldPin)
    if ($TreeGates -notcontains 'hosted-runner-check') {
        throw 'The consumer language policy requires hosted-runner-check in .anwisa/factory.json gateSets.treeGates. Enable the existing fast tree gate before updating the pin, or use the default -TreeGateSet when onboarding.'
    }
    if ($OwnedWorkflows -ccontains '.github/workflows/anwisa-gates.yml') {
        # Prints where the baseline check runs when the owned workflow has checkout-free gates.
        & python3 -IB (Join-Path $PSScriptRoot 'onboard/owned-gate.py') $TargetPath --supplier $Supplier --pin $OldPin | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'Could not validate the language gate in the consumer-owned workflow.' }
    }
}

function Invoke-OnboardMain {
    param(
        [string]$TargetRepo,
        [string]$TargetPath,
        [string]$AnwisaRepo,
        [string]$Pin,
        [string]$AnwisaRoot,
        [string[]]$PrGateSet,
        [string[]]$TreeGateSet = @("hosted-runner-check"),
        [int]$MaxPinAgeDays,
        [string]$ProjectId,
        [string]$SecretName,
        [string]$GhPath,
        [string]$ReviewerLogin,
        [string]$PwshVersionOverride,
        [string]$GitVersionOverride,
        [string]$GhVersionOverride,
        [switch]$GenerateOnly,
        [switch]$ConformanceOnly,
        [string]$AnwisaAccess
    )

    if (-not $TargetRepo) { throw "onboard.ps1: -TargetRepo is required." }
    if ($TargetRepo -eq $AnwisaRepo) {
        throw "onboard.ps1: -TargetRepo cannot equal -AnwisaRepo ('$AnwisaRepo') - this script never onboards anwisa onto itself, and this repository's own branch protection is out of scope for onboarding."
    }

    if ($GenerateOnly) {
        $manifestPath = Join-Path $TargetPath '.anwisa/factory.json'
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if ($manifest.targetRepo -ne $TargetRepo -or $manifest.anwisaRepo -ne $AnwisaRepo) {
            throw 'pin generation: repository mismatch'
        }
        if ($Pin -notmatch '^[0-9a-f]{40}$') { throw 'pin generation requires a full commit SHA' }
        if ($manifest.PSObject.Properties.Name -notcontains 'gateSets') {
            # A consumer without gateSets (a library) runs no anwisa PR gate: nothing to render,
            # and no tree gate to run the language baseline check, so no baseline is seeded.
            # The AGENTS.md rule comes from its migration. Full onboarding adds the gates.
            if (@(Get-OwnedWorkflows -Manifest $manifest -PrGateSet @() -TargetPath $TargetPath).Count) {
                throw 'ownedWorkflows: no generated workflow without gateSets'
            }
            # A generated gate workflow here belongs to gates this manifest no longer names: moving
            # only the pin would leave them on the old pin.
            foreach ($generatedPath in @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'onboard/generated-workflows.json') -Raw | ConvertFrom-Json).workflows)) {
                $generatedFile = Join-Path $TargetPath $generatedPath
                if ((Test-Path -LiteralPath $generatedFile -PathType Leaf) -and
                    [IO.File]::ReadAllText($generatedFile).Contains("Generated by anwisa's scripts/onboard.ps1")) {
                    Write-Host "pin generation: $generatedPath is a generated gate workflow, but .anwisa/factory.json has no gateSets: moving only the pin would leave its gates on the old pin. Restore gateSets so its gates move with the pin, or remove the workflow."
                    throw 'pin generation: a generated gate workflow without gateSets'
                }
            }
            Write-Host 'pin generation: .anwisa/factory.json has no gateSets; no gate workflow is generated and the language baseline is skipped, because no hosted-runner-check runs here. Only the pin moves.'
            # Nothing else is rendered from this manifest, so keep the consumer's own formatting,
            # a UTF-8 byte order mark included.
            $bytes = [IO.File]::ReadAllBytes($manifestPath)
            $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
            $text = [IO.File]::ReadAllText($manifestPath)
            $pinValue = [regex]::new('("pin"\s*:\s*")' + [regex]::Escape([string]$manifest.pin) + '"')
            if ($manifest.pin -and $pinValue.Matches($text).Count -eq 1) {
                [IO.File]::WriteAllText($manifestPath, $pinValue.Replace($text, '${1}' + $Pin + '"'), [Text.UTF8Encoding]::new($bom))
            }
            else {
                $manifest.pin = $Pin
                [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 30) + "`n", [Text.UTF8Encoding]::new($bom))
            }
            return 0
        }
        $runnerLabels = Get-OnboardRunnerLabels -ExistingJson ($manifest | ConvertTo-Json -Depth 30) -TargetRepo $TargetRepo
        if (-not $runnerLabels) { throw 'pin generation requires consumer runner labels' }
        $runnerToolchain = (Test-Path (Join-Path $TargetPath '.github/actions/runner-toolchain/action.yml')) -or (Test-Path (Join-Path $TargetPath '.github/actions/runner-toolchain/action.yaml'))
        $owned = Get-OwnedWorkflows -Manifest $manifest -PrGateSet $manifest.gateSets.prGates -TargetPath $TargetPath
        Test-ConsumerLanguageDeployment -TargetPath $TargetPath -TreeGates $manifest.gateSets.treeGates -OwnedWorkflows $owned -Supplier $AnwisaRepo -OldPin $manifest.pin
        $workflow = New-ThinWorkflowContent -TargetRepo $TargetRepo -AnwisaRepo $AnwisaRepo -Pin $Pin -SecretName $manifest.secretName -PrGateSet $manifest.gateSets.prGates -TreeGateSet $manifest.gateSets.treeGates -RunnerLabels $runnerLabels -RunnerToolchain:$runnerToolchain -Access $manifest.anwisaAccess
        Test-OnboardNoForbiddenAutoMerge -Content $workflow -Label 'thin workflow'
        Write-GeneratedWorkflow -TargetPath $TargetPath -Path '.github/workflows/anwisa-gates.yml' -Content $workflow -Label 'thin workflow' -OwnedWorkflows $owned -OldPin $manifest.pin -Pin $Pin
        Write-ConsumerPrBodyWorkflow -TargetPath $TargetPath -AnwisaRepo $AnwisaRepo -Pin $Pin -SecretName $manifest.secretName -PrGateSet $manifest.gateSets.prGates -RunnerLabels $runnerLabels -OwnedWorkflows $owned -OldPin $manifest.pin -Access $manifest.anwisaAccess
        Initialize-ConsumerLanguage $TargetPath
        # Last: a workflow that cannot be regenerated leaves the manifest at its old pin.
        $manifest.pin = $Pin
        [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 30) + "`n")
        return 0
    }

    if ([string]::IsNullOrWhiteSpace($ReviewerLogin)) {
        throw "onboard.ps1: -ReviewerLogin is required - the account the loop's reviewer posts verdicts as (scripts/gh-reviewer.ps1 -ExpectedLogin)."
    }

    $script:GhExe = Resolve-GhExe -GhPath $GhPath

    Write-Host "== onboard.ps1: environment floor =="
    $floor = Test-OnboardEnvironmentFloor -PwshVersionOverride $PwshVersionOverride -GitVersionOverride $GitVersionOverride -GhVersionOverride $GhVersionOverride -GhExe $script:GhExe
    if (-not $floor.Pass) {
        foreach ($f in $floor.Findings) { Write-Host "::error::$f" -ForegroundColor Red }
        Write-Host "Onboarding BLOCKED: runner/tooling below the ADR-007 AC-1 floor - see the errors above." -ForegroundColor Red
        return 1
    }
    Write-Host "pwsh/git/gh floor: OK"

    if (-not $ProjectId) { $ProjectId = Get-DefaultProjectId $TargetRepo }
    $resolvedPin = Resolve-AnwisaPin -Pin $Pin -AnwisaRoot $AnwisaRoot

    if (-not (Test-Path -LiteralPath $TargetPath)) {
        throw "onboard.ps1: -TargetPath '$TargetPath' does not exist."
    }
    $manifestPath = Join-Path (Join-Path (Resolve-Path -LiteralPath $TargetPath).Path ".anwisa") "factory.json"
    $existingManifest = if (Test-Path -LiteralPath $manifestPath) { Get-Content -LiteralPath $manifestPath -Raw } else { $null }
    $existingParsed = if ($existingManifest) { try { $existingManifest | ConvertFrom-Json } catch { $null } }
    $access = $existingParsed.anwisaAccess
    if ($AnwisaAccess -eq 'app' -and $null -eq $access) {
        $access = [pscustomobject][ordered]@{
            mode = 'app'
            appIdVariable = 'ANWISA_APP_ID'
            privateKeySecret = 'ANWISA_APP_PRIVATE_KEY'
            readRepositories = @($AnwisaRepo)
        }
    }

    # A new pipeline repository has its VPS runners registered and recorded in
    # ciHosts.runners before onboarding writes anything; GitHub-hosted compute is forbidden.
    $runnerLabels = Get-OnboardRunnerLabels -ExistingJson $existingManifest -TargetRepo $TargetRepo
    if (-not $runnerLabels -and -not $ConformanceOnly) {
        Write-Host "::error::no runner of '$TargetRepo' is recorded in ciHosts.runners of $manifestPath" -ForegroundColor Red
        Write-Host "Onboarding BLOCKED: register the VPS runners of '$TargetRepo' and record them in ciHosts.runners of .anwisa/factory.json before onboarding; GitHub-hosted runners are forbidden." -ForegroundColor Red
        return 1
    }
    if (-not $runnerLabels) { $runnerLabels = $script:DefaultRunnerLabels }

    $runnerToolchain = (Test-Path (Join-Path $TargetPath '.github/actions/runner-toolchain/action.yml')) -or (Test-Path (Join-Path $TargetPath '.github/actions/runner-toolchain/action.yaml'))
    $thinWorkflow = New-ThinWorkflowContent -TargetRepo $TargetRepo -AnwisaRepo $AnwisaRepo -Pin $resolvedPin -SecretName $SecretName -PrGateSet $PrGateSet -RunnerLabels $runnerLabels -TreeGateSet $TreeGateSet -RunnerToolchain:$runnerToolchain -Access $access
    Test-OnboardNoForbiddenAutoMerge -Content $thinWorkflow -Label "thin workflow (anwisa-gates.yml)"


    if ($ConformanceOnly) {
        # Re-verifies an ALREADY-onboarded target (this mode
        # writes nothing itself) against every ADR-007 conformance check this file knows about
        # - not only the tooling floor above. Requires -TargetPath to already carry
        # .anwisa/factory.json from a prior real run; there is nothing to re-verify otherwise.
        Write-Host "== onboard.ps1: -ConformanceOnly - no file will be written, no remote state will be changed by this run =="
        if (-not (Test-Path -LiteralPath $TargetPath)) {
            throw "onboard.ps1: -TargetPath '$TargetPath' does not exist."
        }
        $targetFull = (Resolve-Path -LiteralPath $TargetPath).Path
        $guard = Test-OnboardPreventiveAutoMergeGuard -TargetRepo $TargetRepo -TargetPath $targetFull
        $pinAge = Test-OnboardMaxPinAge -TargetPath $targetFull -AnwisaRepo $AnwisaRepo -MaxPinAgeDays $MaxPinAgeDays
        # The self-check above (Test-OnboardNoForbiddenAutoMerge)
        # only ever proves the freshly-regenerated-in-memory template is clean - it says nothing
        # about what is actually sitting on disk at -TargetPath, which is exactly what a later
        # hand-edit would change and exactly what -ConformanceOnly exists to catch.
        $onDiskGuard = Test-OnDiskAutoMergeGuard -TargetPath $targetFull
        $reviewerAccess = Test-OnboardReviewerAccess -TargetRepo $TargetRepo -ReviewerLogin $ReviewerLogin
        foreach ($f in (@($guard.Findings) + @($pinAge.Findings) + @($onDiskGuard.Findings) + @($reviewerAccess.Findings))) { Write-Host "::warning::$f" }
        if ($guard.Pass -and $pinAge.Pass -and $onDiskGuard.Pass -and $reviewerAccess.Pass) {
            Write-Host "conformance: OK (tooling floor, on-disk forbidden-auto-merge guard, preventive auto-merge guard, pin age all pass)"
            return 0
        }
        Write-Host "conformance: NOT YET CONFORMANT - see the findings above" -ForegroundColor Red
        return 1
    }

    $targetFull = (Resolve-Path -LiteralPath $TargetPath).Path
    $owned = Get-OwnedWorkflows -Manifest $existingParsed -PrGateSet $PrGateSet -TargetPath $targetFull
    Test-ConsumerLanguageDeployment -TargetPath $targetFull -TreeGates $TreeGateSet -OwnedWorkflows $owned -Supplier $AnwisaRepo -OldPin $existingParsed.pin

    $anwisaDir = Join-Path $targetFull ".anwisa"
    $workflowsDir = Join-Path $targetFull ".github/workflows"
    New-Item -ItemType Directory -Force -Path $anwisaDir | Out-Null
    New-Item -ItemType Directory -Force -Path $workflowsDir | Out-Null

    $manifestJson = New-FactoryManifestContent -ExistingJson $existingManifest -TargetRepo $TargetRepo -AnwisaRepo $AnwisaRepo -Pin $resolvedPin -MaxPinAgeDays $MaxPinAgeDays -ProjectId $ProjectId -PrGateSet $PrGateSet -TreeGateSet $TreeGateSet -SecretName $SecretName -Access $access
    [System.IO.File]::WriteAllText($manifestPath, $manifestJson, (New-Object System.Text.UTF8Encoding $false))
    Write-Host "wrote $manifestPath (pin $resolvedPin)"

    $thinWorkflowPath = Join-Path $workflowsDir "anwisa-gates.yml"
    Write-GeneratedWorkflow -TargetPath $targetFull -Path '.github/workflows/anwisa-gates.yml' -Content $thinWorkflow -Label 'thin workflow' -OwnedWorkflows $owned -OldPin $existingParsed.pin -Pin $resolvedPin
    Write-Host "wrote $thinWorkflowPath (gates: $($PrGateSet -join ', '))"
    Write-ConsumerPrBodyWorkflow -TargetPath $targetFull -AnwisaRepo $AnwisaRepo -Pin $resolvedPin -SecretName $SecretName -PrGateSet $PrGateSet -RunnerLabels $runnerLabels -OwnedWorkflows $owned -OldPin $existingParsed.pin -Access $access

    & (Join-Path $AnwisaRoot 'scripts/migrations/3596-remove-actions-pin.ps1') -TargetPath $targetFull

    # ADR-012: the local anwisa@pin checkout cache must never be committed.
    $ignorePath = Join-Path $targetFull ".gitignore"
    $ignoreText = if (Test-Path -LiteralPath $ignorePath) { [System.IO.File]::ReadAllText($ignorePath) } else { "" }
    if ($ignoreText -notmatch '(?m)^/?\.anwisa/checkout/?\s*$') {
        $sep = if ($ignoreText -and -not $ignoreText.EndsWith("`n")) { "`n" } else { "" }
        [System.IO.File]::WriteAllText($ignorePath, "$ignoreText$sep.anwisa/checkout/`n", (New-Object System.Text.UTF8Encoding $false))
        Write-Host "wrote $ignorePath (.anwisa/checkout/)"
    }
    Initialize-ConsumerLanguage $targetFull

    Write-Host "== onboard.ps1: label dictionary =="
    $labelEntries = Get-LabelDictionaryEntries -AnwisaRoot $AnwisaRoot
    $labelResults = Sync-ConsumerLabels -TargetRepo $TargetRepo -Entries $labelEntries
    $labelFailures = @($labelResults | Where-Object { $_.ExitCode -ne 0 })
    Write-Host "labels synced: $($labelResults.Count - $labelFailures.Count)/$($labelResults.Count)"

    Write-Host "== onboard.ps1: branch protection =="
    $requiredContexts = Get-RequiredContexts -PrGateSet $PrGateSet -TreeGateSet $TreeGateSet
    $protectionResult = Sync-BranchProtection -TargetRepo $TargetRepo -RequiredContexts $requiredContexts
    if ($protectionResult.Ok) {
        Write-Host "branch protection: $($protectionResult.Message)"
    }
    else {
        Write-Host "::warning::branch protection not converged: $($protectionResult.Message)"
    }

    if (-not $access) {
        Write-Host "== onboard.ps1: PAT secret =="
        $secretStatus = Test-ConsumerSecret -TargetRepo $TargetRepo -SecretName $SecretName
    }

    # Run every ADR-007 conformance check this file knows about
    # against what was just written, not only the floor checked before any file existed - a
    # fresh onboarding is expected to still need at least the CODEOWNERS line below (this is
    # not a bug in the check, it is the check doing its job), so this is reported, never
    # thrown.
    Write-Host "== onboard.ps1: preventive auto-merge guard / pin age =="
    $guard = Test-OnboardPreventiveAutoMergeGuard -TargetRepo $TargetRepo -TargetPath $targetFull
    $pinAge = Test-OnboardMaxPinAge -TargetPath $targetFull -AnwisaRepo $AnwisaRepo -MaxPinAgeDays $MaxPinAgeDays

    Write-Host "== onboard.ps1: reviewer account access (read-only) =="
    $reviewerAccess = Test-OnboardReviewerAccess -TargetRepo $TargetRepo -ReviewerLogin $ReviewerLogin

    Write-Host ""
    Write-Host "== onboard.ps1: done / still manual =="
    Write-Host "DONE: .anwisa/factory.json and .github/workflows/anwisa-gates.yml written under $targetFull; legacy Actions pin updater removed"
    Write-Host "DONE: label dictionary sync ($($labelResults.Count - $labelFailures.Count)/$($labelResults.Count) labels)"
    if ($protectionResult.Ok) {
        Write-Host "DONE: branch protection required contexts converged ($($requiredContexts -join ', '))"
    }
    else {
        Write-Host "STILL MANUAL: branch protection - $($protectionResult.Message)"
    }
    if ($access) {
        $readAccessPresent = Test-ConsumerAppAccess -TargetRepo $TargetRepo -Access $access
    }
    elseif ($secretStatus.Checked -and $secretStatus.Present) {
        $readAccessPresent = $true
        Write-Host "DONE: secret '$SecretName' is present on $TargetRepo"
    }
    else {
        $readAccessPresent = $false
        Write-Host "STILL MANUAL: create a fine-grained PAT on $AnwisaRepo (Contents: Read, Commit statuses: Read - ADR-007 Decision item 3), then run:"
        Write-Host "  gh secret set $SecretName --repo $TargetRepo"
        Write-Host "  (the token value is entered by a person - this script never generates or handles it, ADR-007 Decision item 4)"
    }
    if ($guard.Pass) {
        Write-Host "DONE: preventive pin trust guard (CODEOWNERS + guarded channel) - OK"
    }
    else {
        foreach ($f in $guard.Findings) { Write-Host "STILL MANUAL: $f" }
    }
    if ($pinAge.Pass) {
        Write-Host "DONE: pin age within maxPinAgeDays ($MaxPinAgeDays)"
    }
    else {
        foreach ($f in $pinAge.Findings) { Write-Host "STILL MANUAL: $f" }
    }
    if ($reviewerAccess.Pass) {
        Write-Host "DONE: reviewer account '$ReviewerLogin' has write on $TargetRepo"
    }
    else {
        foreach ($f in $reviewerAccess.Findings) { Write-Host "STILL MANUAL: $f" }
    }
    Write-Host "STILL MANUAL: review and commit the files written above from $targetFull, then push - onboard.ps1 never commits or pushes on its own (ADR-007 'Invariant: the arrow never reverses')."

    # The run's own exit code reflects whether onboarding is FULLY
    # conformant, not only whether the files were written - files are written unconditionally
    # once the floor passes (Decision item 4's own "done / still manual" report is meaningful
    # only if something can legitimately still be manual), but a 0 here means nothing is left
    # outstanding: branch protection converged, the access settings exist, the preventive guard and
    # the pin age both pass. Re-run (or -ConformanceOnly) once every STILL MANUAL line above is
    # addressed to see this flip to 0 - Decision item 4's own "converge, don't duplicate"
    # property makes that re-run safe.
    if ($protectionResult.Ok -and $readAccessPresent -and $guard.Pass -and $pinAge.Pass -and $reviewerAccess.Pass) {
        return 0
    }
    return 1
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $AnwisaRepo) {
        . (Join-Path $PSScriptRoot 'lib/supplier-repo.ps1')
        $AnwisaRepo = Get-AnwisaSupplierRepo
    }
    exit (Invoke-OnboardMain -TargetRepo $TargetRepo -TargetPath $TargetPath -AnwisaRepo $AnwisaRepo -Pin $Pin -AnwisaRoot $AnwisaRoot -PrGateSet $PrGateSet -TreeGateSet $TreeGateSet -MaxPinAgeDays $MaxPinAgeDays -ProjectId $ProjectId -SecretName $SecretName -AnwisaAccess $AnwisaAccess -GhPath $GhPath -ReviewerLogin $ReviewerLogin -PwshVersionOverride $PwshVersionOverride -GitVersionOverride $GitVersionOverride -GhVersionOverride $GhVersionOverride -GenerateOnly:$GenerateOnly -ConformanceOnly:$ConformanceOnly)
}
