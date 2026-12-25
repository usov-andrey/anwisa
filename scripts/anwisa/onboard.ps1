#Requires -Version 7
<#
.SYNOPSIS
Create a new Sortie install from a non-secret render receipt. Never start a service.
.DESCRIPTION
Checks reviewer write access (or a pending write invitation; for GitHub Apps in the receipt,
that each App can mint a token for the repository), clones the target and the
pinned Anwisa supplier, renders and validates the install, and creates its queue labels.
AnwisaSource and RepositorySource accept git URLs or local repositories for offline rehearsal.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InputsFile,
    [Parameter(Mandatory)][string]$SortieBinary,
    [string]$AnwisaSource = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)),
    [string]$RepositorySource
)

$ErrorActionPreference = 'Stop'

function Invoke-OnboardNative([string]$Exe, [string[]]$Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Onboarding command failed: $Exe (exit $LASTEXITCODE)" }
}

function Get-OnboardGitHubJson([string[]]$Arguments) {
    $result = & gh api @Arguments 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return (($result -join "`n") | ConvertFrom-Json)
}

function Assert-OnboardReviewer([string]$Repo, [string]$Reviewer) {
    $permission = Get-OnboardGitHubJson @("repos/$Repo/collaborators/$Reviewer/permission")
    if ($permission.permission -in @('write', 'maintain', 'admin') -or $permission.user.permissions.push -eq $true) { return }
    $pages = Get-OnboardGitHubJson @('--paginate', '--slurp', "repos/$Repo/invitations?per_page=100")
    foreach ($page in $pages) {
        foreach ($invitation in $page) {
            if ($invitation.invitee.login -ieq $Reviewer -and $invitation.permissions -in @('write', 'maintain', 'admin')) {
                Write-Host "Reviewer $Reviewer has a pending write invitation; accept it before running reviews."
                return
            }
        }
    }
    throw "Reviewer $Reviewer needs write access to $Repo or a pending write invitation. Grant access and retry; if already granted, check that gh can read collaborator permissions and invitations."
}

# State labels the install writes: the receipt's written_labels set of the pinned label map
# (3.1 rename, release A; legacy when omitted). The engine and the rendered hooks add exactly
# these names, so a repository that holds the other name of a pair instead is refused before
# installing: onboarding never recreates a renamed label and never installs writers whose
# targets are absent. A pin older than the map creates the legacy set.
function Get-OnboardStateLabels([string]$Template, [object]$Inputs) {
    $map = Join-Path $Template 'label-names.json'
    $legacy = @('sortie', 'sortie-review', 'sortie-done', 'sortie-stuck') | ForEach-Object { "anwisa:$_" }
    if (-not (Test-Path -LiteralPath $map -PathType Leaf)) { return $legacy }
    $written = if ($Inputs.written_labels) { [string]$Inputs.written_labels } else { 'legacy' }
    if ($written -notin @('legacy', 'anwisa')) { throw 'written_labels must be legacy or anwisa.' }
    $other = if ($written -eq 'legacy') { 'anwisa' } else { 'legacy' }
    $pairs = @((Get-Content -LiteralPath $map -Raw -Encoding UTF8 | ConvertFrom-Json).labels |
        Where-Object { $_.role -in @('active', 'handoff', 'done', 'stuck') })
    $present = @(& gh api "repos/$($Inputs.repo)/labels?per_page=100" --paginate --jq '.[].name')
    if ($LASTEXITCODE -ne 0) { throw "Reading the labels of $($Inputs.repo) failed." }
    $conflicts = @($pairs | Where-Object { $present -notcontains $_.$written -and $present -contains $_.$other } |
        ForEach-Object { "$($_.$other) instead of $($_.$written)" })
    if ($conflicts) {
        throw "$($Inputs.repo) has $($conflicts -join ', '); written_labels $written would write absent labels. " +
            "Set written_labels to $other when every state label uses that set; otherwise finish or roll back the rename first."
    }
    return @($pairs | ForEach-Object { $_.$written })
}

