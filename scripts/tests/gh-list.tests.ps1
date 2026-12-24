# Regression for scripts/lib/gh-list.ps1's Invoke-GhListComplete.
# A fake InvokeGh scriptblock stands in for `gh`; no network call happens.

. "$PSScriptRoot\_harness.ps1"

. (Join-Path $script:RepoRoot "scripts\lib\gh-list.ps1")

function Get-ListError([scriptblock]$gh, [int]$limit = 5) {
    try { Invoke-GhListComplete -InvokeGh $gh -GhArgs @('pr', 'list') -EntityName 'pr' -Limit $limit | Out-Null; return $null }
    catch { return $_.Exception.Message }
}

Write-Case "complete list is returned, with --limit appended"
$script:seenArgs = $null
$ok = { param($GhArgs) $script:seenArgs = $GhArgs; [pscustomobject]@{ ExitCode = 0; Output = '[{"n":1},{"n":2}]'; StdErr = '' } }
$items = @(Invoke-GhListComplete -InvokeGh $ok -GhArgs @('pr', 'list') -EntityName 'pr' -Limit 5)
Test-Case "two items returned" ($items.Count -eq 2) "got $($items.Count)"
Test-Case "limit appended to gh args" (($script:seenArgs -join ' ') -eq 'pr list --limit 5') "got '$($script:seenArgs -join ' ')'"

Write-Case "single item stays a one-element array"
$one = { param($GhArgs) [pscustomobject]@{ ExitCode = 0; Output = '[{"n":1}]'; StdErr = '' } }
Test-Case "one item counted as one" (@(Invoke-GhListComplete -InvokeGh $one -GhArgs @('x') -EntityName 'pr' -Limit 5).Count -eq 1) "wrong count"

Write-Case "failures are loud"
$full = { param($GhArgs) [pscustomobject]@{ ExitCode = 0; Output = '[1,2,3,4,5]'; StdErr = '' } }
Test-Case "count reaching the limit throws" ((Get-ListError $full) -like '*>= the 5 limit*') "got '$(Get-ListError $full)'"
$bad = { param($GhArgs) [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'boom' } }
Test-Case "non-zero exit throws with stderr" ((Get-ListError $bad) -like '*list failed*boom*') "got '$(Get-ListError $bad)'"
$junk = { param($GhArgs) [pscustomobject]@{ ExitCode = 0; Output = 'not json'; StdErr = '' } }
Test-Case "invalid JSON throws" ((Get-ListError $junk) -like '*invalid JSON*') "got '$(Get-ListError $junk)'"
$null_ = { param($GhArgs) $null }
Test-Case "null result throws" ((Get-ListError $null_) -like '*no result*') "got '$(Get-ListError $null_)'"
Test-Case "non-positive limit throws" ((Get-ListError $ok 0) -like '*must be positive*') "got '$(Get-ListError $ok 0)'"

Complete-Tests
