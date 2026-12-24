# Repo-root resolution for stop-guard.ps1's check (2), plus its skip-visibility log (AC-2/AC-3).
#
# --- The defect this closes -----------------------------------------------------------------
#
# check (2) (scripts/hooks/stop-guard.ps1) used to resolve the repository it inspects ONLY from
# the hook payload's own `cwd` field. Measured directly (AC-1 - the real production script
# invoked with a real Stop/SubagentStop-shaped payload, not a hypothesis):
#   - A subagent launched via `Agent` with `isolation: worktree` gets a `cwd` INSIDE its own
#     worktree, on the claimed branch - `git -C $cwd ...` resolves correctly, check (2) works.
#   - A subagent that CONTINUES an existing worktree (this workspace's own rule: no `isolation`
#     for a resume/continuation, per docs/roles/dispatcher.md) inherits the PARENT session's
#     `cwd` - `<workspace>` in this workspace, which AGENTS.md itself documents as "universal entry
#     point and NOT a Git repository". `git -C "<workspace>" rev-parse ...` fails, `$branch` stays
#     null, check (2) is skipped WHOLE - silently, exit 0, indistinguishable from "checked, all
#     clean".
#
# --- The fix -------------------------------------------------------------------------------
#
# `Resolve-SessionRepoRoot` tries `cwd` first (unchanged fast path, still the common case and
# still correct for a real Stop event or an isolated-worktree SubagentStop). Only when that
# fails does it fall back to the session/subagent's OWN transcript - `agent_transcript_path` on
# a SubagentStop payload, `transcript_path` on a Stop payload (both part of the documented hook
# contract stop-guard.ps1's own header already verified against the live docs) - scanning it for
# the last real absolute path the session touched (an Edit/Write/Read `file_path`, or a `cd`/
# `git -C` target inside a shell command) and asking git to resolve upward from there. This is a
# single, TARGETED, BOUNDED read of the payload's own transcript path - not a directory search,
# not a scan of other sessions' history, and (review round 1, BLOCKING-1; round 3,
# BLOCKING-5) not a full-file read either: only a BYTE-bounded tail (last
# `$HookRepoRootMaxTranscriptBytes`, currently 8 MB) is read, under an additional wall-clock
# scan budget (`$HookRepoRootScanBudget`, currently 2.5s), and the scan returns the FIRST
# candidate that resolves rather than collecting every match in the file and reversing
# afterwards. A byte/time bound, not a line-count bound: round 1 originally used
# `-Tail 200` (lines), but round 3 review measured that these transcripts are a handful of
# enormous lines rather than many small ones - a 413.7 MB / 2413-line sample averages ~175
# KB/line, so 200 lines is only ~361 KB and often contains a single, unresolvable candidate
# (10/25 resolved on a 25-transcript sample, vs. 16/25 for the original unbounded scan).
# Raising the line count to compensate does not work either - `-MaxLines 1000` reached 4/6
# resolved on the disagreeing sample but cost 12.5s of this hook's 20s timeout, reintroducing
# BLOCKING-1. Bounding to the tail is also the semantically correct direction: this fallback
# wants the LAST directory the session touched, not the first one that ever appeared in the
# file.
#
# `git -C <any-path-inside-a-repo> rev-parse --show-toplevel` already walks up through parent
# directories on its own; this file does not re-implement that walk, it only widens WHICH path
# git is asked to start from.
#
# A transcript is scanned as raw text with defensive regexes, not parsed as strict JSON per
# line: the exact tool_use field names are not re-verified here (same defensive posture
# stop-guard.ps1 itself already uses for the `background_tasks` entry's type-discriminator
# field - see that file's own AC-3 comment), so this reads any plausible absolute-path shape
# rather than betting the whole fallback on one field name never seen confirmed against a live
# payload.
#
# --- Fail-open, same posture as stop-guard.ps1 itself ---------------------------------------
#
# Every function here returns a null/empty result on any error rather than throwing - a repo
# root that cannot be resolved must read as "check (2) could not run", never as a reason to
# block a stop for an unrelated internal failure.

function Get-GitToplevel {
    [CmdletBinding()]
    param([string]$Dir)

    if ([string]::IsNullOrWhiteSpace($Dir)) { return $null }
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return $null }
    try {
        $out = & git -C $Dir rev-parse --show-toplevel 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) { return ([string]$out).Trim() }
    }
    catch { }
    return $null
}

