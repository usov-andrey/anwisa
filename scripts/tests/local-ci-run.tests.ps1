# Regression for scripts/local-ci-run.ps1.
#
# Runs the real script against synthetic gate tables (Command = "exit 0" / "exit 1" / ...) and
# scripts/tests/helpers/fake-gh-statuses.ps1 standing in for the Statuses API - no network
# access, no real PR needed (every invocation passes -Sha directly, so `gh pr view` is never
# called). Every case is checked by exit code, the fake's own recorded status history, and log
# file content - never by timing (timing-based checks flake). Structure mirrors
# scripts/tests/publish-ci-status.tests.ps1 (and, at the time it was written,
# scripts/tests/publish-independent-approve-check.tests.ps1 - deleted with its subject, in git
# history), the closest templates.

. "$PSScriptRoot\_harness.ps1"

$script:FakeGhStatuses = Get-TestShim "fake-gh-statuses"
$script:LocalCiScript = Join-Path $script:RepoRoot "scripts\local-ci-run.ps1"
$script:ScratchDir = Join-Path $script:LockRoot "local-ci-scratch"
New-DirectoryWithRetry $script:ScratchDir

function New-StatePath([string]$name) { return Join-Path $script:ScratchDir "$name-statuses.json" }

function New-ScratchLogDir([string]$name) {
    $p = Join-Path $script:ScratchDir "$name-logs"
    New-DirectoryWithRetry $p
    return $p
}

function Get-Statuses([string]$statePath) {
    if (-not (Test-Path $statePath)) { return @() }
    $text = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8
    if (-not $text.Trim()) { return @() }
    return @(($text | ConvertFrom-Json).statuses)
}

