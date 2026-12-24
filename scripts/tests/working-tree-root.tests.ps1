# Regression for scripts/lib/working-tree-root.ps1's Confirm-WorkingTreeRoot (moved up from
# the first game repository, ADR-012). Needs two REAL, separate git working trees on disk: the function calls
# `git rev-parse --show-toplevel` from cwd, so faking that out would test a mock, not the guard.

. "$PSScriptRoot\_harness.ps1"

. (Join-Path $script:RepoRoot "scripts\lib\working-tree-root.ps1")

$scratch = Join-Path $script:LockRoot "working-tree-root-scratch"
$treeA = Join-Path $scratch 'tree-a'
$treeB = Join-Path $scratch 'tree-b'
$notATree = Join-Path $scratch 'plain-dir'
Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
foreach ($dir in @($treeA, $treeB, $notATree)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
foreach ($dir in @($treeA, $treeB)) {
    & git -C $dir init -q 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "git init failed in $dir" }
}

function Get-RootError([string]$cwd, [string]$scriptRoot) {
    Push-Location $cwd
    try {
        try { Confirm-WorkingTreeRoot -ScriptRoot $scriptRoot | Out-Null; return $null }
        catch { return $_.Exception.Message }
    }
    finally { Pop-Location }
}

try {
    Write-Case "returns the script root when cwd belongs to the SAME tree"
    Push-Location $treeA
    try { $same = Confirm-WorkingTreeRoot -ScriptRoot $treeA } finally { Pop-Location }
    Test-Case "same tree returns the full script root" ($same -eq [System.IO.Path]::GetFullPath($treeA)) "got '$same'"

    Write-Case "throws when cwd belongs to a DIFFERENT git tree (the original incident shape)"
    $diff = Get-RootError $treeB $treeA
    Test-Case "mismatch throws 'different checkout'" ($diff -like '*different checkout*') "got '$diff'"
    Test-Case "mismatch error names the script tree" ($diff -and $diff.Contains([System.IO.Path]::GetFullPath($treeA))) "got '$diff'"
    Test-Case "mismatch error names the cwd tree" ($diff -and $diff.Contains([System.IO.Path]::GetFullPath($treeB))) "got '$diff'"

    Write-Case "throws, not guesses, when cwd is not inside any git working tree"
    $none = Get-RootError $notATree $treeA
    Test-Case "outside any tree throws 'not inside a git working tree'" ($none -like '*not inside a git working tree*') "got '$none'"
}
finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests
