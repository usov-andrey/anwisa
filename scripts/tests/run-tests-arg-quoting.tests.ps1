# Regression for _harness.ps1's own ConvertTo-RunTestsArgString (found independently in
# review). Both real callers (run-tests-crash-cleanup.
# tests.ps1's Invoke-RunTestsChild and verify-coverage.tests.ps1's Invoke-FixtureRunTests) used
# to build this quoted command string with `if ($_ -like '-*') { $_ } else { ... }`: that shape
# check treats ANY array element starting with '-' as a bare, unquoted parameter name, including
# a positional VALUE that happens to start with a dash (e.g. an -OnlyFiles fixture filename
# beginning with '-') - it would be handed to run-tests.ps1 unquoted, and PowerShell's own
# command-line parser would then try to bind it as a parameter name instead of passing it
# through as the value it actually is. ConvertTo-RunTestsArgString replaces the heuristic with a
# real whitelist against run-tests.ps1's own three named parameters
# (-OnlyFiles/-MaxParallel/-FileTimeoutSeconds); this file proves the whitelist directly against
# the shared helper, not only indirectly through the two callers' own behavioral assertions.
. "$PSScriptRoot\_harness.ps1"

Write-Case "ConvertTo-RunTestsArgString: real named parameters stay unquoted so they still bind by name"

$argsIn1 = @('-OnlyFiles', 'fixture-1.tests.ps1', '-MaxParallel', '2', '-FileTimeoutSeconds', '8')
$result1 = ConvertTo-RunTestsArgString $argsIn1
Test-Case "-OnlyFiles is unquoted" ($result1 -match "(^|\s)-OnlyFiles(\s|$)") "got: $result1"
Test-Case "-MaxParallel is unquoted" ($result1 -match "(^|\s)-MaxParallel(\s|$)") "got: $result1"
Test-Case "-FileTimeoutSeconds is unquoted" ($result1 -match "(^|\s)-FileTimeoutSeconds(\s|$)") "got: $result1"
Test-Case "the plain value 'fixture-1.tests.ps1' is single-quoted, not passed bare" ($result1 -match "'fixture-1\.tests\.ps1'") "got: $result1"
Test-Case "the plain value '2' is single-quoted" ($result1 -match "'2'") "got: $result1"

Write-Case "ConvertTo-RunTestsArgString: a positional value that happens to start with '-' is quoted, not mistaken for a parameter"

# The actual defect: this is a value for -OnlyFiles, not a parameter name of its own -
# under the old `-like '-*'` check it would have been left unquoted and misread as a (bogus)
# named parameter by run-tests.ps1's own binder.
$dashLeadingValue = '-weird-fixture-name.tests.ps1'
$argsIn2 = @('-OnlyFiles', $dashLeadingValue)
$result2 = ConvertTo-RunTestsArgString $argsIn2
Test-Case "-OnlyFiles itself is still unquoted" ($result2 -match "(^|\s)-OnlyFiles(\s|$)") "got: $result2"
Test-Case "the dash-leading VALUE is single-quoted, not left bare" ($result2 -match "'$([regex]::Escape($dashLeadingValue))'") "got: $result2"
Test-Case "the dash-leading value never appears bare (unquoted) in the result" (-not ($result2 -match "(^|\s)$([regex]::Escape($dashLeadingValue))(\s|$)")) "got: $result2"

Write-Case "ConvertTo-RunTestsArgString: an embedded single quote in a value is doubled, matching PowerShell's own literal escaping"

$argsIn3 = @("it's-a-value")
$result3 = ConvertTo-RunTestsArgString $argsIn3
Test-Case "the embedded quote is doubled" ($result3 -eq "'it''s-a-value'") "got: $result3"

Write-Case "ConvertTo-RunTestsArgString: an empty argument list yields an empty string"

$result4 = ConvertTo-RunTestsArgString @()
Test-Case "empty in, empty out" ($result4 -eq '') "got: '$result4'"

Complete-Tests
