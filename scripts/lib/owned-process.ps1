# PID ownership registry for background processes started by an agent.
# A record contains the PID and its StartTime ticks: a bare PID can be recycled by Windows.
#
# One agent can own more than one live background process at once: a game repository
# added a second registrant on top of a worker's own verify/tests process - the
# capture-evidence driver registers/removes its own driver process record independently, on the
# SAME agent id. The file therefore holds zero or more JSON records, one per line (JSON Lines /
# NDJSON), instead of exactly one JSON object: Register-OwnedProcess APPENDS a line per call
# instead of overwriting the file, and Remove-OwnedProcessRecord removes only the one line
# naming the given PID+StartTime, never the whole file, unless -All is passed explicitly
# (AC-2 - whole-file removal is allowed only by an explicit call). An old file written by the
# single-record format (one JSON object, no trailing records) is still exactly one line, so
# Get-OwnedProcessRecords below reads it unchanged (AC-3).

# The agent id also comes from its pre-3.1 variable name (scripts/lib/legacy-env.ps1).
. (Join-Path $PSScriptRoot 'legacy-env.ps1')

function Get-OwnedProcessRegistryRoot {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path $RepoRoot '.state\pids')
}

function Register-OwnedProcess {
    param(
        [Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process,
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$AgentId = (Get-AnwisaEnv -Name 'ANWISA_AGENT')
    )
    if ([string]::IsNullOrWhiteSpace($AgentId)) { throw 'ANWISA_AGENT is required to register a background PID.' }
    $root = Get-OwnedProcessRegistryRoot -RepoRoot $RepoRoot
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    $record = [pscustomobject]@{ pid = $Process.Id; startTimeTicks = $Process.StartTime.Ticks; agentId = $AgentId }
    $line = $record | ConvertTo-Json -Compress
    # Add-Content, not Set-Content (AC-1): a second registration for the same agent must add a
    # second line, not replace the first - Set-Content here is exactly the defect this issue
    # reports (a second registration for the same agent overwriting the first).
    Add-Content -LiteralPath (Join-Path $root "$AgentId.txt") -Value $line -Encoding utf8
}

function Get-OwnedProcessRecords {
    # This function is now called on EVERY
    # full dispatcher tick (Get-MechanicalLiveAgentCount's first signal), where
    # before that only the orphan-process sweep called it at all. On a checkout carrying a
    # large legacy `.state/pids` history (a sibling project's checkout, ~108 malformed lines
    # observed 29.09) the old `Write-Host "SKIPPED-BAD-OWNER-RECORD ..."` per bad line printed ~27KB of
    # diagnostic noise into the dispatcher's own stdout on every single tick - both bloating
    # its context budget and defeating the 2000-character tick-output cap (nothing
    # here goes through that cap's own truncation, because Write-Host bypasses the success
    # stream entirely). [CmdletBinding()] plus Write-Information moves these lines onto
    # PowerShell's information stream (6), which is silent by default
    # ($InformationPreference/$InformationAction both default to 'SilentlyContinue') - a caller
    # doing real diagnosis of a bad registry file opts back in with `-InformationAction
    # Continue` (or `6>&1`), everyone else's tick output stays exactly as clean as it was before
    # this function was called from a hot path.
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $roots = @((Get-OwnedProcessRegistryRoot -RepoRoot $RepoRoot))
    $worktrees = Join-Path $RepoRoot '.claude\worktrees'
    if (Test-Path -LiteralPath $worktrees) {
        $roots += @(Get-ChildItem -LiteralPath $worktrees -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName '.state\pids' })
    }
    foreach ($root in $roots | Select-Object -Unique) {
        foreach ($file in @(Get-ChildItem -LiteralPath $root -File -Filter '*.txt' -ErrorAction SilentlyContinue)) {
            # Read line-by-line, not -Raw + one ConvertFrom-Json (AC-1/AC-3): a file with several
            # registrations now holds several JSON objects, one per line, and each line is parsed
            # independently so one malformed line does not take down every other still-live
            # record in the same file. An old-format file (exactly one line, no trailing newline)
            # parses identically either way - this is a superset of the old behaviour, not a
            # format break.
            $lines = @(Get-Content -LiteralPath $file.FullName -ErrorAction SilentlyContinue | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            foreach ($line in $lines) {
                try {
                    $record = $line | ConvertFrom-Json -ErrorAction Stop
                    if ([int]$record.pid -gt 0 -and $null -ne $record.startTimeTicks) { $record }
                }
                catch { Write-Information "SKIPPED-BAD-OWNER-RECORD file=$($file.FullName) - $($_.Exception.Message)" }
            }
        }
    }
}

function Remove-OwnedProcessRecord {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$AgentId = (Get-AnwisaEnv -Name 'ANWISA_AGENT'),
        [int]$ProcessId,
        [long]$StartTimeTicks,
        # Explicit whole-file removal (AC-2): the only way to drop every record for this agent
        # at once. Without it, a caller must name -ProcessId (optionally -StartTimeTicks too) to
        # remove exactly one record - a bare call with neither is a caller bug, not a silent
        # "remove everything", so it throws instead of guessing.
        [switch]$All
    )
    if ([string]::IsNullOrWhiteSpace($AgentId)) { throw 'ANWISA_AGENT is required to remove a background PID record.' }
    $path = Join-Path (Get-OwnedProcessRegistryRoot -RepoRoot $RepoRoot) "$AgentId.txt"

    if ($All) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return
    }
    if ($ProcessId -le 0) {
        throw 'Remove-OwnedProcessRecord requires -ProcessId (to remove one record) or -All (to remove every record for this agent) - a bare call with neither would silently decide which.'
    }
    if (-not (Test-Path -LiteralPath $path)) { return }

    $hasStartTimeTicks = $PSBoundParameters.ContainsKey('StartTimeTicks')
    $lines = @(Get-Content -LiteralPath $path -ErrorAction SilentlyContinue | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $kept = @()
    foreach ($line in $lines) {
        $isMatch = $false
        try {
            $record = $line | ConvertFrom-Json -ErrorAction Stop
            if ([int]$record.pid -eq $ProcessId -and (-not $hasStartTimeTicks -or [int64]$record.startTimeTicks -eq [int64]$StartTimeTicks)) {
                $isMatch = $true
            }
        }
        catch {
            # A line this process cannot parse is left as-is rather than silently dropped - the
            # same "never wipe what we can't identify" posture Get-OwnedProcessRecords already
            # applies (SKIPPED-BAD-OWNER-RECORD), applied here to removal instead of reads.
        }
        if (-not $isMatch) { $kept += $line }
    }

    if ($kept.Count -eq 0) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    else {
        Set-Content -LiteralPath $path -Value $kept -Encoding utf8
    }
}
