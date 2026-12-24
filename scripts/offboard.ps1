#Requires -Version 7
# offboard.ps1 - reverse operation of onboard.ps1 (ADR-007 AC-3:
# docs/decisions/ADR-007-zero-copy-gate-execution.md, "Post-rollout exploitability...
# offboarding").
#
# WHAT THIS DOES (ADR-007 AC-3's five numbered steps, restated here as the implementation):
#   1. Reads the consumer's own manifest (.anwisa/factory.json, onboard.ps1's Decision item 1)
#      for the enabled gate set - the same source that named which required contexts onboarding
#      added. Never re-derives the context list from anwisa's own current gate manifest, which
#      may have grown or shrunk since this consumer last bumped its pin.
#   2. Removes exactly those required-status contexts from branch protection
#      (PATCH .../branches/<branch>/protection, the same endpoint
#      scripts/required-checks-sync-check.ps1 already reads live) - never all (Historical: tag anwisa-2.x-final.)
#      required contexts, only the ones this mechanism's own thin workflow was publishing, so a
#      consumer's own unrelated required checks (its own toolchain's `verify`, if any) are left
#      untouched.
#   3. Deletes the thin workflow, the pin-bump workflow, and the manifest file from the
#      consumer's tree - on disk only. Invoked by a human from the consumer's own checkout, the
#      same invocation shape "Invariant: the arrow never reverses" already requires of
#      onboard.ps1: this script never commits or pushes on its own, the same way onboard.ps1
#      never does either (see its own final report line) - the human running it reviews the
#      deletions in one commit before it merges (ADR-007 AC-3 item 3).
#   4. Deletes the repository secret naming the read PAT (`gh secret delete`, ordinary write
#      access the consumer already has to its own repository) but does not, and cannot, revoke
#      the underlying token - the token is minted by a person, outside any script this factory
#      runs (onboard.ps1's Decision item 7). Documented in this script's own report so a person
#      does not mistake "secret deleted" for "credential revoked" - it is gone from this
#      repository, not necessarily anywhere else it may have been pasted.
#   5. Re-runs the conformance check in reverse-verification mode: confirms zero of the removed
#      contexts remain required on branch protection, rather than confirming they are present -
#      the same check onboard.ps1's own -ConformanceOnly performs, read backwards, so offboarding
#      converges toward "clean" with the identical idempotent-rerun property onboard.ps1 already
#      has (Sync-BranchProtection's read-modify-write: re-running this script against an
#      already-offboarded target finds nothing left to remove and still reports success).
#
# WHAT THIS DELIBERATELY DOES NOT DO (same invariant as onboard.ps1's own header):
#   - Never scheduled or looped by anwisa - a human runs this once, from the consumer's own
#     checkout, the same as onboard.ps1 (ADR-007 "Invariant: the arrow never reverses").
#   - Never touches a required-status context this manifest does not name - a consumer's own
#     unrelated required checks are read once (to compute the union to keep) and never removed.
#   - Never commits or pushes the file deletions it makes on disk - "STILL MANUAL" in the final
#     report, same as onboard.ps1's own "review and commit the files written above" line.
#   - Never attempts to revoke the PAT token itself - only the repository secret that names it.
#   - Refuses to run at all if -TargetRepo resolves to anwisa's own repository - this script has
#     no self-offboarding mode, and anwisa's own branch protection is out of scope (Do Not
#     Change), same guard onboard.ps1 gives its own -AnwisaRepo.
#
# TEST SEAMS: every external read/write this script performs goes through Invoke-Gh (mockable,
# same convention as scripts/onboard.ps1). No test in this
# repository ever needs network access to exercise this file.
#
# Exit codes: 0 - fully offboarded and reverse-verified (branch protection converged to remove
# every manifest-named context, every generated file deleted from disk, the PAT secret is gone
# from the repository); 1 - not (yet) fully offboarded: branch protection did not converge, a
# generated file could not be deleted, the secret delete failed, or reverse-verification still
# finds a removed context required; 2 - usage/config error (missing tool, unresolvable path, no
# manifest found to invert, a `gh` call failed outright).

