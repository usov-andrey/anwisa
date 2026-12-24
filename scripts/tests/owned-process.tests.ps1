# Scripts/lib/owned-process.ps1's registry used to hold exactly one
# record per agent file - a second Register-OwnedProcess call for the same agent (a game
# repository added a second registrant, the capture-evidence driver, on top of a worker's own
# background process) silently overwrote the first, and Remove-OwnedProcessRecord deleted the
# whole file, taking any other still-live record with it. Cases below cover the AC list directly:
#
#   AC-1: two registrations for the same agent produce two records, both returned by
#         Get-OwnedProcessRecords.
#   AC-2: removing one record (by PID+StartTime) leaves the other untouched; removing everything
#         needs the explicit -All switch - a bare call naming neither -ProcessId nor -All throws
#         instead of silently guessing.
#   AC-3: an old-format file (the OLD single-JSON-object format, no trailing newline) is still read
#         correctly - the new NDJSON reader is a superset of the old Raw+ConvertFrom-Json read,
#         not a format break.
. "$PSScriptRoot\_harness.ps1"
. (Join-Path (Split-Path $PSScriptRoot -Parent) "lib\owned-process.ps1")

$repoRoot = Join-Path ([System.IO.Path]::GetTempPath()) "owned-process-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$pidsRoot = Join-Path $repoRoot ".state\pids"

function New-FakeProcess {
    # A real, independently-killable child process - never this test file's own $PID - so
    # $Process.Id/$Process.StartTime are genuine values, the same shape Register-OwnedProcess's
    # real caller (a worker registering its own background verify/tests process) hands it.
    return (Start-Process -FilePath $script:PsExe -ArgumentList @("-NoProfile", "-Command", "Start-Sleep -Seconds 60") -PassThru -NoNewWindow)
}