# Bound on how much of the transcript's tail is read/scanned (review round 1,
# BLOCKING-1; round 3, BLOCKING-5). A LINE-COUNT bound does not work: these transcripts
# are a handful of enormous lines rather than many small ones (round 3's 413.7 MB sample was
# 2413 lines at ~175 KB/line average), so a fixed line count either reads too little of the
# actual byte range that holds the session's last real paths (200 lines -> 361 KB -> often one
# candidate, outside the repo -> 10/25 resolved on the reviewer's 25-transcript sample) or costs
# too much wall-clock once raised to compensate (1000 lines -> 12.5s of the 20s hook timeout,
# reintroducing BLOCKING-1). The bound here is BYTES read from the tail, backward, in fixed-size
# chunks, under a wall-clock deadline - both track the actual cost of the scan, and neither
# depends on how the transcript happens to be laid out into lines.
$script:HookRepoRootMaxTranscriptBytes = 8mb
$script:HookRepoRootChunkBytes = 256kb
$script:HookRepoRootScanBudget = [TimeSpan]::FromSeconds(2.5)

function Get-TranscriptTailLines {
    # Reads up to $MaxBytes from the END of the file via seek + chunked backward reads (never
    # the whole file), splits on newlines, and returns them oldest-first - the same shape
    # `Get-Content -Tail` produced, but bounded by bytes instead of by line count so the cost is
    # independent of how large individual lines are.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [long]$MaxBytes = $script:HookRepoRootMaxTranscriptBytes,
        [int]$ChunkBytes = $script:HookRepoRootChunkBytes
    )

    $stream = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $length = $stream.Length
        if ($length -le 0) { return @() }

        $toRead = [Math]::Min($length, $MaxBytes)
        $buffer = New-Object byte[] $toRead
        $stream.Seek(-$toRead, [System.IO.SeekOrigin]::End) | Out-Null
        $readTotal = 0
        while ($readTotal -lt $toRead) {
            $n = $stream.Read($buffer, $readTotal, [Math]::Min($ChunkBytes, $toRead - $readTotal))
            if ($n -le 0) { break }
            $readTotal += $n
        }
        if ($readTotal -le 0) { return @() }

        $text = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $readTotal)
        # The seek almost certainly lands mid-line; drop a possibly-truncated first fragment
        # rather than risk matching a corrupt partial JSON line.
        $nl = $text.IndexOf("`n")
        if ($nl -ge 0 -and $toRead -lt $length) { $text = $text.Substring($nl + 1) }
        return ($text -split "`n")
    }
    catch { return @() }
    finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Resolve-RepoRootFromTranscript {
    [CmdletBinding()]
    param(
        [string]$TranscriptPath,
        [long]$MaxBytes = $script:HookRepoRootMaxTranscriptBytes,
        [TimeSpan]$ScanBudget = $script:HookRepoRootScanBudget
    )

    if ([string]::IsNullOrWhiteSpace($TranscriptPath)) { return $null }
    if (-not (Test-Path -LiteralPath $TranscriptPath -PathType Leaf)) { return $null }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        # A byte-bounded tail read, not a line-count bound (BLOCKING-5 above) - this is also the
        # direction this fallback wants: the LAST directory the session touched, not the first
        # one that ever appeared in the transcript.
        $lines = @(Get-TranscriptTailLines -Path $TranscriptPath -MaxBytes $MaxBytes)
    }
    catch { return $null }
    if ($lines.Count -eq 0) { return $null }

    # `file_path`/`path`/`notebook_path` - the absolute-path fields Edit/Write/Read/NotebookEdit
    # tool_use inputs are documented to carry. A `cd <dir>` or `git -C <dir>` target inside a
    # Bash/PowerShell command's own `command` string is a second, independent signal of a
    # directory the session was actually working in. The trailing class allows `\` (MINOR-3,
    # review round 1): excluding it truncated every Windows path at its first segment
    # (`cd <workspace>\personal\projects\anwisa` used to capture only `<workspace>`), which is exactly the
    # non-repo directory this fallback exists to route around.
    $pathPattern = '"(?:file_path|path|notebook_path)"\s*:\s*"((?:[A-Za-z]:\\\\|[A-Za-z]:\\|/)[^"]+)"'
    $cdPattern = '(?:^|[\s&|;])(?:cd|git\s+-C)\s+\\?"?((?:[A-Za-z]:\\\\|[A-Za-z]:\\|/)[^"\s]+)'

    $seen = New-Object System.Collections.Generic.HashSet[string]

    # Most-recent-line-first, and within a line, most-recent-match-first: return the FIRST
    # candidate that actually resolves via git instead of collecting every match in the file and
    # reversing afterwards (BLOCKING-1) - the scan can stop the moment it finds a usable root.
    # A wall-clock deadline (BLOCKING-5) bounds the resolve attempts themselves (each is a `git`
    # subprocess launch), independent of how many candidates the byte window happened to contain.
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        if ($stopwatch.Elapsed -ge $ScanBudget) { break }
        $line = $lines[$i]
        $lineCandidates = New-Object System.Collections.Generic.List[string]
        foreach ($m in [regex]::Matches($line, $pathPattern)) {
            $lineCandidates.Add(($m.Groups[1].Value -replace '\\\\', '\'))
        }
        foreach ($m in [regex]::Matches($line, $cdPattern)) {
            $lineCandidates.Add(($m.Groups[1].Value -replace '\\\\', '\'))
        }

        for ($j = $lineCandidates.Count - 1; $j -ge 0; $j--) {
            if ($stopwatch.Elapsed -ge $ScanBudget) { break }
            $candidate = $lineCandidates[$j]
            if (-not $seen.Add($candidate)) { continue }
            $dir = $candidate
            if (Test-Path -LiteralPath $dir -PathType Leaf) { $dir = Split-Path -Parent $dir }
            if ([string]::IsNullOrWhiteSpace($dir)) { continue }
            $top = Get-GitToplevel $dir
            if ($top) {
                return [pscustomobject]@{ Root = $top; Source = "transcript:$TranscriptPath" }
            }
        }
    }

    return $null
}

function Resolve-SessionRepoRoot {
    [CmdletBinding()]
    param(
        [string]$Cwd,
        [string]$TranscriptPath
    )

    if ($Cwd) {
        $top = Get-GitToplevel $Cwd
        if ($top) {
            return [pscustomobject]@{ Root = $top; Source = "cwd" }
        }
    }

    $fromTranscript = Resolve-RepoRootFromTranscript -TranscriptPath $TranscriptPath
    if ($fromTranscript) { return $fromTranscript }

    return [pscustomobject]@{ Root = $null; Source = $null }
}

# --- AC-3: make a check-(2) skip visible, without ever blocking on the logging itself --------
#
# One line per skip, appended to `.state/hook-logs/stop-guard-check2-skips.log` (gitignored
# local state, `.state/` - not a merge/verify artifact, not a claim about production evidence
# beyond "this hook ran on this host"). Every step here is wrapped so a logging failure (locked
# file, missing directory, read-only mount) can NEVER turn into a blocked stop - the same
# fail-open discipline the rest of this hook already applies to git itself.
function Write-StopGuardCheck2Skip {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Reason,
        # The HOOK SCRIPT's own directory (its caller's `$PSScriptRoot`, e.g. scripts/hooks),
        # never the subject session's - explicit, not re-derived from this function's own
        # $PSScriptRoot, so the log always lands in THIS repo regardless of which repo (anwisa,
        # another project, ...) the stopping session itself was working in.
        [Parameter(Mandatory)][string]$HookScriptRoot,
        [string]$HookEvent,
        [string]$SessionId,
        [string]$AgentId,
        [string]$Cwd,
        [string]$ResolvedRoot,
        [string]$Branch
    )

    try {
        $repoRootForLog = $null
        try {
            $repoRootForLog = & git -C $HookScriptRoot rev-parse --show-toplevel 2>$null
            if ($LASTEXITCODE -ne 0) { $repoRootForLog = $null }
        }
        catch { $repoRootForLog = $null }
        if (-not $repoRootForLog) { return }

        $logDir = Join-Path ([string]$repoRootForLog).Trim() ".state/hook-logs"
        New-Item -ItemType Directory -Force -Path $logDir -ErrorAction Stop | Out-Null
        $logPath = Join-Path $logDir "stop-guard-check2-skips.log"

        $fields = [ordered]@{
            ts        = [DateTime]::UtcNow.ToString("o")
            event     = $HookEvent
            reason    = $Reason
            sessionId = $SessionId
            agentId   = $AgentId
            cwd       = $Cwd
            resolved  = $ResolvedRoot
            branch    = $Branch
        }
        $line = ($fields.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join " "
        Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        # Logging must never be why a stop blocks or throws - see header.
    }
}