[CmdletBinding()]
param(
    # owner/repo of the consumer being offboarded. Required - checked at runtime inside
    # Invoke-OffboardMain, not declared [Parameter(Mandatory)] here: a top-level Mandatory
    # parameter blocks a bare dot-source (as scripts/tests/offboard.tests.ps1 performs, to reach
    # every function below without a top-level run) on a non-interactive host, which has no
    # prompt to answer - same reasoning as onboard.ps1's own -TargetRepo.
    [string]$TargetRepo,

    # Local checkout of the TARGET repository - the manifest is read from here and the
    # generated files are deleted from here, never inside this anwisa checkout. Defaults to the
    # current directory, matching onboard.ps1's own invocation shape ("run by a human, from the
    # consumer's own checkout").
    [string]$TargetPath = ".",

    # The anwisa repository this mechanism pins to. Never equal to -TargetRepo (checked below) -
    # this script has no self-offboarding mode. Not otherwise read: offboarding needs nothing
    # from anwisa's own tree, only the consumer's own manifest (AC-3 item 1).
    [string]$AnwisaRepo,

    [string]$Branch = "main",

    [string]$GhPath,

    # Runs only the reverse-verification check (step 5) against the CURRENT state of
    # -TargetRepo's branch protection and -TargetPath's manifest, without removing anything from
    # branch protection, deleting any file, or deleting the secret. Requires the manifest to
    # still be on disk - the same source of truth every other step reads (there is nothing to
    # verify "removed" without it naming what should have been removed).
    [switch]$VerifyOnly
)

$ErrorActionPreference = "Stop"

# ------------------------------------------------------------------------------------------
# Tool resolution and the mockable gh wrapper (same shape as scripts/onboard.ps1's own
# Invoke-Gh / Resolve-GhExe - stdout/stderr split for the same two reasons: a stderr banner
# must neither throw under Stop nor leak into JSON a caller parses).
# ------------------------------------------------------------------------------------------

function Resolve-GhExe([string]$GhPath) {
    if ($GhPath) { return $GhPath }
    $cmd = Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "'gh' was not found on PATH. Install the GitHub CLI - offboarding needs it for branch protection and the secret delete."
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
# Manifest read (AC-3 item 1: read the consumer's OWN manifest, never re-derive from anwisa's
# current gate manifest).
# ------------------------------------------------------------------------------------------

function Get-OffboardManifest {
    param([string]$TargetPath)
    $manifestPath = Join-Path $TargetPath ".anwisa/factory.json"
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        return [pscustomobject]@{ Found = $false; Path = $manifestPath; Manifest = $null }
    }
    $raw = Get-Content -LiteralPath $manifestPath -Raw
    $manifest = $raw | ConvertFrom-Json
    return [pscustomobject]@{ Found = $true; Path = $manifestPath; Manifest = $manifest }
}

# Same shape as onboard.ps1's own Get-RequiredContexts - "environment-contract" plus every
# gate id the manifest itself recorded as enabled (onboard.ps1's own gateSets.prGates /
# gateSets.treeGates), never anwisa's own current gate list.
function Get-ManifestRequiredContexts {
    param($Manifest)
    $prGates = @()
    $treeGates = @()
    if ($Manifest.gateSets) {
        if ($Manifest.gateSets.prGates) { $prGates = @($Manifest.gateSets.prGates) }
        if ($Manifest.gateSets.treeGates) { $treeGates = @($Manifest.gateSets.treeGates) }
    }
    return @("environment-contract") + $prGates + $treeGates
}

# ------------------------------------------------------------------------------------------
# Branch protection removal (AC-3 item 2). Read-modify-write, the mirror image of onboard.ps1's
# own Sync-BranchProtection: only REMOVES this mechanism's own contexts from whatever the
# consumer's own required_status_checks.contexts currently lists - never a wipe, and never a
# context this manifest does not name.
# ------------------------------------------------------------------------------------------