try {
    New-Item -ItemType Directory -Force -Path $pidsRoot | Out-Null
    $agentId = "owned-process-test-agent"
    $recordPath = Join-Path $pidsRoot "$agentId.txt"

    # ---------------------------------------------------------------------------------------
    # AC-1: two registrations of the same agent give two records, both returned.
    # ---------------------------------------------------------------------------------------
    Write-Case "Multi-record AC-1: a second registration does not overwrite the first"

    $procA = New-FakeProcess
    $procB = New-FakeProcess
    try {
        Register-OwnedProcess -Process $procA -RepoRoot $repoRoot -AgentId $agentId
        Register-OwnedProcess -Process $procB -RepoRoot $repoRoot -AgentId $agentId

        $lineCount = @(Get-Content -LiteralPath $recordPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
        Test-Case "the registry file holds two lines, not one overwritten line" ($lineCount -eq 2) "lineCount=$lineCount, expected 2"

        $records = @(Get-OwnedProcessRecords -RepoRoot $repoRoot | Where-Object { $_.agentId -eq $agentId })
        Test-Case "Get-OwnedProcessRecords returns both records" ($records.Count -eq 2) "records.Count=$($records.Count), expected 2"
        Test-Case "the first process's record is present" (@($records | Where-Object { [int]$_.pid -eq $procA.Id -and [int64]$_.startTimeTicks -eq [int64]$procA.StartTime.Ticks }).Count -eq 1) "procA (pid=$($procA.Id)) not found among returned records"
        Test-Case "the second process's record is present" (@($records | Where-Object { [int]$_.pid -eq $procB.Id -and [int64]$_.startTimeTicks -eq [int64]$procB.StartTime.Ticks }).Count -eq 1) "procB (pid=$($procB.Id)) not found among returned records"

        # ---------------------------------------------------------------------------------------
        # AC-2: removing one record (PID+StartTime) leaves the other alone; a bare call with
        # neither -ProcessId nor -All is refused instead of guessing which behaviour was meant.
        # ---------------------------------------------------------------------------------------
        Write-Case "Multi-record AC-2: removing one PID's record does not touch the other"

        $threwOnBareCall = $false
        try { Remove-OwnedProcessRecord -RepoRoot $repoRoot -AgentId $agentId }
        catch { $threwOnBareCall = $true }
        Test-Case "a bare call naming neither -ProcessId nor -All throws" $threwOnBareCall "Remove-OwnedProcessRecord with neither -ProcessId nor -All should have thrown"

        Remove-OwnedProcessRecord -RepoRoot $repoRoot -AgentId $agentId -ProcessId $procA.Id -StartTimeTicks $procA.StartTime.Ticks

        $afterRemoveOne = @(Get-OwnedProcessRecords -RepoRoot $repoRoot | Where-Object { $_.agentId -eq $agentId })
        Test-Case "exactly one record remains after removing procA's" ($afterRemoveOne.Count -eq 1) "records.Count=$($afterRemoveOne.Count), expected 1"
        Test-Case "the remaining record is procB's, not procA's" ($afterRemoveOne.Count -eq 1 -and [int]$afterRemoveOne[0].pid -eq $procB.Id) "remaining pid=$($afterRemoveOne[0].pid), expected $($procB.Id)"

        # ---------------------------------------------------------------------------------------
        # AC-2 (continued): -All removes the whole file, the only path that drops every record
        # for this agent at once.
        # ---------------------------------------------------------------------------------------
        Write-Case "Multi-record AC-2: -All removes every remaining record explicitly"

        Remove-OwnedProcessRecord -RepoRoot $repoRoot -AgentId $agentId -All
        Test-Case "the registry file is gone after -All" (-not (Test-Path -LiteralPath $recordPath)) "expected $recordPath to be removed by -All"
        $afterAll = @(Get-OwnedProcessRecords -RepoRoot $repoRoot | Where-Object { $_.agentId -eq $agentId })
        Test-Case "no records for this agent remain after -All" ($afterAll.Count -eq 0) "records.Count=$($afterAll.Count), expected 0"
    }
    finally {
        if (-not $procA.HasExited) { Stop-Process -Id $procA.Id -Force -ErrorAction SilentlyContinue }
        if (-not $procB.HasExited) { Stop-Process -Id $procB.Id -Force -ErrorAction SilentlyContinue }
    }

    # ---------------------------------------------------------------------------------------
    # AC-3: an old-format file (single JSON object, no trailing newline - exactly what
    # Register-OwnedProcess used to write via Set-Content) is still read correctly. This is a
    # revert check too: on the code before this issue's fix, Get-OwnedProcessRecords read the
    # whole file with -Raw + one ConvertFrom-Json - a file holding a SECOND registration's line
    # underneath the first (what AC-1 exercises above) would make that single ConvertFrom-Json
    # throw ("not a valid JSON document") and the whole file would be skipped as
    # SKIPPED-BAD-OWNER-RECORD instead of returning both records.
    # ---------------------------------------------------------------------------------------
    Write-Case "Multi-record AC-3: an old single-record file (old format) is still read"

    $legacyAgentId = "owned-process-test-legacy-agent"
    $legacyPath = Join-Path $pidsRoot "$legacyAgentId.txt"
    $legacyRecord = [pscustomobject]@{ pid = 424242; startTimeTicks = 638600000000000000; agentId = $legacyAgentId }
    # Set-Content, matching the OLD Register-OwnedProcess exactly - no trailing newline, one
    # JSON object, never Add-Content - so this really is the legacy on-disk shape, not a
    # roundabout way of writing the new NDJSON format with only one line in it.
    ($legacyRecord | ConvertTo-Json -Compress) | Set-Content -LiteralPath $legacyPath -Encoding utf8 -NoNewline

    $legacyRecords = @(Get-OwnedProcessRecords -RepoRoot $repoRoot | Where-Object { $_.agentId -eq $legacyAgentId })
    Test-Case "the legacy single-object file yields exactly one record" ($legacyRecords.Count -eq 1) "records.Count=$($legacyRecords.Count), expected 1"
    Test-Case "the legacy record's pid/startTimeTicks round-trip" ($legacyRecords.Count -eq 1 -and [int]$legacyRecords[0].pid -eq 424242 -and [int64]$legacyRecords[0].startTimeTicks -eq 638600000000000000) "legacy record did not round-trip: $($legacyRecords | ConvertTo-Json -Compress)"
    Remove-OwnedProcessRecord -RepoRoot $repoRoot -AgentId $legacyAgentId -All

    # ---------------------------------------------------------------------------------------
    # A bad registry line must not print
    # SKIPPED-BAD-OWNER-RECORD to the console/host by default any more (this function is now
    # called on every dispatcher tick - see Get-OwnedProcessRecords's own updated header - so a
    # checkout with a large malformed-record history no longer floods the tick's stdout and
    # blows past the 2000-char tick budget). Write-Host writes straight to the host,
    # bypassing every stream redirection AND ordinary `$x = ...`/pipeline capture in the SAME
    # process (confirmed manually: `$x = Test-Host` in this repo's own PowerShell still printed
    # to the console even though $x came back empty) - the only way to observe the real,
    # pre-fix defect is to check an actual child process's own stdout, exactly what a dispatcher
    # tick's own console/log capture sees. RED before the fix: the child's stdout contained
    # SKIPPED-BAD-OWNER-RECORD unconditionally; GREEN after: it is silent unless the child is
    # told -InformationAction Continue.
    # ---------------------------------------------------------------------------------------
    Write-Case "Quiet diagnostics: bad owner records diagnose via Information stream, not Write-Host"

    $badAgentId = "owned-process-test-bad-record-agent"
    $badPath = Join-Path $pidsRoot "$badAgentId.txt"
    "this is not json" | Set-Content -LiteralPath $badPath -Encoding utf8 -NoNewline

    $libPath = Join-Path (Split-Path $PSScriptRoot -Parent) "lib\owned-process.ps1"
    $escapedLib = $libPath -replace "'", "''"
    $escapedRoot = $repoRoot -replace "'", "''"

    $defaultChildOutput = & $script:PsExe -NoProfile -Command ". '$escapedLib'; Get-OwnedProcessRecords -RepoRoot '$escapedRoot' | Out-Null" 2>&1 | Out-String
    Test-Case "a bad record produces no SKIPPED-BAD-OWNER-RECORD text on a plain child process's own stdout" ($defaultChildOutput -notmatch 'SKIPPED-BAD-OWNER-RECORD') "child stdout unexpectedly contained the diagnostic line: $defaultChildOutput"

    $explicitChildOutput = & $script:PsExe -NoProfile -Command ". '$escapedLib'; Get-OwnedProcessRecords -RepoRoot '$escapedRoot' -InformationAction Continue | Out-Null" 2>&1 | Out-String
    Test-Case "the diagnostic is still available via -InformationAction Continue" ($explicitChildOutput -match 'SKIPPED-BAD-OWNER-RECORD') "-InformationAction Continue did not surface the diagnostic on the child's stdout: $explicitChildOutput"

    Remove-Item -LiteralPath $badPath -Force -ErrorAction SilentlyContinue
}
finally {
    Remove-Item -LiteralPath $repoRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-Tests
