# Function Duplication Check: a function defined in more than one file under
# scripts/ is a build failure, not a style nit.
#
# THE DEFECT CLASS. No gate here has ever caught copy-paste plumbing. The measured cost when
# this gate was proposed: Resolve-GhExe in 26+ files, Invoke-Gh in 21+, Resolve-Repo in 17+ -
# and the copies had already drifted apart (see the scripts/lib/gh.ps1 unification issue).
# Every new script that talks to GitHub copies its plumbing from whichever neighbour is handiest,
# and nothing before this gate ever told anyone that had happened again.
#
# THE CRITERION (deliberately simple): `^function <Name>` - a
# PowerShell function DECLARATION, matched by name only, not by body. Two files that each define
# `function Resolve-Repo` are a violation even if their bodies differ (in fact ESPECIALLY then -
# that is the drifted-copy failure the gh.ps1 unification exists to fix). Two files that both happen to call the
# same already-shared function are not a violation - only the declaration counts. This is
# stricter and more precise than a text-clone detector (jscpd and friends): it does not false-
# positive on two structurally similar but semantically different gate scripts, and it does not
# miss a copy whose body has since diverged.
#
# SCOPE. Every tracked *.ps1 file under scripts/, EXCLUDING scripts/tests/** (two options
# for test helpers/fixtures: an allowlist entry, or excluded by path - this file takes the
# simpler of the two, excluded by path). `git ls-files`, not a filesystem walk: the working tree
# can hold ignored/untracked scratch files that were never meant to gate anything.
#
# THE BASELINE. This gate depends on the scripts/lib/gh.ps1 unification: until that lands,
# dozens of function names are genuinely defined in more than one file, and a gate with zero
# tolerance would be red on day one by construction - not useful to anyone. There are two ways
# out: wait for the unification, or start from a baseline that must only shrink -
# the baseline approach already applied in link-check-baseline.json. This file takes the
# second path, with the SAME fingerprint+count ratchet mechanic scripts/link-check.ps1 already
# uses (that file's own header explains the mechanic in full; not repeated here beyond what
# differs). scripts/function-duplication-baseline.json is this gate's "allowlist" (AC-2): every
# entry names the duplicated function, the files it is currently defined in, a COUNT (the number
# of files baselined - see below), and a REQUIRED, non-empty `reason` - a baseline entry with no
# reason is a malformed baseline (exit 2), not a silent pass, because AC-2 is "an explicit file
# with a justification per entry", not "a bag of names nobody has to explain". Ideally empty
# (AC-2); today it is not, because the unification has not landed yet - every current entry's
# reason says so.
#
# THE RATCHET, PRECISELY. Each baseline entry's fingerprint is derived from the function name
# alone (not from the file list - the set of files a name is duplicated in can shift as the
# codebase moves without that being a NEW violation, same as link-check's fingerprint is rule+
# source+target and never a line number). A function name already in the baseline may currently
# be defined in AT MOST the baselined `count` of files without reddening the gate - fewer files
# is an improvement (reported, not required to be captured by hand); MORE files than baselined,
# or a function name with no baseline entry at all (baseline count 0) that is now duplicated, is
# a NEW violation and fails the gate. This is what makes the debt "only shrink": nothing this
# gate does can ever raise a baselined count, only a hand-edit (or -WriteBaseline, an explicit,
# reviewed act) can.
#
# Usage:
#   .\scripts\function-duplication-check.ps1                  # gate: exit 1 if any NEW violation
#   .\scripts\function-duplication-check.ps1 -WriteBaseline   # (re)write the baseline from the
#                                                               # current state - an owner/agent
#                                                               # decision made in its own commit,
#                                                               # never a side effect of a green run.
#
# Exit codes, same convention as every other gate here (skill dev-process 1.4): 0 - no new
# duplication; 1 - at least one NEW duplicate function, or a malformed baseline entry; 2 - the run
# could not determine the answer (git unavailable, baseline unreadable as JSON, empty scan).

[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$BaselinePath,
    [switch]$WriteBaseline
)

$ErrorActionPreference = "Stop"

. "$PSScriptRoot/lib/gate-scan.ps1"
. "$PSScriptRoot/lib/legacy-env.ps1"

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')

if (-not $BaselinePath) { $BaselinePath = Join-Path $PSScriptRoot "function-duplication-baseline.json" }

# Full-line/block comments stripped before scanning: a
# `function Foo {` written inside a comment (documenting a removed helper, say) must never count
# as a real declaration. Named distinctly from other files' comment strippers on purpose - two functions
# with the same name in two files is exactly the defect class this gate exists to catch, and this
# script must not trip its own gate.
function Remove-FunctionDuplicationCommentText([string]$Text) {
    $stripped = [regex]::Replace($Text, '(?sm)^[ \t]*<#.*?#>', '')
    $kept = foreach ($line in ($stripped -split "`r?`n")) {
        if ($line -match '^\s*#') { continue }
        $line
    }
    return ($kept -join "`n")
}

