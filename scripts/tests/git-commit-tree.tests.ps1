# Regression for scripts/lib/git-commit-tree.ps1's Test-CommitTreesEqual (moved up from the
# first game repository). Uses a throwaway real git repo.

. "$PSScriptRoot\_harness.ps1"

. (Join-Path $script:RepoRoot "scripts\lib\git-commit-tree.ps1")

$repo = Join-Path $script:LockRoot "git-commit-tree-scratch"
Remove-Item -LiteralPath $repo -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $repo | Out-Null

function Invoke-Git([string[]]$gitArgs) {
    & git -C $repo @gitArgs *> $null
    if ($LASTEXITCODE -ne 0) { throw "git $($gitArgs -join ' ') failed with exit $LASTEXITCODE" }
}

try {
    Invoke-Git @('init', '-q', '-b', 'main')
    Invoke-Git @('config', 'user.email', 'commit-tree-test@example.invalid')
    Invoke-Git @('config', 'user.name', 'commit tree test')
    [System.IO.File]::WriteAllText((Join-Path $repo 'a.txt'), 'one', [System.Text.UTF8Encoding]::new($false))
    Invoke-Git @('add', 'a.txt')
    Invoke-Git @('commit', '-q', '-m', 'first')
    $first = (& git -C $repo rev-parse HEAD).Trim()
    Invoke-Git @('commit', '-q', '--allow-empty', '-m', 'empty session commit')
    $empty = (& git -C $repo rev-parse HEAD).Trim()
    [System.IO.File]::WriteAllText((Join-Path $repo 'a.txt'), 'two', [System.Text.UTF8Encoding]::new($false))
    Invoke-Git @('commit', '-q', '-a', '-m', 'changed')
    $changed = (& git -C $repo rev-parse HEAD).Trim()

    Write-Case "tree comparison"
    Test-Case "an empty commit on top has the same tree" (Test-CommitTreesEqual -RepoRoot $repo -ShaA $first -ShaB $empty) "expected equal"
    Test-Case "a commit that changes content differs" (-not (Test-CommitTreesEqual -RepoRoot $repo -ShaA $first -ShaB $changed)) "expected not equal"
    Test-Case "whitespace around a sha is trimmed" (Test-CommitTreesEqual -RepoRoot $repo -ShaA " $first " -ShaB $empty) "expected equal"

    Write-Case "git failure is 'not equal'"
    Test-Case "unknown sha is not equal" (-not (Test-CommitTreesEqual -RepoRoot $repo -ShaA $first -ShaB ('0' * 40))) "expected not equal"
    Test-Case "not a repo is not equal" (-not (Test-CommitTreesEqual -RepoRoot $script:LockRoot -ShaA $first -ShaB $empty)) "expected not equal"
}
finally {
    Remove-Item -LiteralPath $repo -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests
