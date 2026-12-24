# Self-tests for scripts/lib/commit-message-guard.ps1: a commit message that says
# "part of #N" must not also close #N (such a PR goes red on linked-issue).

. "$PSScriptRoot\_harness.ps1"
. (Join-Path (Join-Path $script:RepoRoot "scripts") (Join-Path "lib" "commit-message-guard.ps1"))

Write-Case "part-of plus closing keyword for the same issue is a conflict"
$c = @(Get-PartOfClosingConflict -Text "fix(#1335): loop launches agents via hidden pwsh (part of #1335)")
Test-Case "fix(#N) with (part of #N) is flagged" ($c.Count -eq 1 -and $c[0] -eq 1335) "got: $($c -join ',')"
$c = @(Get-PartOfClosingConflict -Text "loop fix`n`nFixes #12`nRefs #12")
Test-Case "Fixes #N in the body with Refs #N is flagged" ($c.Count -eq 1 -and $c[0] -eq '12') "got: $($c -join ',')"
$c = @(Get-PartOfClosingConflict -Text "resolved: #7 and see #7, part of #8")
Test-Case "only the issue named both ways is returned" ($c.Count -eq 1 -and $c[0] -eq '7') "got: $($c -join ',')"

Write-Case "no conflict"
Test-Case "chore(#N) with (part of #N) passes" (@(Get-PartOfClosingConflict -Text "chore(#1335): scheduler task (part of #1335)").Count -eq 0) "flagged a non-closing type"
Test-Case "fix(#N) that closes #N fully passes" (@(Get-PartOfClosingConflict -Text "fix(#1346): reviewer brief closes with a reviewer line (#1347)").Count -eq 0) "flagged a fully closing commit"
Test-Case "fix for one issue, part of another passes" (@(Get-PartOfClosingConflict -Text "fix(#10): x (part of #11)").Count -eq 0) "flagged different issues"
Test-Case "empty text passes" (@(Get-PartOfClosingConflict -Text "").Count -eq 0) "flagged empty text"

Write-Case "a code-span-quoted closing keyword is not a real closing reference"
$c = @(Get-PartOfClosingConflict -Text "chore(#1335): deny the bad subject (part of #1335)`n`nPR #1369 used `` `fix(#1335): ...` `` as its subject and went red.")
Test-Case "inline-span quotation of fix(#N) passes" ($c.Count -eq 0) "got: $($c -join ',')"
$c = @(Get-PartOfClosingConflict -Text "chore(#1335): deny the bad subject (part of #1335)`n`n``````nfix(#1335): ...`n``````")
Test-Case "fenced-block quotation of fix(#N) passes" ($c.Count -eq 0) "got: $($c -join ',')"

Complete-Tests
