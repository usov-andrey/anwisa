# Run the production intake CLI against real scratch git repos and a GitHub boundary fixture.
. "$PSScriptRoot\_harness.ps1"
$python = Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1
$output = & $python.Source -B (Join-Path $PSScriptRoot 'fixtures/interactive-submit/test_submit.py') $script:RepoRoot 2>&1 | Out-String
Test-Case 'interactive document intake publishes before queueing and retries safely' ($LASTEXITCODE -eq 0) $output
$slug = 'usov-andrey/anwisa'
$hits = @(git -C $script:RepoRoot grep -n -i -F $slug -- scripts ':(exclude)scripts/tests/**')
$grepExit = $LASTEXITCODE
# The same slug is the public repository's address. Only these lines name it: the hosted-runner
# switch, the public link pattern, their comments and the reviewer App note.
$allowed = @(
    "^scripts/anwisa/mac/anwisa-update:\d+:DEFAULT_SUPPLIER = '$slug'$"
    '^scripts/lib/hosted-runners\.ps1:\d+:(# |\$script:PublicCiSwitch = |    return \$conditions\.Count -eq 1 )'
    '^scripts/hosted-runner-check\.ps1:\d+:# '
    '^scripts/standalone-docs-check\.ps1:\d+:(# |\$script:PublicLinkPattern = )'
    '^scripts/anwisa/mac/README\.md:\d+:reviewer; `'
) -join '|'
$unexpected = @($hits | Where-Object { $_ -notmatch $allowed })
Test-Case 'production scripts centralize the supplier slug' ($grepExit -in 0, 1 -and $unexpected.Count -eq 0) ($unexpected -join "`n")
Complete-Tests
