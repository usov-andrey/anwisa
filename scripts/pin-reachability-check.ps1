# Pin Reachability Check: no historical-commit pin in scripts/tests/** may
# point at a commit `main` cannot reach.
#
# Why this exists. scripts/tests/*.tests.ps1 pins several historical commits by SHA to prove a
# gate would have caught a defect before the fix that closed it (same before/after proof style
# throughout this suite - see scripts/tests/pre-push-pushed-ref.tests.ps1 and
# scripts/tests/pre-push-stale-main.tests.ps1). One of those pins was found
# (a PR's branch head BEFORE its squash-merge) pointing at a commit that is NOT an ancestor
# of `main` - it survived only because the branch that produced it,
# `fix/issue-131-pre-push-stale-main`, had not been deleted yet. An ordinary branch cleanup (the
# kind nobody thinks twice about) would have deleted the object outright, and the pinning test
# would have started failing on a git error instead of its own assertion - a proof of a fixed
# defect quietly turning into an unrelated infrastructure failure. (That specific pin was fixed
# separately, by baking the pinned text in as a literal instead - see
# scripts/tests/pre-push-stale-main.tests.ps1's $script:PreDivergenceFixHookText.)
#
# Checked every pin in the repository at authoring time: three landed on `main` directly (fine),
# one was exactly that pre-squash branch head. The rule the working pins already
# follow ("pin something `main` will always be able to reach") is not written down anywhere a
# human is required to check it against before adding a new pin, so it is enforced here instead
# (skill dev-process §1.4's "a check that isn't a build failure is not a check" reasoning,
# same mechanic as scripts/link-check.ps1's dangling-reference gate).
#
# Scope: every 40-hex-character token in every *.ps1 and *.py file under scripts/tests/
# (recursively - helpers/ and the Python template fixtures included), by design AC-3's own wording ("any forty-character hex hash in tests"), not
# just ones assigned to a variable named like a commit pin - a bare literal in a comment rots
# exactly the same way a variable's value does (see the comment above
# $script:PreDivergenceFixHookText in pre-push-stale-main.tests.ps1 for a case that deliberately
# avoids spelling one out for this reason). The all-zero SHA
# (0000000000000000000000000000000000000000) is git's own "no such commit" sentinel used in the
# pre-push protocol and in ref-deletion pushes - never a commit pin - and is excluded outright,
# not treated as a violation.
#
# Also the `pin` of the repository's own .anwisa/factory.json when it names the repository as its
# own supplier (targetRepo equals anwisaRepo): that pin is then a commit of this repository and
# rots the same way. A consumer's manifest pins another repository and is not checked here.
#
# Usage (defaults are the real project; -RepoRoot/-Ref/-Scope exist for scripts/tests fixtures):
#   .\scripts\pin-reachability-check.ps1                 # gate: exit 1 if any pin is unreachable

