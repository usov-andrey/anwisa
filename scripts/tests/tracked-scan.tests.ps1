# Proves Get-TrackedFiles (scripts/lib/tracked-scan.ps1) itself sources its
# candidates from the git INDEX, not the raw working-tree filesystem - the one property every
# "single source" / contract / link-check conversion this issue makes now depends on. Rather
# than re-proving the same tracked/untracked distinction inside each of the nine converted call
# sites, this file proves it once, at the shared helper, plus the one live end-to-end case
# (scripts/tests/link-check.tests.ps1's own AC-3 fixture) that exercises a real gate script
# through it - the same "prove the shared function once" reasoning as every other
# *-single-source.tests.ps1 file in this directory.

. "$PSScriptRoot\_harness.ps1"

function New-TrackedScanFixture([string]$name) {
    $root = Join-Path $script:LockRoot "tracked-scan-scratch/$name"
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    & git -C $root init -q 2>&1 | Out-Null
    & git -C $root config user.email "tracked-scan-tests@localhost" 2>&1 | Out-Null
    & git -C $root config user.name "tracked-scan-tests" 2>&1 | Out-Null
    return $root
}

function Write-TrackedScanFile([string]$root, [string]$relPath, [string]$content, [switch]$Stage) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
    if ($Stage) {
        & git -C $root add -- $relPath 2>&1 | Out-Null
    }
}

Write-Case "an untracked file does not change the verdict; the same file staged into the index does"

$r1 = New-TrackedScanFixture "index-vs-untracked"
Write-TrackedScanFile $r1 "scripts/lib/tracked.ps1" "# tracked`n" -Stage
Write-TrackedScanFile $r1 "scripts/lib/untracked.ps1" "# untracked`n"

$before = @(Get-TrackedFiles -RepoRoot $r1 -ScopeRelative "scripts" -Filter "*.ps1")
$beforeNames = @($before | ForEach-Object { $_.Name })
Test-Case "the tracked file is a candidate" (
    $beforeNames -contains "tracked.ps1"
) ($beforeNames -join ', ')
Test-Case "the untracked file is NOT a candidate - this is the exact defect class Get-TrackedFiles fixes" (
    $beforeNames -notcontains "untracked.ps1"
) ($beforeNames -join ', ')

& git -C $r1 add -- "scripts/lib/untracked.ps1" 2>&1 | Out-Null
$after = @(Get-TrackedFiles -RepoRoot $r1 -ScopeRelative "scripts" -Filter "*.ps1")
$afterNames = @($after | ForEach-Object { $_.Name })
Test-Case "staging the SAME file (git add, no commit needed) flips it to a candidate" (
    $afterNames -contains "untracked.ps1"
) ($afterNames -join ', ')

Write-Case "a tracked file deleted from disk (index entry, no working-tree file) is not returned"

$r1b = New-TrackedScanFixture "index-only-deleted"
Write-TrackedScanFile $r1b "scripts/lib/present.ps1" "# present`n" -Stage
Write-TrackedScanFile $r1b "scripts/lib/gone.ps1" "# will be deleted`n" -Stage
Remove-Item -LiteralPath (Join-Path $r1b "scripts/lib/gone.ps1") -Force
# Deliberately no `git rm`/`git add` here - this models the exact working-tree state the
# review found: staged/committed in the index, deleted on disk, deletion not yet staged.
$stillInIndex = @(& git -C $r1b ls-files -- "scripts/lib/gone.ps1")
Test-Case "the fixture models the review's state: still in the index" (
    $stillInIndex -contains "scripts/lib/gone.ps1"
) ($stillInIndex -join ', ')

$candidates = @(Get-TrackedFiles -RepoRoot $r1b -ScopeRelative "scripts" -Filter "*.ps1")
$candidateNames = @($candidates | ForEach-Object { $_.Name })
Test-Case "the present tracked file is still a candidate" (
    $candidateNames -contains "present.ps1"
) ($candidateNames -join ', ')
Test-Case "the index-only (deleted-from-disk) file is NOT a candidate - a caller reading its content would crash otherwise" (
    $candidateNames -notcontains "gone.ps1"
) ($candidateNames -join ', ')

Write-Case "scope and filter behave as documented"

$r2 = New-TrackedScanFixture "scope-and-filter"
Write-TrackedScanFile $r2 "scripts/lib/alpha.ps1" "# alpha`n" -Stage
Write-TrackedScanFile $r2 "scripts/lib/beta.json" "{}" -Stage
Write-TrackedScanFile $r2 "docs/alpha.ps1" "# outside scope`n" -Stage

$scoped = @(Get-TrackedFiles -RepoRoot $r2 -ScopeRelative "scripts" -Filter "*.ps1")
$scopedNames = @($scoped | ForEach-Object { $_.Name })
Test-Case "only the matching-extension file inside the scoped directory is returned" (
    $scopedNames.Count -eq 1 -and $scopedNames[0] -eq "alpha.ps1"
) ($scopedNames -join ', ')

$empty = @(Get-TrackedFiles -RepoRoot $r2 -ScopeRelative "nonexistent-dir" -Filter "*.ps1")
Test-Case "a scope directory that does not exist in the tree returns an empty result, not an error" (
    $empty.Count -eq 0
) "count=$($empty.Count)"

Write-Case "a non-git RepoRoot fails closed, not silently empty"

$r3 = Join-Path $script:LockRoot "tracked-scan-scratch/not-a-git-repo"
New-Item -ItemType Directory -Force -Path $r3 | Out-Null
$threw = $false
try {
    Get-TrackedFiles -RepoRoot $r3 -ScopeRelative "scripts" -Filter "*.ps1" | Out-Null
}
catch {
    $threw = $true
}
Test-Case "Get-TrackedFiles throws rather than returning an empty/misleading result outside a git repository" (
    $threw
) "expected a terminating error - a silent empty result here would look identical to 'nothing tracked', hiding the real cause"

Complete-Tests
