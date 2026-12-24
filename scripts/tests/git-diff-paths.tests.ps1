# Regressions for scripts/lib/git-diff-paths.ps1's Get-RenameAwareChangedPaths: the shared
# rename/copy line parser scripts/lib/verify-scope.ps1 and scripts/verify-incremental.ps1 both
# now call, instead of each parsing `git diff --name-status -M` output on its own
# (verify-incremental.ps1's own copy did not exist before this issue - it used a bare
# `--name-only` diff, the exact defect class already fixed once in verify-scope.ps1).
#
# Two halves: a real, disposable git repository (a genuine `git mv`, not a hand-typed line - the
# line SHAPE git actually emits is the thing worth proving, same reasoning
# verify-scope.tests.ps1's own N1 case gives), then direct unit coverage of every line shape the
# function's own switch handles (add/modify/delete, rename, copy, and the "no old name" negative
# case a bare `--name-only` diff would have produced instead).

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\git-diff-paths.ps1")

Write-Case "real git mv: --name-status -M reports the rename as one R-line carrying BOTH paths"
$repo = Join-Path ([System.IO.Path]::GetTempPath()) "rfg-diffpaths-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
New-Item -ItemType Directory -Force -Path $repo | Out-Null
try {
    Push-Location $repo
    try {
        & git init --quiet -b main .
        & git config user.email "test@example.invalid"
        & git config user.name "git-diff-paths test"
        New-Item -ItemType Directory -Force -Path (Join-Path $repo "scripts") | Out-Null
        Set-Content -LiteralPath (Join-Path $repo "scripts\foo.ps1") -Value "# foo" -Encoding UTF8
        & git add -A
        & git commit --quiet -m "base"
        $base = (& git rev-parse HEAD).Trim()

        & git mv "scripts/foo.ps1" "scripts/bar.ps1"
        & git commit --quiet -m "rename foo -> bar"

        $nameOnlyLines = @(& git diff --name-only $base HEAD)
        $statusLines = @(& git diff --name-status -M $base HEAD)

        Test-Case "sanity: bare --name-only reproduces the rename defect on this real repo (loses the old name)" (($nameOnlyLines -join ',') -eq "scripts/bar.ps1") "expected --name-only to report only the new name (the bug this issue fixes elsewhere) - got: $($nameOnlyLines -join ', ')"

        $paths = @(Get-RenameAwareChangedPaths -NameStatusLines $statusLines)
        Test-Case "old path recovered from the real --name-status -M rename line" ($paths -contains "scripts/foo.ps1") "paths was: $($paths -join ', ')"
        Test-Case "new path also present" ($paths -contains "scripts/bar.ps1") "paths was: $($paths -join ', ')"
    }
    finally {
        Pop-Location
    }
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $repo -ErrorAction SilentlyContinue
}

Write-Case "unit coverage: every --name-status line shape the function handles"
$addModifyDelete = @("A`tscripts/new.ps1", "M`tscripts/changed.ps1", "D`tscripts/removed.ps1")
$r1 = @(Get-RenameAwareChangedPaths -NameStatusLines $addModifyDelete)
Test-Case "plain add/modify/delete lines pass through their single path" (
    ($r1 -contains "scripts/new.ps1") -and ($r1 -contains "scripts/changed.ps1") -and ($r1 -contains "scripts/removed.ps1")
) "result was: $($r1 -join ', ')"

$renameLine = @("R100`tscripts/old-name.ps1`tscripts/new-name.ps1")
$r2 = @(Get-RenameAwareChangedPaths -NameStatusLines $renameLine)
Test-Case "R-line yields BOTH the old and new path" (($r2 -contains "scripts/old-name.ps1") -and ($r2 -contains "scripts/new-name.ps1")) "result was: $($r2 -join ', ')"
Test-Case "R-line yields exactly two paths, nothing extra" ($r2.Count -eq 2) "result was: $($r2 -join ', ')"

$copyLine = @("C100`tscripts/source.ps1`tscripts/copy.ps1")
$r3 = @(Get-RenameAwareChangedPaths -NameStatusLines $copyLine)
Test-Case "C-line (copy) also yields both paths" (($r3 -contains "scripts/source.ps1") -and ($r3 -contains "scripts/copy.ps1")) "result was: $($r3 -join ', ')"

$r4 = @(Get-RenameAwareChangedPaths -NameStatusLines @("", $null, "M`tscripts/changed.ps1"))
Test-Case "blank/`$null lines are skipped, not treated as a path" ($r4.Count -eq 1 -and $r4[0] -eq "scripts/changed.ps1") "result was: $($r4 -join ', ')"

$r5 = @(Get-RenameAwareChangedPaths -NameStatusLines @())
Test-Case "empty input yields an empty result, not an error" ($r5.Count -eq 0) "result was: $($r5 -join ', ')"

Complete-Tests
