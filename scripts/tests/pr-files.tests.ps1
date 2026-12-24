# Regressions for scripts/lib/pr-files.ps1 (moved up from a consumer game repository): gh's PR
# file list is trusted only when its length equals gh's own `changedFiles`; otherwise the paths
# come from git, rename-aware. Invoke-Gh and Get-GitDiffFile are replaced by local stand-ins.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\pr-files.ps1")

$script:GitCalls = 0
$script:GhCalls = 0
function Invoke-Gh {
    param([string]$GhExe, [string[]]$GhArgs)
    $script:GhCalls++
    return [pscustomobject]@{ ExitCode = 0; Output = '{"baseRefName":"main","headRefOid":"abc123"}'; StdErr = '' }
}

$realGitDiffFile = ${function:Get-GitDiffFile}
function Get-GitDiffFile {
    param([string]$BaseRef, [string]$HeadSha)
    $script:GitCalls++
    $script:GitArgs = "$BaseRef $HeadSha"
    return @('from/git.txt')
}

Write-Case "complete gh list is returned as is, git is not asked"
$script:GitCalls = 0; $script:GhCalls = 0
$r = @(Resolve-PullRequestFilePath 'o/r' 7 @([pscustomobject]@{ path = 'a.txt' }, [pscustomobject]@{ path = 'b.txt' }) 2)
Test-Case "paths come from gh" (($r -join ',') -eq 'a.txt,b.txt') "got: $($r -join ',')"
Test-Case "no gh refs call, no git call" ($script:GitCalls -eq 0 -and $script:GhCalls -eq 0) "git=$($script:GitCalls) gh=$($script:GhCalls)"

Write-Case "gh list capped below changedFiles falls back to git"
$script:GitCalls = 0
$r = @(Resolve-PullRequestFilePath 'o/r' 7 @([pscustomobject]@{ path = 'a.txt' }) 150)
Test-Case "paths come from git" (($r -join ',') -eq 'from/git.txt') "got: $($r -join ',')"
Test-Case "git asked for the PR's base and head" ($script:GitArgs -eq 'main abc123') "got: $($script:GitArgs)"

Write-Case "empty gh list falls back to git"
$script:GitCalls = 0
$r = @(Resolve-PullRequestFilePath 'o/r' 7 @() 3)
Test-Case "empty list is not 'touches nothing'" ($script:GitCalls -eq 1 -and $r.Count -eq 1) "git=$($script:GitCalls) got: $($r -join ',')"

Write-Case "missing changedFiles count falls back to git"
$script:GitCalls = 0
$r = @(Resolve-PullRequestFilePath 'o/r' 7 @([pscustomobject]@{ path = 'a.txt' }) $null)
Test-Case "an unverifiable list is not trusted" ($script:GitCalls -eq 1) "git=$($script:GitCalls)"

Write-Case "unreadable refs throw instead of passing the PR"
function Invoke-Gh {
    param([string]$GhExe, [string[]]$GhArgs)
    return [pscustomobject]@{ ExitCode = 1; Output = 'boom'; StdErr = '' }
}
$threw = $false
try { Resolve-PullRequestFilePath 'o/r' 7 @() 3 | Out-Null } catch { $threw = $true }
Test-Case "throws when gh refs fail" $threw "no exception"

Write-Case "real Get-GitDiffFile keeps both names of a rename"
${function:Get-GitDiffFile} = $realGitDiffFile
$repo = Join-Path ([System.IO.Path]::GetTempPath()) "anwisa-prfiles-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
New-Item -ItemType Directory -Force -Path $repo | Out-Null
try {
    Push-Location $repo
    try {
        & git init --quiet -b main .
        & git config user.email "test@example.invalid"
        & git config user.name "pr-files test"
        Set-Content -LiteralPath (Join-Path $repo "old.txt") -Value "line one`nline two`nline three" -Encoding UTF8
        & git add -A
        & git commit --quiet -m "base"
        & git update-ref refs/remotes/origin/main HEAD
        & git mv old.txt new.txt
        & git commit --quiet -m "rename"
        $head = (& git rev-parse HEAD).Trim()
        $files = @(Get-GitDiffFile 'main' $head)
        Test-Case "old and new name both listed" (($files -contains 'old.txt') -and ($files -contains 'new.txt')) "got: $($files -join ',')"
    }
    finally { Pop-Location }
}
finally { Remove-Item -LiteralPath $repo -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests
