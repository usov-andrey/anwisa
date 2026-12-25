# Tests for scripts/hosted-runner-check.ps1 and scripts/lib/hosted-runners.ps1.
# The fixtures are the ones of a consumer's scripts/tests/runner-check.tests.ps1, moved here so
# the rule has one copy and one test.

. "$PSScriptRoot\_harness.ps1"

$script:Gate = Join-Path $script:RepoRoot "scripts\hosted-runner-check.ps1"
$script:Scratch = Join-Path ([IO.Path]::GetTempPath()) ("hosted-runner-{0}" -f [guid]::NewGuid().ToString('N'))

function Invoke-HostedGate([string]$Root) {
    $out = & pwsh -NoProfile -File $script:Gate -RepoRoot $Root 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $out }
}

# -PrivateRunners declares the labels as privateRunners (a manifest whose runner inventory is not
# in the repository) instead of ciHosts.runners.
function New-Fixture([string]$Name, [string]$Yaml, [string[]]$RunnerLabels = @(), [switch]$PrivateRunners) {
    $root = Join-Path $script:Scratch $Name
    $wf = Join-Path $root ".github/workflows"
    New-Item -ItemType Directory -Force -Path $wf | Out-Null
    Set-Content -LiteralPath (Join-Path $wf "x.yml") -Value $Yaml -Encoding UTF8
    if ($RunnerLabels.Count -gt 0) {
        New-Item -ItemType Directory -Force -Path (Join-Path $root ".anwisa") | Out-Null
        $cfg = if ($PrivateRunners) { @{ privateRunners = @{ opsRepo = "o/ops"; labels = $RunnerLabels } } | ConvertTo-Json -Depth 6 }
        else { @{ ciHosts = @{ runners = @(@{ name = "r1"; repo = "o/r"; labels = $RunnerLabels }) } } | ConvertTo-Json -Depth 6 }
        Set-Content -LiteralPath (Join-Path $root ".anwisa/factory.json") -Value $cfg -Encoding UTF8
    }
    return $root
}