function Remove-BranchProtectionContexts {
    param([string]$TargetRepo, [string[]]$ContextsToRemove, [string]$Branch = "main")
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
    $toRemove = @($ContextsToRemove)
    $remaining = @($existingContexts | Where-Object { $toRemove -notcontains $_ })

    $strict = $true
    if ($protection.required_status_checks -and $null -ne $protection.required_status_checks.strict) {
        $strict = [bool]$protection.required_status_checks.strict
    }

    if ($remaining.Count -eq $existingContexts.Count) {
        # Nothing to remove - already offboarded (or never had these contexts required). Same
        # "converge, don't duplicate" property onboard.ps1's own Sync-BranchProtection gives the
        # forward direction: a re-run against a clean target is a no-op, not an error.
        return [pscustomobject]@{
            Ok       = $true
            Message  = "no manifest-named context was present on branch protection - nothing to remove"
            Removed  = @()
            Contexts = $existingContexts
        }
    }

    $payload = [ordered]@{
        strict   = $strict
        contexts = $remaining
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
    $removed = @($existingContexts | Where-Object { $toRemove -contains $_ })
    return [pscustomobject]@{
        Ok       = $true
        Message  = "removed context(s): $($removed -join ', '); remaining required contexts: $($remaining -join ', ')"
        Removed  = $removed
        Contexts = $remaining
    }
}

# ------------------------------------------------------------------------------------------
# Reverse-verification (AC-3 item 5): the same check onboard.ps1's own -ConformanceOnly
# performs, read backwards - confirms ZERO of the removed contexts remain required, rather than
# confirming they are present.
# ------------------------------------------------------------------------------------------

function Test-OffboardReverseVerification {
    param([string]$TargetRepo, [string[]]$ContextsToCheck, [string]$Branch = "main")
    $readResult = Invoke-Gh -GhArgs @("api", "repos/$TargetRepo/branches/$Branch/protection")
    if ($readResult.ExitCode -ne 0) {
        return [pscustomobject]@{
            Pass     = $false
            Findings = @("could not read branch protection for $TargetRepo`:$Branch to reverse-verify - $($readResult.StdErr)")
        }
    }
    $protection = $readResult.Output | ConvertFrom-Json
    $liveContexts = @()
    if ($protection.required_status_checks -and $protection.required_status_checks.contexts) {
        $liveContexts = @($protection.required_status_checks.contexts)
    }
    $stillRequired = @($ContextsToCheck | Where-Object { $liveContexts -contains $_ })
    if ($stillRequired.Count -gt 0) {
        return [pscustomobject]@{
            Pass     = $false
            Findings = @("still required on $TargetRepo`:$Branch after offboarding: $($stillRequired -join ', ') - branch protection did not converge (ADR-007 AC-3 item 5)")
        }
    }
    return [pscustomobject]@{ Pass = $true; Findings = @() }
}

# ------------------------------------------------------------------------------------------
# Generated-file deletion (AC-3 item 3). On-disk only - never commits or pushes (ADR-007
# "Invariant: the arrow never reverses"; same posture onboard.ps1's own final report line
# takes for the files it writes).
# ------------------------------------------------------------------------------------------

function Remove-OffboardGeneratedFiles {
    param([string]$TargetPath)
    $candidates = @(
        (Join-Path $TargetPath ".anwisa/factory.json"),
        (Join-Path $TargetPath ".github/workflows/anwisa-gates.yml"),
        (Join-Path $TargetPath ".github/workflows/anwisa-pin-bump.yml")
    )
    $deleted = [System.Collections.Generic.List[string]]::new()
    $alreadyAbsent = [System.Collections.Generic.List[string]]::new()
    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Force
            $deleted.Add($path)
        }
        else {
            $alreadyAbsent.Add($path)
        }
    }
    return [pscustomobject]@{
        Deleted       = @($deleted)
        AlreadyAbsent = @($alreadyAbsent)
    }
}