[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$Ref = 'origin/main',
    [string]$Scope = 'scripts/tests',
    [string]$GitHubRepo
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/lib/gate-scan.ps1"
. "$PSScriptRoot/lib/transient-fixture.ps1"
. "$PSScriptRoot/lib/tracked-scan.ps1"

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')

Write-Host '== Pin Reachability Check ==' -ForegroundColor Cyan

$scopeFull = Join-Path $RepoRoot ($Scope -replace '/', '\')

# A missing scope directory used to print a green "nothing to scan" line and
# exit 0. That is the empty-scan defect verbatim - a renamed or moved scripts/tests makes this gate
# report success without reading a line. The scope is a real, permanent directory of this
# repository; its absence is a broken invocation, not an empty result.
if (-not (Test-Path -LiteralPath $scopeFull)) {
    Assert-GateScanNonEmpty -Gate 'pin-reachability' -What "*.ps1/*.py file(s) under $Scope" -Scanned 0 `
        -Hint "the scope directory '$Scope' does not exist under $RepoRoot"
}

# Never a real commit - git's own null-OID sentinel (ref deletion / "no such commit" in the
# pre-push protocol). Compared case-insensitively, same as every other SHA here.
$script:NullOid = '0000000000000000000000000000000000000000'

# `(?<![0-9a-fA-F])...(?![0-9a-fA-F])` - a 40-hex run not embedded in a LONGER hex run (a
# longer hash, e.g. a SHA-256 fixture value elsewhere in this suite, must not be misread as a
# truncated 40-char match at its own start).
$shaRegex = [regex]::new('(?<![0-9a-fA-F])[0-9a-fA-F]{40}(?![0-9a-fA-F])',
    [System.Text.RegularExpressions.RegexOptions]::Compiled)

# System.Collections.ArrayList, not Generic.List[object] returned through `@()` - same Windows
# PowerShell 5.1 dynamic-binder bug scripts/link-check.ps1's Find-LinkViolations already
# documents and works around (`@()` around a returned generic List trips
# PSEnumerableBinder/PSToObjectArrayBinder with "Argument types do not match").
# This used to be a raw `Get-ChildItem -Recurse` walk of the real
# working tree - an untracked *.ps1 file dropped into scripts/tests/ (another worktree's stray
# output, a half-finished edit) could flip this gate red on a pin nobody actually committed.
# Get-TrackedFiles scopes the candidate list to the git INDEX instead - the same fix already
# made for the other checks in this class - so only pins that are actually part of the
# repository's tracked content can ever be scanned. Test-TransientFixtureName is kept as
# defense-in-depth for a same-named file that IS staged (unlikely, but cheap to keep excluding).
# The Python template fixtures under scripts/tests/fixtures/ pin release SHAs the same way the
# PowerShell tests do, so both languages are scanned.
$script:ScanFilters = @('*.ps1', '*.py')
$scanWhat = "*.ps1/*.py file(s) under $Scope"
$pins = New-Object System.Collections.ArrayList
$files = @($script:ScanFilters | ForEach-Object { Get-TrackedFiles -RepoRoot $RepoRoot -ScopeRelative $Scope -Filter $_ } |
        Where-Object { -not (Test-TransientFixtureName $_.Name) } |
        Sort-Object FullName)

# Zero PINS is a legitimate result (nothing in the tree pins a SHA today). Zero FILES is not:
# it means the scan never looked.
Assert-GateScanNonEmpty -Gate 'pin-reachability' -What $scanWhat -Scanned $files.Count `
    -Hint "'$Scope' resolved but holds no *.ps1 or *.py file - the tree moved, or -RepoRoot points at the wrong repository"

foreach ($f in $files) {
    $text = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
    if (-not $shaRegex.IsMatch($text)) { continue }
    $relPath = ($f.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/')
    # Split only files containing a candidate so every occurrence keeps its line number.
    $lines = $text -split "`r`n|`n|`r"
    for ($i = 0; $i -lt $lines.Length; $i++) {
        foreach ($m in $shaRegex.Matches($lines[$i])) {
            $sha = $m.Value.ToLowerInvariant()
            if ($sha -eq $script:NullOid) { continue }
            [void]$pins.Add([pscustomobject]@{
                    File = $relPath
                    Line = ($i + 1)
                    Sha  = $sha
                })
        }
    }
}

$manifestNote = ''
$manifestPath = Join-Path $RepoRoot '.anwisa/factory.json'
if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
    $manifestText = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8)
    $manifest = $manifestText | ConvertFrom-Json
    if ($manifest.pin -and $manifest.targetRepo -and $manifest.targetRepo -eq $manifest.anwisaRepo) {
        $manifestLines = $manifestText -split "`r`n|`n|`r"
        $pinLine = 1 + [array]::FindIndex($manifestLines, [Predicate[string]] { param($l) $l -match '"pin"\s*:' })
        [void]$pins.Add([pscustomobject]@{
                File = '.anwisa/factory.json'
                Line = $pinLine
                Sha  = ([string]$manifest.pin).ToLowerInvariant()
            })
        $manifestNote = ', plus the pin of the own .anwisa/factory.json'
    }
}

Write-Host ("Pins found: {0} (in {1} file(s) under {2}{3})" -f $pins.Count, $files.Count, $Scope, $manifestNote)

$mainSha = ''
if ($GitHubRepo -and $pins.Count) {
    . "$PSScriptRoot/lib/gh.ps1"
    . "$PSScriptRoot/lib/github-revisions.ps1"
    $gh = Resolve-GhExe
    $tip = Invoke-Gh -GhExe $gh -GhArgs @('api', "repos/$GitHubRepo/commits/main", '--jq', '.sha')
    $mainSha = $tip.Output.Trim()
    if ($tip.ExitCode -ne 0 -or $mainSha -cnotmatch '^[a-f0-9]{40}$') {
        throw 'Cannot resolve the GitHub main tip for pin reachability.'
    }
}

$bad = New-Object System.Collections.ArrayList
$reasonBySha = @{}
foreach ($p in $pins) {
    if (-not $reasonBySha.ContainsKey($p.Sha)) {
        $reason = ''
        if ($mainSha) {
            try {
                $comparison = Get-GhCommitComparison -GhExe $gh -Repo $GitHubRepo -BaseSha $p.Sha -HeadSha $mainSha
                if ($comparison.merge_base_commit.sha -cne $p.Sha -or $comparison.status -notin @('ahead', 'identical')) {
                    $reason = "not an ancestor of main at $mainSha"
                }
            }
            catch { $reason = $_.Exception.Message }
        } else {
            & git -C $RepoRoot cat-file -e $p.Sha 2>$null | Out-Null
            if ($LASTEXITCODE -ne 0) {
                $reason = 'object not found in the repository'
            }
            else {
                & git -C $RepoRoot merge-base --is-ancestor $p.Sha $Ref 2>$null | Out-Null
                if ($LASTEXITCODE -ne 0) { $reason = "not an ancestor of $Ref" }
            }
        }
        $reasonBySha[$p.Sha] = $reason
    }
    if ($reasonBySha[$p.Sha]) {
        [void]$bad.Add([pscustomobject]@{ Pin = $p; Reason = $reasonBySha[$p.Sha] })
    }
}

if ($bad.Count -gt 0) {
    Write-Host ("UNREACHABLE PINS: {0}" -f $bad.Count) -ForegroundColor Red
    foreach ($b in $bad) {
        Write-Host ("  {0}:{1}  {2}  ({3})" -f $b.Pin.File, $b.Pin.Line, $b.Pin.Sha, $b.Reason) -ForegroundColor Red
    }
    Write-Host ''
    Write-Host 'A pin to a commit unreachable from main lives only while some branch holds it -' -ForegroundColor Red
    Write-Host 'ordinary branch cleanup silently breaks the test instead of an assert. Replace the pin with' -ForegroundColor Red
    Write-Host 'an ancestor of main, a fixture file next to the test, or literal text right in the' -ForegroundColor Red
    Write-Host 'test itself.' -ForegroundColor Red
    if (@($bad | Where-Object { $_.Pin.File -eq '.anwisa/factory.json' }).Count -gt 0) {
        Write-Host 'For .anwisa/factory.json, set pin to a commit of main.' -ForegroundColor Red
    }
    exit 1
}

Write-Host ("ok: every pin is reachable from {0}" -f $Ref) -ForegroundColor Green
exit 0