try {
    Write-Case "Hosted runners AC-1: green on anwisa's own tree and on [self-hosted, linux]"
    $r = Invoke-HostedGate $script:RepoRoot
    Test-Case "anwisa tree exits 0" ($r.ExitCode -eq 0) $r.Output
    $consumerRoot = New-Fixture "ok" "jobs:`n  a:`n    runs-on: [self-hosted, linux]`n    steps: []"
    $r = Invoke-HostedGate $consumerRoot
    Test-Case "[self-hosted, linux] exits 0" ($r.ExitCode -eq 0) $r.Output

    Write-Case "PR language baseline applies to the consumer tree"
    $previousEvent, $previousEventPath, $previousWorkspace = $env:GITHUB_EVENT_NAME, $env:GITHUB_EVENT_PATH, $env:GITHUB_WORKSPACE
    try {
        $env:GITHUB_EVENT_NAME = 'pull_request'
        $env:GITHUB_EVENT_PATH = Join-Path $script:Scratch 'pull-request-event.json'
        @{ pull_request = @{ base = @{ sha = 'a' * 40 } } } | ConvertTo-Json -Depth 4 |
            Set-Content -LiteralPath $env:GITHUB_EVENT_PATH -Encoding UTF8
        $env:GITHUB_WORKSPACE = $script:RepoRoot
        $r = Invoke-HostedGate $script:RepoRoot
        Test-Case "anwisa PR tree exits 0 without a consumer baseline" ($r.ExitCode -eq 0) $r.Output

        $env:GITHUB_WORKSPACE = $consumerRoot
        $r = Invoke-HostedGate $consumerRoot
        Test-Case "consumer PR tree fails if its language baseline is missing" (
            $r.ExitCode -eq 1 -and $r.Output -match 'comment-language:.*comment-language\.json'
        ) $r.Output
    }
    finally {
        $env:GITHUB_EVENT_NAME, $env:GITHUB_EVENT_PATH, $env:GITHUB_WORKSPACE = $previousEvent, $previousEventPath, $previousWorkspace
    }

    $r = Invoke-HostedGate (New-Fixture "declared" "jobs:`n  a:`n    runs-on: [gates]" @("gates"))
    Test-Case "a label declared in .anwisa/factory.json exits 0" ($r.ExitCode -eq 0) $r.Output
    $r = Invoke-HostedGate (New-Fixture "declared-expr" "jobs:`n  a:`n    runs-on: `${{ cond && 'gates' || 'verify' }}" @("gates", "verify"))
    Test-Case "an expression over declared labels exits 0" ($r.ExitCode -eq 0) $r.Output
    $r = Invoke-HostedGate (New-Fixture "undeclared" "jobs:`n  a:`n    runs-on: [gates]")
    Test-Case "a label no manifest declares exits 1" ($r.ExitCode -eq 1) $r.Output

    Write-Case "Private runners: labels of a manifest whose runner inventory is not in the repository"
    $r = Invoke-HostedGate (New-Fixture "private" "jobs:`n  a:`n    runs-on: [verify-main]" @("gates", "verify-main") -PrivateRunners)
    Test-Case "a label declared in privateRunners exits 0" ($r.ExitCode -eq 0) $r.Output
    $r = Invoke-HostedGate (New-Fixture "private-other" "jobs:`n  a:`n    runs-on: [probe]" @("gates") -PrivateRunners)
    Test-Case "a label privateRunners does not declare exits 1" ($r.ExitCode -eq 1) $r.Output

    Write-Case "Hosted runners AC-1: red on the golden fixtures"
    $r = Invoke-HostedGate (New-Fixture "ubuntu" "jobs:`n  a:`n    runs-on: ubuntu-latest`n    steps: []")
    Test-Case "ubuntu-latest exits 1" ($r.ExitCode -eq 1) $r.Output
    Test-Case "ubuntu-latest names file, line and label" ($r.Output -match 'x\.yml: line 3.*ubuntu-latest') $r.Output
    $r = Invoke-HostedGate (New-Fixture "mw" "jobs:`n  a:`n    runs-on: macos-14`n  b:`n    runs-on: windows-2022")
    Test-Case "macos and windows exit 1" ($r.ExitCode -eq 1) $r.Output
    Test-Case "macos and windows are two violations" ($r.Output -match '2 violation') $r.Output
    $r = Invoke-HostedGate (New-Fixture "matrix" "jobs:`n  a:`n    strategy:`n      matrix:`n        os: [ubuntu-22.04]`n    runs-on: `${{ matrix.os }}")
    Test-Case "hosted label in a matrix exits 1" ($r.ExitCode -eq 1) $r.Output
    $r = Invoke-HostedGate (New-Fixture "matrix-inline" "jobs:`n  a:`n    runs-on: `${{ matrix.os == 'x' && 'ubuntu-22.04' || 'self-hosted' }}")
    Test-Case "hosted label inside an expression exits 1" ($r.ExitCode -eq 1) $r.Output
    $r = Invoke-HostedGate (New-Fixture "block" "jobs:`n  a:`n    runs-on:`n      - self-hosted`n      - ubuntu-latest")
    Test-Case "block list with a hosted label exits 1" ($r.ExitCode -eq 1) $r.Output
    $r = Invoke-HostedGate (New-Fixture "expr" "jobs:`n  a:`n    runs-on: `${{ vars.RUNNER }}")
    Test-Case "expression without self-hosted exits 1" ($r.ExitCode -eq 1) $r.Output
    $r = Invoke-HostedGate (New-Fixture "ext" "jobs:`n  b:`n    uses: other/repo/.github/workflows/x.yml@main")
    Test-Case "external reusable workflow exits 1" ($r.ExitCode -eq 1) $r.Output
    Test-Case "external reusable workflow names file, line and uses" ($r.Output -match 'x\.yml: line 3.*other/repo/\.github/workflows/x\.yml@main') $r.Output

    Write-Case "Hosted runners, neighbours: same-repository reuse, step actions, mapping form"
    $r = Invoke-HostedGate (New-Fixture "local" "jobs:`n  a:`n    uses: ./.github/workflows/y.yml`n  b:`n    runs-on: [self-hosted, linux]`n    steps:`n      - uses: actions/checkout@v4")
    Test-Case "local reusable workflow and step action exit 0" ($r.ExitCode -eq 0) $r.Output
    $r = Invoke-HostedGate (New-Fixture "map-ok" "jobs:`n  a:`n    runs-on:`n      labels: [self-hosted, linux]")
    Test-Case "mapping with self-hosted labels exits 0" ($r.ExitCode -eq 0) $r.Output
    $r = Invoke-HostedGate (New-Fixture "map-hosted" "jobs:`n  a:`n    runs-on:`n      group: g`n      labels: ubuntu-latest")
    Test-Case "mapping with a hosted label exits 1" ($r.ExitCode -eq 1) $r.Output
    $r = Invoke-HostedGate (New-Fixture "win-self" "jobs:`n  a:`n    runs-on: [self-hosted, Windows, preview]")
    Test-Case "self-hosted Windows for preview exits 0" ($r.ExitCode -eq 0) $r.Output
    $r = Invoke-HostedGate (New-Fixture "comment" "# runs-on: ubuntu-latest`njobs:`n  a:`n    runs-on: [self-hosted] # not ubuntu-latest")
    Test-Case "a comment naming a hosted label exits 0" ($r.ExitCode -eq 0) $r.Output

    Write-Case "Public CI: the public-CI switch is judged by the runner every other repository gets"
    $switch = "github.repository == 'usov-andrey/anwisa' && github.event.repository.visibility == 'public'"
    $r = Invoke-HostedGate (New-Fixture "switch-ok" "jobs:`n  a:`n    runs-on: `${{ $switch && 'ubuntu-latest' || 'gates' }}" @("gates"))
    Test-Case "switch to ubuntu-latest with a declared fallback exits 0" ($r.ExitCode -eq 0) $r.Output
    $r = Invoke-HostedGate (New-Fixture "switch-json" "jobs:`n  a:`n    runs-on: `${{ $switch && 'macos-latest' || fromJSON('[`"self-hosted`",`"linux`"]') }}")
    Test-Case "switch to macos-latest with a fromJSON self-hosted fallback exits 0" ($r.ExitCode -eq 0) $r.Output
    foreach ($case in @(
            @{ Name = 'hosted fallback'; RunsOn = "`${{ $switch && 'ubuntu-latest' || 'ubuntu-latest' }}" },
            @{ Name = 'hosted label inside an expression fallback'; RunsOn = "`${{ $switch && 'ubuntu-latest' || (cond && 'gates' || 'ubuntu-22.04') }}" },
            @{ Name = 'another repository'; RunsOn = "`${{ github.repository == 'example-owner/anwisa' && github.event.repository.visibility == 'public' && 'ubuntu-latest' || 'gates' }}" },
            @{ Name = 'no visibility clause'; RunsOn = "`${{ github.repository == 'usov-andrey/anwisa' && 'ubuntu-latest' || 'gates' }}" },
            @{ Name = 'a Windows hosted runner'; RunsOn = "`${{ $switch && 'windows-latest' || 'gates' }}" },
            @{ Name = 'an undeclared fallback'; RunsOn = "`${{ $switch && 'ubuntu-latest' || 'verify' }}" })) {
        $r = Invoke-HostedGate (New-Fixture ("switch-" + ($case.Name -replace '\W', '-')) "jobs:`n  a:`n    runs-on: $($case.RunsOn)" @("gates"))
        Test-Case "switch with $($case.Name) exits 1" ($r.ExitCode -eq 1) $r.Output
    }

    Write-Case "Public-only jobs: a job guard permits standard runners without a private fallback"
    foreach ($label in @('ubuntu-latest', 'macos-latest')) {
        foreach ($after in @($false, $true)) {
            $guard = "    if: $switch"
            $runner = "    runs-on: $label"
            $body = if ($after) { "$runner`n$guard" } else { "$guard`n$runner" }
            $r = Invoke-HostedGate (New-Fixture "guard-$label-$after" "jobs:`n  a:`n$body`n    steps: []")
            Test-Case "public-only $label, condition after runner=$after exits 0" ($r.ExitCode -eq 0) $r.Output
        }
    }
    foreach ($case in @(
            @{ Name = 'no visibility'; Body = "    if: github.repository == 'usov-andrey/anwisa'`n    runs-on: macos-latest" },
            @{ Name = 'another repository'; Body = "    if: github.repository == 'example-owner/anwisa' && github.event.repository.visibility == 'public'`n    runs-on: macos-latest" },
            @{ Name = 'step condition'; Body = "    runs-on: macos-latest`n    steps:`n      - if: $switch`n        run: true" },
            @{ Name = 'neighbour condition'; Body = "    if: $switch`n    runs-on: ubuntu-latest`n  b:`n    runs-on: macos-latest" },
            @{ Name = 'duplicate condition'; Body = "    if: $switch`n    runs-on: macos-latest`n    if: true" },
            @{ Name = 'weaker expression'; Body = "    if: $switch || true`n    runs-on: macos-latest" },
            @{ Name = 'Windows runner'; Body = "    if: $switch`n    runs-on: windows-latest" })) {
        $r = Invoke-HostedGate (New-Fixture ("guard-" + ($case.Name -replace '\W', '-')) "jobs:`n  a:`n$($case.Body)")
        Test-Case "public-only guard rejects $($case.Name)" ($r.ExitCode -eq 1) $r.Output
    }

    Write-Case "Hosted runners AC-2: factory-config-check and the gate share one function"
    $checkText = Get-Content -LiteralPath (Join-Path $script:RepoRoot "scripts\factory-config-check.ps1") -Raw
    $gateText = Get-Content -LiteralPath $script:Gate -Raw
    Test-Case "factory-config-check dot-sources lib/hosted-runners.ps1" ($checkText -match 'lib/hosted-runners\.ps1') ""
    Test-Case "the gate dot-sources lib/hosted-runners.ps1" ($gateText -match 'lib/hosted-runners\.ps1') ""
    Test-Case "factory-config-check does not define its own copy" ($checkText -notmatch '(?m)^function Get-WorkflowHostedRunsOn') ""
    . (Join-Path $script:RepoRoot "scripts\factory-config-check.ps1")
    Test-Case "Get-WorkflowHostedRunsOn comes from the shared lib" ((Get-Command Get-WorkflowHostedRunsOn).ScriptBlock.File -like '*lib*hosted-runners.ps1') ((Get-Command Get-WorkflowHostedRunsOn).ScriptBlock.File)
}
finally { Remove-Item -LiteralPath $script:Scratch -Recurse -Force -ErrorAction SilentlyContinue }

Complete-Tests
