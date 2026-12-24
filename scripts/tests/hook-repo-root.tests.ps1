# Regression for scripts/lib/hook-repo-root.ps1's byte/time bond itself, found in
# review round 4.
#
# What was missing: every fixture in scripts/tests/stop-guard.tests.ps1 is a single-line
# transcript a few hundred bytes long, so `Get-TranscriptTailLines`/
# `Resolve-RepoRootFromTranscript` always take the `$toRead -eq $length` branch (whole file
# fits inside `$MaxBytes`) - the real production path, a transcript LARGER than
# `$HookRepoRootMaxTranscriptBytes` (8mb) whose tail is read via seek + chunked backward reads
# and whose possibly-truncated first fragment is dropped (`$toRead -lt $length`), was never
# exercised by any repository test. The same gap applies to `$HookRepoRootScanBudget`: no test
# ever passed a near-zero budget and checked the scan bails out instead of hanging or resolving
# anyway. A regression in either bond (its own history: review round 2 introduced a
# line-count bond and silently dropped resolution from 16/25 to 10/25 transcripts - caught only
# by a reviewer's manual measurement on a live host, never by CI) would pass every existing
# check here unnoticed.
#
# This file calls the two functions directly with small `-MaxBytes`/`-ScanBudget` values
# instead of building multi-megabyte fixtures - the byte/time BOUNDARY is what needs proving,
# not any particular absolute size, and a several-kilobyte fixture exercises the exact same
# `$toRead -lt $length` branch a real 8mb+ transcript does.

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "scripts/lib/hook-repo-root.ps1 byte/time bond" {

    BeforeAll {
        $script:ScriptsRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $script:ScriptsRoot "lib\hook-repo-root.ps1")

        # A throwaway, freshly git-init'd repo to point fixture "file_path" candidates at - the
        # same shape scripts/tests/stop-guard.tests.ps1's own New-ScratchGitRepo/$script:AheadRepo
        # already use, not this worktree's own root: `Resolve-RepoRootFromTranscript`'s own
        # `Test-Path -PathType Leaf` check (hook-repo-root.ps1) requires the candidate's
        # `readme.txt` to actually EXIST on disk before it will split to the parent directory a
        # git-toplevel lookup can resolve - a candidate pointing at a file that was never created
        # fails that check and the whole line is skipped, silently proving nothing.
        $script:RepoDir = Join-Path $TestDrive "repo"
        New-Item -ItemType Directory -Force -Path $script:RepoDir | Out-Null
        & git -C $script:RepoDir init -q
        Set-Content -LiteralPath (Join-Path $script:RepoDir "readme.txt") -Value "init" -Encoding UTF8
        # The canonical form `Get-GitToplevel` (git itself) will answer with - always
        # forward-slashed, even on Windows - captured once here so every assertion below compares
        # against what git actually says, not against $script:RepoDir's own (backslash) spelling.
        $script:RepoDirCanonical = (& git -C $script:RepoDir rev-parse --show-toplevel).Trim()

        # A directory that is NOT inside any git repository, for the "candidate resolves to no
        # repo" arm - $TestDrive itself is never git-initialized. No readme.txt needed here: this
        # candidate must never resolve, whether or not the Leaf check passes.
        $script:NonRepoDir = Join-Path $TestDrive "non-repo"
        New-Item -ItemType Directory -Force -Path $script:NonRepoDir | Out-Null

        # One padding line, several hundred bytes, that carries no plausible path at all -
        # used to inflate a fixture past -MaxBytes without itself being a candidate.
        function New-PaddingLine([int]$Index) {
            return ('{"type":"assistant","message":{"content":[{"type":"text","text":"padding line ' + $Index + ' ' + ('x' * 200) + '"}]}}')
        }

        # A JSONL line shaped like a real Read tool_use, `file_path` pointing at $Dir - the
        # exact shape scripts/tests/stop-guard.tests.ps1's own New-FixtureTranscript builds, and
        # the shape the production regex in hook-repo-root.ps1 is written to match: a real,
        # doubled backslash on disk (what `ConvertTo-Json` would also produce), not a single one.
        function New-PathLine([string]$Dir) {
            $filePath = Join-Path $Dir "readme.txt"
            $jsonFilePath = $filePath -replace '\\', '\\\\'
            return ('{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"' + $jsonFilePath + '"}}]}}')
        }

        # Builds a transcript file at $Path from $Lines (one per array element, newline-joined),
        # padded with plain filler lines until the file is at least $MinBytes long - large
        # enough that a small -MaxBytes in the cases below genuinely truncates it, the same
        # `$toRead -lt $length` branch a real 8mb+ production transcript takes.
        function New-SizedTranscript([string]$Path, [string[]]$Lines, [int]$MinBytes) {
            $all = New-Object System.Collections.Generic.List[string]
            $all.AddRange([string[]]$Lines)
            $i = 0
            while (($all -join "`n").Length -lt $MinBytes) {
                $all.Add((New-PaddingLine $i))
                $i++
            }
            # No trailing newline: mirrors the fixtures in stop-guard.tests.ps1 (Set-Content
            # writes exactly the joined lines) and keeps the byte count under this function's
            # control instead of adding a null final element after the last `\n`.
            Set-Content -LiteralPath $Path -Value ($all -join "`n") -Encoding UTF8 -NoNewline
            return (Get-Item -LiteralPath $Path).Length
        }

        # Same padding strategy as New-SizedTranscript, but padding is inserted BETWEEN
        # $HeadLine and $TailLine rather than after every given line - needed whenever the test
        # cares which of two candidate lines ends up in the file's own TAIL (padding appended
        # only at the end, as New-SizedTranscript does, would leave $TailLine in the middle of
        # the file instead).
        function New-PaddedTranscript([string]$Path, [string]$HeadLine, [string]$TailLine, [int]$MinBytes) {
            $all = New-Object System.Collections.Generic.List[string]
            $all.Add($HeadLine)
            $i = 0
            while (($all -join "`n").Length -lt $MinBytes) {
                $all.Add((New-PaddingLine $i))
                $i++
            }
            $all.Add($TailLine)
            Set-Content -LiteralPath $Path -Value ($all -join "`n") -Encoding UTF8 -NoNewline
            return (Get-Item -LiteralPath $Path).Length
        }
    }

    Context "AC-1: Get-TranscriptTailLines / Resolve-RepoRootFromTranscript, small -MaxBytes on a multi-KB fixture" {

        It "resolves a candidate that lives only in the TAIL, within a small -MaxBytes window" {
            $path = Join-Path $TestDrive "tail-only.jsonl"
            # Head: a candidate, but not the repo one - proves it is the TAIL line that
            # resolved, not this one (a small -MaxBytes must never even see the head line).
            $headLine = New-PathLine $script:NonRepoDir
            $tailLine = New-PathLine $script:RepoDir
            $size = New-PaddedTranscript -Path $path -HeadLine $headLine -TailLine $tailLine -MinBytes 4096
            $size | Should -BeGreaterThan 1024

            $result = Resolve-RepoRootFromTranscript -TranscriptPath $path -MaxBytes 1kb -ScanBudget ([TimeSpan]::FromSeconds(5))
            $result | Should -Not -BeNullOrEmpty
            $result.Root | Should -Be $script:RepoDirCanonical
        }

        It "does not resolve a candidate that lives only in the HEAD, outside a small -MaxBytes window" {
            $path = Join-Path $TestDrive "head-only.jsonl"
            # The resolvable candidate is the very FIRST line; everything after it (padding,
            # well past -MaxBytes bytes of it) carries no path at all - a small tail read must
            # never see this line.
            $lines = @( (New-PathLine $script:RepoDir) )
            New-SizedTranscript -Path $path -Lines $lines -MinBytes 4096 | Out-Null

            $result = Resolve-RepoRootFromTranscript -TranscriptPath $path -MaxBytes 1kb -ScanBudget ([TimeSpan]::FromSeconds(5))
            $result | Should -BeNullOrEmpty
        }

        It "drops a possibly-truncated first fragment when the seek point lands mid-line (Get-TranscriptTailLines)" {
            # Two lines: line1 is long padding (no candidate at all), line2 is a short, complete
            # candidate line. -MaxBytes chosen to land the seek point INSIDE line1's own bytes -
            # short enough to leave line2 whole and reachable, long enough to also pull in part
            # of line1 - is exactly the `$toRead -lt $length` branch this function's own header
            # says is the untested production path. If the truncated line1
            # fragment were NOT dropped, the first returned array element would be that partial
            # fragment (missing its opening `{"type":...`) instead of starting clean at line2.
            $path = Join-Path $TestDrive "truncated-boundary.jsonl"
            $line1 = (New-PaddingLine 0) + (New-PaddingLine 1)
            $line2 = New-PathLine $script:RepoDir
            $full = $line1 + "`n" + $line2
            Set-Content -LiteralPath $path -Value $full -Encoding UTF8 -NoNewline
            $totalBytes = (Get-Item -LiteralPath $path).Length
            $line2Bytes = [System.Text.Encoding]::UTF8.GetByteCount($line2)
            $line1Bytes = $totalBytes - $line2Bytes - 1 # -1 for the "`n" separator
            $maxBytes = $line2Bytes + [Math]::Floor($line1Bytes / 2)
            $maxBytes | Should -BeGreaterThan $line2Bytes
            $maxBytes | Should -BeLessThan $totalBytes

            $lines = @(Get-TranscriptTailLines -Path $path -MaxBytes $maxBytes)

            $lines.Count | Should -Be 1
            $lines[0] | Should -Be $line2
        }

        It 'does not drop anything when the whole file already fits inside -MaxBytes ($toRead -eq $length, unchanged fast path)' {
            $path = Join-Path $TestDrive "no-truncation.jsonl"
            $line1 = New-PathLine $script:NonRepoDir
            $line2 = New-PathLine $script:RepoDir
            $full = $line1 + "`n" + $line2
            Set-Content -LiteralPath $path -Value $full -Encoding UTF8 -NoNewline
            $totalBytes = (Get-Item -LiteralPath $path).Length

            $lines = @(Get-TranscriptTailLines -Path $path -MaxBytes ($totalBytes + 1024))

            $lines.Count | Should -Be 2
            $lines[0] | Should -Be $line1
            $lines[1] | Should -Be $line2
        }
    }

    Context "AC-2: -ScanBudget close to zero bounds the scan instead of hanging or resolving" {

        It "returns null without scanning when the budget is already exhausted, and returns promptly" {
            $path = Join-Path $TestDrive "budget-zero.jsonl"
            # A resolvable candidate on the very last line - if the budget were not honored,
            # this would resolve; the assertion below proves it did not get the chance to.
            New-SizedTranscript -Path $path -Lines @((New-PathLine $script:RepoDir)) -MinBytes 4096 | Out-Null

            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $result = Resolve-RepoRootFromTranscript -TranscriptPath $path -MaxBytes 8mb -ScanBudget ([TimeSpan]::Zero)
            $sw.Stop()

            $result | Should -BeNullOrEmpty
            # Generous relative to the 2.5s production default and the 5s budgets used
            # elsewhere in this file - this proves "did not run the scan", not "is merely fast".
            $sw.Elapsed.TotalSeconds | Should -BeLessThan 5
        }
    }
}