# Runs local-ci-run.ps1 as a child process (own PowerShell host, per Start-Child's contract in
# _harness.ps1) so its `exit N` terminates that process, not this test runner. -GatesLiteral is
# raw PowerShell source for an array-of-hashtables expression (e.g. "@(@{Name='a';
# Command='exit 0'})") - it is spliced directly into the child's own script text, not passed as
# a serialized string, so the child parses and binds it exactly the way a real caller's
# -Gates argument would be bound.
function Invoke-LocalCiRun {
    param(
        [string]$StatePath,
        [string]$LogRoot,
        [string]$Repo,
        [string]$Sha,
        [int]$PRNumber,
        [string]$GatesLiteral,
        [string]$OutName
    )
    $outFile = Get-OutPath $OutName
    $cmd = "`$env:ANWISA_GH_STATUSES_STATE='$StatePath'; `$env:ANWISA_LOCAL_CI_LOG_ROOT='$LogRoot'; " +
    "& '$script:LocalCiScript' -PR $PRNumber -Repo '$Repo' -Sha '$Sha' -Gates $GatesLiteral -GhPath '$script:FakeGhStatuses'"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

Write-Case "All-passing gate table: overall exit 0, every context ends success, pending seen before success for each gate"

$state1 = New-StatePath "allpass"
$logRoot1 = New-ScratchLogDir "allpass"
$gatesLiteral1 = "@(@{Name='local-ci/gate-a'; Command='exit 0'}, @{Name='local-ci/gate-b'; Command='Write-Output hello-from-gate-b; exit 0'})"
$r1 = Invoke-LocalCiRun -StatePath $state1 -LogRoot $logRoot1 -Repo "example/repo" -Sha "sha1111" -PRNumber 174 -GatesLiteral $gatesLiteral1 -OutName "run1"
Test-Case "all-pass: overall exit 0" ($r1.ExitCode -eq 0) "output: $($r1.Output)"

$statuses1 = @(Get-Statuses $state1)
Test-Case "all-pass: 4 status calls recorded (2 gates x pending+success)" ($statuses1.Count -eq 4) "statuses: $($statuses1 | ConvertTo-Json -Depth 6)"

$gateA1 = @($statuses1 | Where-Object { $_.context -eq "local-ci/gate-a" })
Test-Case "all-pass: gate-a has exactly 2 status entries" ($gateA1.Count -eq 2) "statuses: $($statuses1 | ConvertTo-Json -Depth 6)"
Test-Case "all-pass: gate-a went pending THEN success, in that order" (
    $gateA1.Count -eq 2 -and $gateA1[0].state -eq "pending" -and $gateA1[1].state -eq "success"
) "statuses: $($statuses1 | ConvertTo-Json -Depth 6)"

$gateB1 = @($statuses1 | Where-Object { $_.context -eq "local-ci/gate-b" })
Test-Case "all-pass: gate-b has exactly 2 status entries" ($gateB1.Count -eq 2) "statuses: $($statuses1 | ConvertTo-Json -Depth 6)"
Test-Case "all-pass: gate-b went pending THEN success, in that order" (
    $gateB1.Count -eq 2 -and $gateB1[0].state -eq "pending" -and $gateB1[1].state -eq "success"
) "statuses: $($statuses1 | ConvertTo-Json -Depth 6)"

Write-Case "A gate table with one deliberately failing gate mixed with passing ones (AC-5)"

$state2 = New-StatePath "mixed"
$logRoot2 = New-ScratchLogDir "mixed"
$gatesLiteral2 = "@(@{Name='local-ci/gate-pass1'; Command='exit 0'}, @{Name='local-ci/gate-fail'; Command='exit 1'}, @{Name='local-ci/gate-pass2'; Command='exit 0'})"
$r2 = Invoke-LocalCiRun -StatePath $state2 -LogRoot $logRoot2 -Repo "example/repo" -Sha "sha2222" -PRNumber 175 -GatesLiteral $gatesLiteral2 -OutName "run2"
Test-Case "mixed: overall exit is nonzero" ($r2.ExitCode -ne 0) "output: $($r2.Output)"
Test-Case "mixed: overall exit is exactly 1 (ran fine, a gate failed - distinct from 2, an infra error)" ($r2.ExitCode -eq 1) "output: $($r2.Output)"

$statuses2 = @(Get-Statuses $state2)

$failGate2 = @($statuses2 | Where-Object { $_.context -eq "local-ci/gate-fail" })
Test-Case "mixed: gate-fail's published context ends at failure, via pending first" (
    $failGate2.Count -eq 2 -and $failGate2[0].state -eq "pending" -and $failGate2[1].state -eq "failure"
) "statuses: $($statuses2 | ConvertTo-Json -Depth 6)"

$pass1Gate2 = @($statuses2 | Where-Object { $_.context -eq "local-ci/gate-pass1" })
Test-Case "mixed: gate-pass1 (BEFORE the failing gate) still got its own correct pending->success sequence" (
    $pass1Gate2.Count -eq 2 -and $pass1Gate2[0].state -eq "pending" -and $pass1Gate2[1].state -eq "success"
) "statuses: $($statuses2 | ConvertTo-Json -Depth 6)"

$pass2Gate2 = @($statuses2 | Where-Object { $_.context -eq "local-ci/gate-pass2" })
Test-Case "mixed: gate-pass2 (AFTER the failing gate) still ran and got its own correct sequence - proves continue-on-failure, not short-circuit" (
    $pass2Gate2.Count -eq 2 -and $pass2Gate2[0].state -eq "pending" -and $pass2Gate2[1].state -eq "success"
) "statuses: $($statuses2 | ConvertTo-Json -Depth 6)"

Write-Case "A gate whose Command names a program that cannot be resolved at all reports failure, not a silent false success (found live against a real PR - see Start-ChildCommand's own header comment)"

$state2b = New-StatePath "unresolvable"
$logRoot2b = New-ScratchLogDir "unresolvable"
$gatesLiteral2b = "@(@{Name='local-ci/gate-unresolvable'; Command='this-program-does-not-exist-anywhere-xyz123'})"
$r2b = Invoke-LocalCiRun -StatePath $state2b -LogRoot $logRoot2b -Repo "example/repo" -Sha "sha2b22" -PRNumber 177 -GatesLiteral $gatesLiteral2b -OutName "run2b"
Test-Case "unresolvable command: overall exit is 1 (a gate failed), not 0" ($r2b.ExitCode -eq 1) "output: $($r2b.Output)"

$statuses2b = @(Get-Statuses $state2b)
$unresolvable2b = @($statuses2b | Where-Object { $_.context -eq "local-ci/gate-unresolvable" })
Test-Case "unresolvable command: published context ends at failure, via pending first (NOT success)" (
    $unresolvable2b.Count -eq 2 -and $unresolvable2b[0].state -eq "pending" -and $unresolvable2b[1].state -eq "failure"
) "statuses: $($statuses2b | ConvertTo-Json -Depth 6)"

Write-Case "A log file is written under the resolved log dir and contains each gate's name and exit code"

$logFiles1 = @(Get-ChildItem -LiteralPath $logRoot1 -Filter "pr174-*.log" -File -ErrorAction SilentlyContinue)
Test-Case "log file exists under the env-var-overridden log root" ($logFiles1.Count -eq 1) "files: $(($logFiles1 | ForEach-Object { $_.Name }) -join ', ')"

if ($logFiles1.Count -eq 1) {
    $logContent1 = Get-Content -LiteralPath $logFiles1[0].FullName -Raw -Encoding UTF8
    Test-Case "log mentions gate-a by name" ($logContent1 -match "local-ci/gate-a") "log: $logContent1"
    Test-Case "log mentions gate-b by name" ($logContent1 -match "local-ci/gate-b") "log: $logContent1"
    Test-Case "log records exit code 0 twice (once per passing gate)" (
        @([regex]::Matches($logContent1, "exit code: 0")).Count -ge 2
    ) "log: $logContent1"
    Test-Case "log captured gate-b's own stdout" ($logContent1 -match "hello-from-gate-b") "log: $logContent1"
}

$logFiles2 = @(Get-ChildItem -LiteralPath $logRoot2 -Filter "pr175-*.log" -File -ErrorAction SilentlyContinue)
Test-Case "mixed run also wrote its own log file" ($logFiles2.Count -eq 1) "files: $(($logFiles2 | ForEach-Object { $_.Name }) -join ', ')"
if ($logFiles2.Count -eq 1) {
    $logContent2 = Get-Content -LiteralPath $logFiles2[0].FullName -Raw -Encoding UTF8
    Test-Case "mixed run's log mentions the failing gate and exit code 1" (
        $logContent2 -match "local-ci/gate-fail" -and $logContent2 -match "exit code: 1"
    ) "log: $logContent2"
}

Write-Case "-Gates with zero elements is handled sanely: exit 0, log still written, no crash"

$state3 = New-StatePath "empty"
$logRoot3 = New-ScratchLogDir "empty"
$r3 = Invoke-LocalCiRun -StatePath $state3 -LogRoot $logRoot3 -Repo "example/repo" -Sha "sha3333" -PRNumber 176 -GatesLiteral "@()" -OutName "run3"
Test-Case "empty gates: exit 0" ($r3.ExitCode -eq 0) "output: $($r3.Output)"

$logFiles3 = @(Get-ChildItem -LiteralPath $logRoot3 -Filter "pr176-*.log" -File -ErrorAction SilentlyContinue)
Test-Case "empty gates: a log file was still written" ($logFiles3.Count -eq 1) "files: $(($logFiles3 | ForEach-Object { $_.Name }) -join ', ')"
Test-Case "empty gates: no status calls recorded (nothing to publish for)" ((Get-Statuses $state3).Count -eq 0) "statuses: $((Get-Statuses $state3) | ConvertTo-Json -Depth 6)"

Complete-Tests