# ------------------------------------------------------------------------------------------
# PAT secret deletion (AC-3 item 4). Deletes the repository secret - not, and cannot be, a
# token revocation (onboard.ps1's Decision item 7: the token is minted by a person, outside any
# script this factory runs).
# ------------------------------------------------------------------------------------------

function Remove-ConsumerSecret {
    param([string]$TargetRepo, [string]$SecretName)
    $listResult = Invoke-Gh -GhArgs @("api", "repos/$TargetRepo/actions/secrets")
    $wasPresent = $false
    if ($listResult.ExitCode -eq 0) {
        $doc = $listResult.Output | ConvertFrom-Json
        $names = @($doc.secrets | ForEach-Object { $_.name })
        $wasPresent = $names -contains $SecretName
    }
    if (-not $wasPresent) {
        return [pscustomobject]@{
            Ok      = $true
            Message = "secret '$SecretName' was already absent on $TargetRepo - nothing to delete"
        }
    }
    $deleteResult = Invoke-Gh -GhArgs @("secret", "delete", $SecretName, "--repo", $TargetRepo)
    if ($deleteResult.ExitCode -ne 0) {
        return [pscustomobject]@{
            Ok      = $false
            Message = "gh secret delete failed for '$SecretName' on $TargetRepo - $($deleteResult.StdErr)"
        }
    }
    return [pscustomobject]@{
        Ok      = $true
        Message = "deleted repository secret '$SecretName' from $TargetRepo. This removes the secret from THIS repository only - it does NOT revoke the underlying PAT: that credential stays valid at GitHub until its own expiry or until a person revokes it by hand (ADR-007 AC-3 item 4, Decision item 7). If this consumer's read access must actually stop working, revoke the token itself at github.com/settings/tokens (or the fine-grained equivalent) - deleting this secret alone does not do that."
    }
}

# ------------------------------------------------------------------------------------------
# Main orchestration.
# ------------------------------------------------------------------------------------------

