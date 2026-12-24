# Run-tests.ps1 starts the known-slow files first so they are not the tail of the
# parallel batch. Two checks: every name in $script:SlowFirstFileNames is a real file in
# scripts/tests/ (a rename would silently drop the ordering gain), and the ordering block sits
# between the wide-file split and the parallel dispatch, so the batch is actually reordered.
. "$PSScriptRoot\_harness.ps1"

$script:RunTestsScript = Join-Path $PSScriptRoot "run-tests.ps1"
$source = Get-Content -LiteralPath $script:RunTestsScript -Raw -Encoding UTF8

Write-Case "the slow-first list names only files that exist"

$listMatch = [regex]::Match($source, '(?s)\$script:SlowFirstFileNames\s*=\s*@\((.*?)\)')
Test-Case "run-tests.ps1 declares `$script:SlowFirstFileNames" $listMatch.Success (
    "expected a `"`$script:SlowFirstFileNames = @( ... )`" declaration in $script:RunTestsScript"
)

if ($listMatch.Success) {
    $names = @([regex]::Matches($listMatch.Groups[1].Value, '"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
    Test-Case "the list is not empty" ($names.Count -gt 0) "no names parsed from the declaration"
    foreach ($name in $names) {
        Test-Case "'$name' exists in scripts/tests" (Test-Path -LiteralPath (Join-Path $PSScriptRoot $name)) (
            "$name is listed as slow-first but is not a file in $PSScriptRoot - rename the entry with the file"
        )
    }
}

Write-Case "the reorder happens after the wide-file split and before the parallel dispatch"

$splitAt = $source.IndexOf('$script:WideFileNames -notcontains $_.Name')
$orderAt = $source.IndexOf('$script:SlowFirstFileNames -contains $_.Name')
$dispatchAt = $source.IndexOf('$canParallel = ')
Test-Case "the ordering sits between the split and the dispatch" (
    $splitAt -ge 0 -and $orderAt -gt $splitAt -and $dispatchAt -gt $orderAt
) "split=$splitAt order=$orderAt dispatch=$dispatchAt"

Complete-Tests