$scratch = $null
try {
    foreach ($tool in @('python3', 'git', 'gh')) { Get-Command $tool -CommandType Application -ErrorAction Stop | Out-Null }
    $inputs = Get-Content -LiteralPath $InputsFile -Raw -Encoding UTF8 | ConvertFrom-Json
    # A reviewer App names its own login; the render checks an explicit reviewer_login against it.
    $reviewer = if ($inputs.reviewer_app) { "$($inputs.reviewer_app.slug)[bot]" } else { [string]$inputs.reviewer_login }
    if ($inputs.repo -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or
        $reviewer -notmatch '^[A-Za-z0-9_-]+(\[bot\])?$' -or
        -not $inputs.trusted_authors -or (-not $inputs.reviewer_app -and $reviewer -notin $inputs.trusted_authors)) {
        throw 'Inputs need repo (owner/name), trusted_authors, and either reviewer_app or a reviewer_login listed in trusted_authors.'
    }
    $destination = [string]$inputs.directory
    if ($destination -notmatch '^/[A-Za-z0-9_./-]+$' -or $destination.Split('/') -contains '..') {
        throw 'directory must be an absolute path without spaces, parent traversal or shell metacharacters.'
    }
    if ((Test-Path -LiteralPath $destination) -and
        (-not (Test-Path -LiteralPath $destination -PathType Container) -or
         @(Get-ChildItem -LiteralPath $destination -Force).Count -gt 0)) {
        throw 'Install directory must be new or empty; existing installs are never overwritten.'
    }
    $binary = (Resolve-Path -LiteralPath $SortieBinary).Path
    if (-not $inputs.reviewer_app) { Assert-OnboardReviewer -Repo $inputs.repo -Reviewer $reviewer }
    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('anwisa-onboard-' + [guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($scratch) | Out-Null
    $supplier = Join-Path $scratch 'anwisa'
    Invoke-OnboardNative git @('clone', '--no-hardlinks', '--', $AnwisaSource, $supplier)
    $pin = if ($inputs.anwisa_pin) { [string]$inputs.anwisa_pin } else {
        (& git -C $supplier rev-parse HEAD | Out-String).Trim()
    }
    if ($pin -notmatch '^[0-9a-f]{40}$') { throw 'anwisa_pin must be a full commit SHA or null for the source HEAD.' }
    Invoke-OnboardNative git @('-C', $supplier, 'checkout', '--detach', $pin)
    $template = @('scripts/anwisa/mac', 'scripts/sortie/mac') |
        ForEach-Object { Join-Path $supplier $_ } |
        Where-Object { Test-Path -LiteralPath (Join-Path $_ 'render.py') -PathType Leaf } |
        Select-Object -First 1
    if (-not $template) { throw 'Pinned template missing.' }
    $render = Join-Path $scratch 'render'
    Invoke-OnboardNative python3 @('-B', (Join-Path $template 'render.py'), '--inputs',
                                   (Resolve-Path -LiteralPath $InputsFile).Path, '--output', $render)
    # An App is not a collaborator: its access is a token it can mint for this repository.
    # The check runs from this checkout, because a pinned older template does not have it.
    $checks = Join-Path $PSScriptRoot 'mac'
    foreach ($app in @(
            @{ Config = 'app.json'; Command = @((Join-Path $checks 'app-token.py'), 'check') },
            @{ Config = 'reviewer-app.json'; Command = @(, (Join-Path $checks 'reviewer-app.py')) })) {
        $config = Join-Path $render $app.Config
        if (-not (Test-Path -LiteralPath $config -PathType Leaf)) { continue }
        $command = $app.Command + $config
        & python3 -B @command
        if ($LASTEXITCODE -ne 0) {
            throw "The GitHub App in $($app.Config) cannot reach $($inputs.repo). Add the repository to that App's installation (GitHub Settings, Applications, Configure, Repository access) and retry."
        }
    }
    # Sign a scratch copy before creating an install; preserve the caller's input binary.
    $stagedBinary = Join-Path $scratch 'sortie'
    Copy-Item -LiteralPath $binary -Destination $stagedBinary
    if (Test-Path -LiteralPath (Join-Path $template 'sign-sortie.py')) {
        Invoke-OnboardNative python3 @('-I', '-B', (Join-Path $template 'sign-sortie.py'), $stagedBinary)
    }
    $binary = $stagedBinary
    $labels = @(Get-OnboardStateLabels -Template $template -Inputs $inputs) +
        @('stage-review', 'decide', 'cross-cutting' | ForEach-Object { "anwisa:$_" }) + @('main-red')
    if (-not $RepositorySource) { $RepositorySource = "https://github.com/$($inputs.repo).git" }
    [IO.Directory]::CreateDirectory($destination) | Out-Null
    Invoke-OnboardNative git @('clone', '--no-hardlinks', '--', $RepositorySource, (Join-Path $destination 'repo'))
    # Sortie validate creates workspace.root; clone the target before probing it.
    # Validation needs only a nonempty environment reference, never a live credential.
    $oldValidationToken = $env:SORTIE_GH_TOKEN
    try {
        $env:SORTIE_GH_TOKEN = 'validation-only'
        Invoke-OnboardNative $binary @('validate', '--format', 'json', (Join-Path $render 'WORKFLOW.md'))
    }
    finally { $env:SORTIE_GH_TOKEN = $oldValidationToken }
    Move-Item -LiteralPath $supplier -Destination (Join-Path $destination 'anwisa')
    Get-ChildItem -LiteralPath $render -Force | Copy-Item -Destination $destination -Recurse
    [IO.Directory]::CreateDirectory((Join-Path $destination 'bin')) | Out-Null
    Copy-Item -LiteralPath $binary -Destination (Join-Path $destination 'bin/sortie')
    Invoke-OnboardNative python3 @('-B', (Join-Path $destination 'install-drift.py'), '--validate-setup')
    foreach ($label in $labels) {
        Invoke-OnboardNative gh @('label', 'create', $label, '--repo', $inputs.repo, '--color', '0E8A16', '--force')
    }
    Write-Host "Installed and validated: $destination. Review permissions and agent settings before starting Sortie."
}
catch {
    Write-Error $_ -ErrorAction Continue
    exit 1
}
finally {
    if ($scratch -and (Test-Path -LiteralPath $scratch)) { Remove-Item -LiteralPath $scratch -Recurse -Force }
}