function Invoke-OffboardMain {
    param(
        [string]$TargetRepo,
        [string]$TargetPath,
        [string]$AnwisaRepo,
        [string]$Branch,
        [string]$GhPath,
        [switch]$VerifyOnly
    )

    if (-not $TargetRepo) { throw "offboard.ps1: -TargetRepo is required." }
    if ($TargetRepo -eq $AnwisaRepo) {
        throw "offboard.ps1: -TargetRepo cannot equal -AnwisaRepo ('$AnwisaRepo') - this script never offboards anwisa onto itself, and this repository's own branch protection is out of scope (same Do Not Change onboard.ps1 already gives its own -AnwisaRepo guard)."
    }

    $script:GhExe = Resolve-GhExe -GhPath $GhPath

    if (-not (Test-Path -LiteralPath $TargetPath)) {
        throw "offboard.ps1: -TargetPath '$TargetPath' does not exist."
    }
    $targetFull = (Resolve-Path -LiteralPath $TargetPath).Path

    Write-Host "== offboard.ps1: reading manifest =="
    $manifestResult = Get-OffboardManifest -TargetPath $targetFull
    if (-not $manifestResult.Found) {
        Write-Host "::error::no manifest found at '$($manifestResult.Path)' - nothing concrete to invert (this target may already be fully offboarded, or was never onboarded). offboard.ps1 refuses to guess a context list (ADR-007 AC-3 item 1)." -ForegroundColor Red
        return 2
    }
    $manifest = $manifestResult.Manifest
    $secretName = if ($manifest.secretName) { [string]$manifest.secretName } else { "ANWISA_READ_PAT" }
    $requiredContexts = Get-ManifestRequiredContexts -Manifest $manifest
    Write-Host "manifest read: $($manifestResult.Path)"
    Write-Host "contexts this manifest's onboarding added: $($requiredContexts -join ', ')"

    if ($VerifyOnly) {
        Write-Host "== offboard.ps1: -VerifyOnly - no branch protection, file, or secret will be changed by this run =="
        $verify = Test-OffboardReverseVerification -TargetRepo $TargetRepo -ContextsToCheck $requiredContexts -Branch $Branch
        foreach ($f in $verify.Findings) { Write-Host "::warning::$f" }
        if ($verify.Pass) {
            Write-Host "reverse-verification: OK - none of this manifest's contexts remain required on $TargetRepo`:$Branch"
            return 0
        }
        Write-Host "reverse-verification: NOT YET CLEAN - see the findings above" -ForegroundColor Red
        return 1
    }

    Write-Host "== offboard.ps1: branch protection =="
    $protectionResult = Remove-BranchProtectionContexts -TargetRepo $TargetRepo -ContextsToRemove $requiredContexts -Branch $Branch
    if ($protectionResult.Ok) {
        Write-Host "branch protection: $($protectionResult.Message)"
    }
    else {
        Write-Host "::warning::branch protection not converged: $($protectionResult.Message)"
    }

    Write-Host "== offboard.ps1: PAT secret =="
    $secretResult = Remove-ConsumerSecret -TargetRepo $TargetRepo -SecretName $secretName
    if ($secretResult.Ok) {
        Write-Host $secretResult.Message
    }
    else {
        Write-Host "::warning::$($secretResult.Message)"
    }

    Write-Host "== offboard.ps1: generated files =="
    $fileResult = Remove-OffboardGeneratedFiles -TargetPath $targetFull
    foreach ($p in $fileResult.Deleted) { Write-Host "deleted $p" }
    foreach ($p in $fileResult.AlreadyAbsent) { Write-Host "already absent: $p" }

    Write-Host "== offboard.ps1: reverse-verification =="
    $verify = Test-OffboardReverseVerification -TargetRepo $TargetRepo -ContextsToCheck $requiredContexts -Branch $Branch
    foreach ($f in $verify.Findings) { Write-Host "::warning::$f" }

    Write-Host ""
    Write-Host "== offboard.ps1: done / still manual =="
    if ($protectionResult.Ok) {
        Write-Host "DONE: branch protection converged - manifest-named contexts removed, every other required context left untouched"
    }
    else {
        Write-Host "STILL MANUAL: branch protection - $($protectionResult.Message)"
    }
    if ($secretResult.Ok) {
        Write-Host "DONE: $($secretResult.Message)"
    }
    else {
        Write-Host "STILL MANUAL: $($secretResult.Message)"
    }
    Write-Host "DONE: $($fileResult.Deleted.Count) generated file(s) deleted from $targetFull ($($fileResult.AlreadyAbsent.Count) already absent)"
    if ($verify.Pass) {
        Write-Host "DONE: reverse-verification - zero of this manifest's contexts remain required"
    }
    else {
        foreach ($f in $verify.Findings) { Write-Host "STILL MANUAL: $f" }
    }
    Write-Host "STILL MANUAL: review and commit the file deletions above from $targetFull, then push - offboard.ps1 never commits or pushes on its own (ADR-007 AC-3 item 3 / 'Invariant: the arrow never reverses')."
    Write-Host "STILL MANUAL: the PAT token itself is not revoked by this script - revoke it by hand at GitHub if this consumer's read access must actually stop (ADR-007 AC-3 item 4)."

    if ($protectionResult.Ok -and $secretResult.Ok -and $verify.Pass) {
        return 0
    }
    return 1
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $AnwisaRepo) {
        . (Join-Path $PSScriptRoot 'lib/supplier-repo.ps1')
        $AnwisaRepo = Get-AnwisaSupplierRepo
    }
    exit (Invoke-OffboardMain -TargetRepo $TargetRepo -TargetPath $TargetPath -AnwisaRepo $AnwisaRepo -Branch $Branch -GhPath $GhPath -VerifyOnly:$VerifyOnly)
}