# `function Name {`, `function global:Name {`, `function script:Name`, brace on the same line or
# the next - the brace is not required by the regex at all, since PowerShell allows either. Scope
# prefix is captured but discarded: `function script:Resolve-Repo` and `function Resolve-Repo` in
# two different files are the same declared name colliding, which is exactly what the
# `^function <Name>` criterion means.
$script:FunctionDeclRegex = [regex]'(?m)^[ \t]*function\s+(?:global:|script:|local:)?([A-Za-z_][A-Za-z0-9_-]*)'

function Get-FunctionDuplicationTrackedFiles([string]$RepoRootPath) {
    Push-Location $RepoRootPath
    try {
        $tracked = @(& git ls-files)
        if ($LASTEXITCODE -ne 0) { throw "'git ls-files' failed in $RepoRootPath" }
    }
    finally { Pop-Location }

    $tracked = @($tracked | Where-Object { $_ } | ForEach-Object { $_.Replace('\', '/') })
    return @($tracked | Where-Object {
            $_.StartsWith('scripts/') -and $_.EndsWith('.ps1') -and -not $_.StartsWith('scripts/tests/')
        } | Sort-Object)
}

# Returns the set of DISTINCT function names declared in one file - a name declared twice in the
# SAME file (a defect of its own, but not this gate's AC, which only asks about a function
# defined in more than one FILE) only ever contributes that file once to the cross-file map below.
function Get-FunctionDuplicationNamesInFile([string]$RepoRootPath, [string]$RelPath) {
    $full = Join-Path $RepoRootPath ($RelPath -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return @() }
    $raw = Get-Content -LiteralPath $full -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    $code = Remove-FunctionDuplicationCommentText $raw
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($m in $script:FunctionDeclRegex.Matches($code)) {
        $name = $m.Groups[1].Value
        if (-not $names.Contains($name)) { $names.Add($name) }
    }
    return @($names)
}

# Same SHA256-over-char1-joined-fields construction as scripts/link-check.ps1's
# Get-LinkFingerprint, for the same reason (a stable, engine-independent key that survives an
# unrelated line shifting elsewhere in the file). The material here is deliberately just the rule
# tag and the lowercased function name - never the file list, which is allowed to shift under a
# baselined name without that being a new violation (see this file's own header, "THE RATCHET").
function Get-FunctionDuplicationFingerprint([string]$FunctionName) {
    $sep = [string][char]1
    $material = @('FUNC-DUP-001', $FunctionName.ToLowerInvariant()) -join $sep
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($material)
        $hash = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

# Returns $null (not throw) for "file absent" - a fresh repository has no baseline yet, and that
# is a legitimate, ideal state (AC-2's own "ideally empty"), not a config error. A present-but-
# unparseable file, or one whose entries fail the "reason is required" rule, IS an error - see the
# two throw sites below - because a baseline this gate cannot trust is worse than none: it would
# either silently forgive real new duplication or silently reject legacy debt as new.
function Read-FunctionDuplicationBaseline([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    $parsed = $null
    try {
        $parsed = $raw | ConvertFrom-Json
    }
    catch {
        throw "malformed baseline JSON at $Path`: $($_.Exception.Message)"
    }
    $entries = @($parsed | ForEach-Object { $_ })
    foreach ($e in $entries) {
        if ([string]::IsNullOrWhiteSpace([string]$e.functionName)) {
            throw "baseline entry at $Path is missing a required 'functionName' string"
        }
        if ([string]::IsNullOrWhiteSpace([string]$e.reason)) {
            throw "baseline entry '$($e.functionName)' at $Path is missing a required, non-empty 'reason' (AC-2: an allowlist entry must carry its own justification)"
        }
    }
    return $entries
}

function Get-FunctionDuplicationBaselineCounts($Baseline) {
    $counts = @{}
    foreach ($b in $Baseline) {
        $fp = Get-FunctionDuplicationFingerprint ([string]$b.functionName)
        $c = if ($b.PSObject.Properties.Name -contains 'count' -and $b.count) { [int]$b.count } else { 1 }
        if ($counts.ContainsKey($fp)) { $counts[$fp] = [Math]::Max($counts[$fp], $c) } else { $counts[$fp] = $c }
    }
    return $counts
}

function Invoke-FunctionDuplicationCheckMain {
    [CmdletBinding()]
    param(
        [string]$RepoRoot,
        [string]$BaselinePath,
        [switch]$WriteBaseline
    )

    try {
        Write-Host "== Function Duplication Check ==" -ForegroundColor Cyan

        $files = @(Get-FunctionDuplicationTrackedFiles $RepoRoot)

        # scripts/ is never legitimately empty of .ps1 files in this repository (verify.ps1 and
        # this very script both live there) - an empty result means the scan itself broke
        # (wrong -RepoRoot, scripts/ moved), not that there is nothing to check.
        Assert-GateScanNonEmpty -Gate 'function-duplication-check' -Scanned $files.Count `
            -What 'scripts/**/*.ps1 file(s) (excluding scripts/tests/)' `
            -Hint 'scripts/ moved, -RepoRoot points at the wrong tree, or every file is now under scripts/tests/'

        # name -> distinct file list, in scan order (files are already sorted).
        $byName = [ordered]@{}
        foreach ($rel in $files) {
            foreach ($name in (Get-FunctionDuplicationNamesInFile $RepoRoot $rel)) {
                if (-not $byName.Contains($name)) { $byName[$name] = [System.Collections.Generic.List[string]]::new() }
                if (-not $byName[$name].Contains($rel)) { $byName[$name].Add($rel) }
            }
        }

        $duplicated = [ordered]@{}
        foreach ($name in $byName.Keys) {
            if ($byName[$name].Count -gt 1) { $duplicated[$name] = @($byName[$name]) }
        }

        if ($WriteBaseline) {
            $entries = @()
            foreach ($name in $duplicated.Keys) {
                $entries += [pscustomobject]@{
                    functionName = $name
                    files        = $duplicated[$name]
                    count        = $duplicated[$name].Count
                    reason       = "legacy duplication predating this gate; collapse tracked by the scripts/lib/gh.ps1 unification or its successor"
                    capturedAt   = (Get-Date).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
                    capturedBy   = $(if ($agent = Get-AnwisaEnv -Name 'ANWISA_AGENT') { $agent } else { 'unknown' })
                }
            }
            $json = if ($entries.Count -eq 0) { '[]' } else { $entries | ConvertTo-Json -Depth 5 }
            [System.IO.File]::WriteAllText($BaselinePath, $json, [System.Text.UTF8Encoding]::new($false))
            Write-Host ("Baseline written: {0} entr{1} -> {2}" -f $entries.Count, $(if ($entries.Count -eq 1) { 'y' } else { 'ies' }), $BaselinePath) -ForegroundColor Yellow
            return 0
        }

        $baseline = Read-FunctionDuplicationBaseline $BaselinePath
        $baselineCounts = Get-FunctionDuplicationBaselineCounts $baseline
        $baselineNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($baseline | ForEach-Object { [string]$_.functionName }))

        $newViolations = [System.Collections.Generic.List[pscustomobject]]::new()
        $legacy = [System.Collections.Generic.List[pscustomobject]]::new()
        foreach ($name in $duplicated.Keys) {
            $fp = Get-FunctionDuplicationFingerprint $name
            $currentCount = $duplicated[$name].Count
            $baselineCount = if ($baselineCounts.ContainsKey($fp)) { $baselineCounts[$fp] } else { 0 }
            if ($currentCount -gt $baselineCount) {
                $newViolations.Add([pscustomobject]@{ FunctionName = $name; Files = $duplicated[$name]; CurrentCount = $currentCount; BaselineCount = $baselineCount })
            }
            else {
                $legacy.Add([pscustomobject]@{ FunctionName = $name; Files = $duplicated[$name]; CurrentCount = $currentCount; BaselineCount = $baselineCount })
            }
        }

        $resolved = @($baselineNames | Where-Object { -not $duplicated.Contains($_) })

        if ($legacy.Count -gt 0) {
            Write-Host ("Legacy (baselined, not gated): {0} function name(s)" -f $legacy.Count) -ForegroundColor DarkGray
            foreach ($l in $legacy) {
                Write-Host ("  - {0}  ({1} file(s); baseline allows {2})" -f $l.FunctionName, $l.CurrentCount, $l.BaselineCount) -ForegroundColor DarkGray
            }
        }
        if ($resolved.Count -gt 0) {
            Write-Host ("Resolved since baseline capture (baseline may be shrunk): {0}" -f $resolved.Count) -ForegroundColor Green
            foreach ($r in $resolved) { Write-Host "  - $r" -ForegroundColor Green }
        }

        if ($newViolations.Count -gt 0) {
            Write-Host ""
            Write-Host ("NEW duplicate function(s): {0}" -f $newViolations.Count) -ForegroundColor Red
            foreach ($v in $newViolations) {
                Write-Host ("  {0}  defined in {1} file(s) (baseline allows {2}):" -f $v.FunctionName, $v.CurrentCount, $v.BaselineCount) -ForegroundColor Red
                foreach ($f in $v.Files) { Write-Host "    - $f" -ForegroundColor Red }
            }
            Write-Host ''
            Write-Host 'A function defined in more than one file is new debt, not automatically legacy - move it' -ForegroundColor Red
            Write-Host 'into scripts/lib/ and have every caller dot-source the one copy, or (if this really is' -ForegroundColor Red
            Write-Host 'pre-existing debt being captured for the first time) run -WriteBaseline in its own commit,' -ForegroundColor Red
            Write-Host 'with a real reason, never as a side effect of a passing run.' -ForegroundColor Red
            return 1
        }

        Write-Host 'ok: no new function duplication' -ForegroundColor Green
        return 0
    }
    catch {
        Write-Host ""
        Write-Host "function-duplication-check.ps1 failed: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-FunctionDuplicationCheckMain -RepoRoot $RepoRoot -BaselinePath $BaselinePath -WriteBaseline:$WriteBaseline)
}
