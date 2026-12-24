# Compare the hook scripts referenced by the live user settings with origin/main.
# Claude Code executes ${CLAUDE_PROJECT_DIR} hooks from the current checkout,
# so a stale checkout can silently keep an older policy (or point at a missing script).
# Exit codes: 0 in sync (behind/ahead alone is not drift), 1 a hook file missing/different, 2 the check could not determine the answer.

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RepoRoot,
    [string]$SettingsPath
)

$ErrorActionPreference = 'Stop'

function Find-LiveSettingsFile {
    param(
        [Parameter(Mandatory)][string]$StartDir,
        [string]$ExcludeDirectory
    )

    $current = [System.IO.DirectoryInfo](Resolve-Path -LiteralPath $StartDir).Path
    $candidates = [System.Collections.Generic.List[string]]::new()
    while ($null -ne $current) {
        $candidate = Join-Path $current.FullName '.claude/settings.json'
        $isExcluded = $false
        if ($ExcludeDirectory) {
            $excludeFull = [System.IO.Path]::GetFullPath($ExcludeDirectory).TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
            $candidateFull = [System.IO.Path]::GetFullPath($candidate)
            $isExcluded = $candidateFull.StartsWith($excludeFull + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)
        }
        if (-not $isExcluded -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { $candidates.Add($candidate) }
        $current = $current.Parent
    }
    if ($candidates.Count -gt 0) { return $candidates[0] }
    return $null
}

function Get-ConfiguredProjectHookPaths {
    param([Parameter(Mandatory)][string]$Path)

    $settings = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    $strings = [System.Collections.Generic.List[string]]::new()
    $visit = $null
    $visit = {
        param($Value)
        if ($Value -is [string]) { $strings.Add($Value); return }
        if ($Value -is [System.Collections.IDictionary]) {
            foreach ($item in $Value.Values) { & $visit $item }
            return
        }
        if ($Value -is [System.Collections.IEnumerable]) {
            foreach ($item in $Value) { & $visit $item }
        }
    }
    & $visit $settings

    $paths = foreach ($text in $strings) {
        foreach ($match in [regex]::Matches($text, '(?i)(?:\$\{CLAUDE_PROJECT_DIR\}|\$CLAUDE_PROJECT_DIR)[/\\]+(?:[^"''\s]+[/\\]+)?(scripts[/\\]+hooks[/\\]+[A-Za-z0-9_.-]+\.ps1)')) {
            ($match.Groups[1].Value -replace '\\', '/')
        }
    }
    return @($paths | Sort-Object -Unique)
}

function Invoke-HookSyncGit {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string[]]$Arguments)
    $output = & git -C $Root @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        throw "git $($Arguments -join ' ') failed (exit $code): $($output -join ' ')"
    }
    return @($output)
}

function Get-HookWorktreeSyncResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$SettingsPath
    )

    $root = (Resolve-Path -LiteralPath $RepoRoot).Path
    if (-not (Test-Path -LiteralPath $SettingsPath -PathType Leaf)) { throw "live settings file not found: $SettingsPath" }
    $hookPaths = @(Get-ConfiguredProjectHookPaths -Path $SettingsPath)
    if ($hookPaths.Count -eq 0) { throw 'live settings contain no ${CLAUDE_PROJECT_DIR}/.../scripts/hooks/*.ps1 command paths' }

    Invoke-HookSyncGit -Root $root -Arguments @('fetch', '--quiet', 'origin', 'main:refs/remotes/origin/main') | Out-Null
    $counts = (Invoke-HookSyncGit -Root $root -Arguments @('rev-list', '--left-right', '--count', 'origin/main...HEAD')) -join ''
    if ($counts -notmatch '^\s*(\d+)\s+(\d+)\s*$') { throw "cannot parse origin/main...HEAD commit counts: $counts" }
    $behind = [int]$Matches[1]
    $ahead = [int]$Matches[2]

    $missing = [System.Collections.Generic.List[string]]::new()
    $different = [System.Collections.Generic.List[string]]::new()
    foreach ($path in $hookPaths) {
        $localPath = Join-Path $root ($path -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path -LiteralPath $localPath -PathType Leaf)) {
            $missing.Add($path)
            continue
        }
        $diff = & git -C $root diff --quiet origin/main -- $path
        $diffCode = $LASTEXITCODE
        if ($diffCode -eq 1) { $different.Add($path) }
        elseif ($diffCode -ne 0) { throw "git diff origin/main -- $path failed (exit $diffCode)" }
    }

    [pscustomobject]@{
        Behind = $behind
        Ahead = $ahead
        Missing = @($missing)
        Different = @($different)
        HookPaths = $hookPaths
    }
}

# Drift is a hook script that is missing or differs from origin/main. Commits the
# checkout is behind/ahead by that leave every configured hook identical are reported in the
# line but are not drift - the loop's maintenance step otherwise failed on every origin/main push.
function Test-HookWorktreeDrift {
    param([Parameter(Mandatory)]$Result)
    return ($Result.Missing.Count -gt 0) -or ($Result.Different.Count -gt 0)
}

function Invoke-HookWorktreeSyncCheckMain {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RepoRoot, [string]$SettingsPath)

    try {
        if (-not $SettingsPath) {
            $root = (Resolve-Path -LiteralPath $RepoRoot).Path
            $commonGitDir = (Invoke-HookSyncGit -Root $root -Arguments @('rev-parse', '--path-format=absolute', '--git-common-dir')) -join ''
            $commonRoot = Split-Path -Parent $commonGitDir
            $SettingsPath = Find-LiveSettingsFile -StartDir $root -ExcludeDirectory $commonRoot
        }
        if (-not $SettingsPath) { throw 'could not find an ancestor .claude/settings.json outside the repository' }
        $result = Get-HookWorktreeSyncResult -RepoRoot $RepoRoot -SettingsPath $SettingsPath
    }
    catch {
        Write-Host "HOOK-COPY: unavailable ($($_.Exception.Message))" -ForegroundColor Red
        return 2
    }

    $details = @()
    if ($result.Missing.Count) { $details += 'missing=' + ($result.Missing -join ',') }
    if ($result.Different.Count) { $details += 'different=' + ($result.Different -join ',') }
    if (-not $details.Count) { $details = @('files=in-sync') }
    $line = "HOOK-COPY: behind=$($result.Behind) ahead=$($result.Ahead) " + ($details -join ' ')
    $hasDrift = Test-HookWorktreeDrift -Result $result
    Write-Host $line -ForegroundColor $(if ($hasDrift) { 'Yellow' } else { 'Green' })
    if ($hasDrift) { return 1 }
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-HookWorktreeSyncCheckMain -RepoRoot $RepoRoot -SettingsPath $SettingsPath)
}
