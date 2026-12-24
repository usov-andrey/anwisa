# Scripts/tests/canon-gates.tests.ps1's runtime probe It ("the gate is caught red-handed at
# runtime", the B4 `It`) isolates its end-to-end verify.ps1 probe in a LINKED, DETACHED git
# worktree under `%TEMP%\canon-probe-<12-hex>` (see that file's own header and the B4 `It`
# itself). Its `finally` block removes the worktree and the two `.out.log`/`.err.log` files
# sitting next to it (the *hang* half of this is already handled: a `WaitForExit(180000)` kills a
# genuinely stuck nested run itself, inside the `try`, so `finally` still runs). What that left
# open: force-killing the *hosting* Pester/pwsh process itself skips that `finally` block
# entirely - the worktree, its two log files, and (if the nested run was still going) an
# orphaned process tree are left behind, permanently, until someone notices by hand.
#
# The old worktree sweep did not - and, by its own proven safety property, could
# not - catch this: it treated every DETACHED worktree as untouchable on purpose (a
# `--detach` worktree with no branch is, by design, indistinguishable from a live reviewer's or
# worker's own in-progress checkout, which the SHA/merged-PR reasoning that sweep relied on has
# no way to confirm anything against). Loosening that rule to sweep detached worktrees in general
# would reintroduce exactly that hazard: removing a live checkout. This sweep is deliberately
# kept separate, and deliberately narrower still than "any detached worktree": it
# only ever acts on a worktree whose path is a DIRECT child of the given temp directory AND whose
# leaf name matches the exact `canon-probe-<12-hex>` shape the B4 `It` itself generates
# (`"canon-probe-" + [guid]::NewGuid().ToString('N').Substring(0, 12)`, canon-gates.tests.ps1:643)
# - the same "safe because of what the name specifically promises, not because it's merely
# detached and clean" reasoning the old worktree sweep used for its own narrow scope.
#
# Age, not "any canon-probe-* found", is what makes removal safe: a probe that is still genuinely
# in flight (the nested verify.ps1 hasn't hit its own 180s WaitForExit ceiling yet, or the outer
# It hasn't reached its `finally` yet) has a worktree that looks IDENTICAL, on disk, to an
# orphaned one - the only distinguishing signal available to a process with no memory of who
# created it is how long ago the worktree directory itself was created. -MaxAgeSeconds (default
# 300s = the B4 probe's own 180s nested-run ceiling plus slack for setup/copy/git-add-N before
# that ceiling starts and cleanup after it ends) is deliberately well above the 180s the probe
# itself is bounded to, so a live run is never swept out from under itself.
#
# -TempPath is compared against literally, with no resolution against the CALLING process's own
# environment beyond its own default ([System.IO.Path]::GetTempPath()) - a caller that runs this
# under a different effective %TEMP% (a different user context, a redirected TEMP/TMP) must pass
# -TempPath explicitly; this function never re-derives it a second way (review finding N3).
#
# Filesystem-only orphans: a worktree whose `git worktree remove --force` fails for real (a live file handle
# from a still-running nested probe holds it open, exit 255) can still get DEREGISTERED by git
# itself despite the failed removal - confirmed separately (`git worktree list --porcelain` on a
# LATER call, after the failed attempt, no longer names the path at all; `.git/worktrees` is
# empty). From that point on `Get-CanonProbeWorktreeRecords` never returns a record for that
# directory again - not on this sweep's next tick, not on any later one - even though the
# directory and both of its log files are still sitting on disk under $TempPath. Tick 1 reports
# `errors=1` with a real diagnostic; tick 2 reports `errors=0`/exit 0, because as
# far as git is concerned there is nothing left to see - and neither this sweep nor
# the old worktree sweep (which only ever acted on git-tracked entries, by design) could reach
# the leftover through git alone. See
# `Get-CanonProbeFilesystemOnlyOrphans`'s own header below for the fix.
#
# Diagnostics never go to the output stream: every earlier revision of this function used
# `Write-Output` for its own per-record diagnostic lines (SKIPPED-YOUNG/REMOVED/ERROR). Inside a
# PowerShell function, anything written to the success/output stream that nothing downstream
# captures becomes PART OF THE FUNCTION'S OWN RETURN VALUE - so `$result =
# Invoke-CanonProbeSweep ...` did not receive the trailing `[pscustomobject]` alone, it received
# an `Object[]` mixing every diagnostic string in with it. `$result.SweptWorktrees` still
# resolved by accident, through PowerShell's array member-enumeration fallback, which is exactly
# why this went unnoticed until the reviewer measured the real return type - and why, on the
# actual failure path this function exists to handle (a still-running nested verify.ps1 holding
# file handles inside the worktree, so `git worktree remove --force` itself fails), the
# structured `Errors` entry that DOES carry the real reason was never visible to a caller that
# only reads `.Errors.Count`, because the one line that WOULD have shown it (`Write-Output "ERROR
# ..."`) was itself buried inside the same polluted array. Fixed by moving every per-record
# diagnostic line to `Write-Host` - a live console message, not a stream a caller's assignment can
# capture - so the function's return value is ALWAYS exactly the one `[pscustomobject]` below,
# regardless of whether anything was swept, skipped, or errored. `scripts/canon-probe-sweep.ps1`
# (the entry point) also now prints each `Errors` entry itself, from the structured array, rather
# than relying on this function's own console output to have already shown it.

# Git lists physical paths, while macOS temp paths can start with the /var symlink.
# Resolve existing parent links before comparing paths, including a missing leaf left by a
# failed cleanup. Otherwise a registered branch worktree can be mistaken for an orphan.
function Resolve-CanonProbePhysicalPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    $resolved = [System.IO.Path]::GetPathRoot($full)
    $parts = $full.Substring($resolved.Length).Split(
        [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar),
        [System.StringSplitOptions]::RemoveEmptyEntries)
    foreach ($part in $parts) {
        $resolved = Join-Path $resolved $part
        if (Test-Path -LiteralPath $resolved) {
            $item = Get-Item -LiteralPath $resolved -Force
            if ($item.LinkTarget) { $resolved = $item.ResolveLinkTarget($true).FullName }
        }
    }
    return $resolved
}

function Get-CanonProbeWorktreeRecords {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    Push-Location $RepoRoot
    try {
        $lines = & git worktree list --porcelain 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git worktree list failed: $($lines -join "`n")" }
    }
    finally { Pop-Location }

    $records = @()
    $cur = $null
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            if ($cur) { $records += [pscustomobject]$cur }
            $cur = $null
            continue
        }
        if (-not $cur) { $cur = @{ Path = $null; Branch = $null; Detached = $false; Bare = $false; GitTracked = $true } }
        if ($line -match '^worktree (.+)$') { $cur.Path = $Matches[1] }
        elseif ($line -match '^branch refs/heads/(.+)$') { $cur.Branch = $Matches[1] }
        elseif ($line -eq "detached") { $cur.Detached = $true }
        elseif ($line -eq "bare") { $cur.Bare = $true }
    }
    if ($cur) { $records += [pscustomobject]$cur }
    return $records
}

# True only for a worktree that is BOTH detached AND a direct child of $TempPath whose leaf name
# matches the exact shape the B4 `It` generates. Deliberately conservative on every axis: a
# worktree with a branch (however it got one), one nested more than one level under $TempPath, or
# one whose name merely starts with "canon-probe" without the trailing 12 hex characters, is never
# matched - each of those is a shape the real probe never produces, so matching it anyway would be
# widening this sweep past the one narrow case it exists for.
function Test-CanonProbeWorktreePath {
    param(
        [Parameter(Mandatory = $true)][pscustomobject]$Record,
        [Parameter(Mandatory = $true)][string]$TempPath
    )
    if (-not $Record.Detached) { return $false }
    if (-not $Record.Path) { return $false }

    $normalizedTemp = ($TempPath.TrimEnd('\', '/'))
    $leaf = Split-Path -Path $Record.Path -Leaf
    $parent = Split-Path -Path $Record.Path -Parent
    if (-not $parent) { return $false }
    $normalizedParent = ($parent.TrimEnd('\', '/'))

    if ($normalizedParent -ine $normalizedTemp) { return $false }
    return [bool]($leaf -match '^canon-probe-[0-9a-f]{12}$')
}

# The filesystem-level fallback for a `canon-probe-*` directory git itself has
# already forgotten about (see the header note above `Get-CanonProbeWorktreeRecords` for how that
# happens). Compares the directory names actually on disk, as DIRECT children of $TempPath
# matching the exact canon-probe-<12-hex> shape - same regex `Test-CanonProbeWorktreePath` already
# enforces, deliberately kept in sync rather than reimplemented - against $KnownPaths (every path
# git's own `worktree list` still returns). Anything on disk that git does NOT list is a
# filesystem-only orphan: returned here so the caller can sweep it too, same age bound and same
# best-effort-per-record handling as a git-tracked one, just with no `git worktree remove` step
# (there is nothing left in git's registry to remove).
#
# Deliberately as narrow as `Test-CanonProbeWorktreePath`: only a DIRECT child of $TempPath whose
# leaf name matches the exact shape the B4 probe (canon-gates.tests.ps1) generates is ever a
# candidate - the same "safe because of what the name specifically promises" reasoning, not "any
# leftover directory that looks abandoned".
function Get-CanonProbeFilesystemOnlyOrphans {
    param(
        [Parameter(Mandatory = $true)][string]$TempPath,
        [string[]]$KnownPaths = @()
    )
    if (-not (Test-Path -LiteralPath $TempPath)) { return @() }

    $normalizedKnown = @(
        $KnownPaths | Where-Object { $_ } | ForEach-Object { ($_ -replace '/', '\').TrimEnd('\', '/') }
    )

    $orphans = @()
    Get-ChildItem -LiteralPath $TempPath -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^canon-probe-[0-9a-f]{12}$' } |
        ForEach-Object {
            $normalized = ($_.FullName -replace '/', '\').TrimEnd('\', '/')
            if ($normalizedKnown -notcontains $normalized) { $orphans += $_.FullName }
        }
    return $orphans
}

# Sweeps orphaned `canon-probe-*` worktrees. Returns EXACTLY ONE [pscustomobject]
# with the counts the caller prints - never swallowed silently, same "always observable" posture
# as scripts/lib/scratch-sweep.ps1's Invoke-ScratchOrphanSweep. Best-effort per record: one bad
# entry (a race, a permission error, a path already gone) is logged into $Errors and skipped,
# never aborting the whole pass - same reasoning as the old worktree sweep's per-worktree
# try/catch. Per-record diagnostics go to `Write-Host`, never `Write-Output` (see the header's
# B1 note above) - the return value is never anything but this one object, so `$result =
# Invoke-CanonProbeSweep ...` always yields a real [pscustomobject], never an array a caller's
# `.Property` access happens to resolve by accident.
function Invoke-CanonProbeSweep {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$TempPath = ([System.IO.Path]::GetTempPath()),
        [int]$MaxAgeSeconds = 300
    )

    # @(...) here is load-bearing, not decorative: `return $records` from
    # Get-CanonProbeWorktreeRecords collapses to a bare scalar, not a 1-element array, whenever
    # exactly one worktree record exists (PowerShell's own pipeline-capture unwrapping) - and
    # `$records += ...` below throws ("does not contain a method named 'op_Addition'") the moment
    # $records is a scalar PSCustomObject instead of an array. Every fixture repo has at least its
    # own non-detached main worktree, so a fixture with no OTHER worktree added yet hits this
    # exact shape (found by Case 10/11 below during this issue's own fix).
    $TempPath = Resolve-CanonProbePhysicalPath -Path $TempPath
    $records = @(Get-CanonProbeWorktreeRecords -RepoRoot $RepoRoot)

    # Fold in any canon-probe-* directory git no longer lists at all (see
    # Get-CanonProbeFilesystemOnlyOrphans's own header) so this pass can still reach it, instead
    # of only ever seeing what `git worktree list` still remembers.
    $knownPaths = @($records | Where-Object { $_.Path } | ForEach-Object { $_.Path })
    $fsOnlyOrphans = @(Get-CanonProbeFilesystemOnlyOrphans -TempPath $TempPath -KnownPaths $knownPaths)
    foreach ($orphanPath in $fsOnlyOrphans) {
        $records += [pscustomobject]@{
            Path = $orphanPath; Branch = $null; Detached = $true; Bare = $false; GitTracked = $false
        }
    }

    $nowUtc = (Get-Date).ToUniversalTime()
    $cutoffUtc = $nowUtc.AddSeconds(-$MaxAgeSeconds)

    $sweptWorktrees = 0
    $sweptLogs = 0
    $skippedYoung = 0
    $errors = @()

    foreach ($rec in $records) {
        if ($rec.Bare) { continue }
        if (-not (Test-CanonProbeWorktreePath -Record $rec -TempPath $TempPath)) { continue }

        try {
            $onDisk = Test-Path -LiteralPath $rec.Path
            if ($onDisk) {
                $createdUtc = (Get-Item -LiteralPath $rec.Path).CreationTimeUtc
                if ($createdUtc -gt $cutoffUtc) {
                    $skippedYoung++
                    Write-Host "SKIPPED-YOUNG $($rec.Path) - created $([math]::Round(($nowUtc - $createdUtc).TotalSeconds))s ago, under the $MaxAgeSeconds s bound; may still be a live probe."
                    continue
                }
            }
            # A worktree git still tracks but whose directory is already gone from disk (removed
            # by hand, or lost some other way) has no CreationTime to check against - age cannot
            # protect a live run that no longer has a directory anyway, so it falls straight
            # through to removal below (same as the old worktree sweep treating "already gone" as
            # "nothing left to protect").

            if ($rec.GitTracked) {
                Push-Location $RepoRoot
                try {
                    $ErrorActionPreference = "Continue"
                    $out = & git worktree remove --force $rec.Path 2>&1
                    $code = $LASTEXITCODE
                    $ErrorActionPreference = "Stop"
                }
                finally { Pop-Location }

                if ($code -ne 0 -and $onDisk) {
                    throw "git worktree remove --force failed for '$($rec.Path)': $($out -join "`n")"
                }

                if ($onDisk -and (Test-Path -LiteralPath $rec.Path)) {
                    Remove-Item -LiteralPath $rec.Path -Recurse -Force -ErrorAction SilentlyContinue
                }

                Push-Location $RepoRoot
                try { & git worktree prune 2>&1 | Out-Null } finally { Pop-Location }
            }
            else {
                # A filesystem-only orphan - git already has no registration for this
                # path (see Get-CanonProbeFilesystemOnlyOrphans's header), so there is nothing for
                # `git worktree remove` to act on. Go straight for the directory. Kept as a real
                # failure (not swallowed) for the same reason the sweep reports a real
                # `git worktree remove` failure: a still-live handle here means this is NOT
                # actually orphaned yet, and must be left in place and reported, not force-deleted
                # out from under whatever still holds it open.
                try {
                    Remove-Item -LiteralPath $rec.Path -Recurse -Force -ErrorAction Stop
                }
                catch {
                    throw "Remove-Item failed for '$($rec.Path)' (filesystem-only orphan, no longer git-tracked): $($_.Exception.Message)"
                }
            }

            $sweptWorktrees++
            Write-Host "REMOVED $($rec.Path) (canon-probe worktree, older than ${MaxAgeSeconds}s)"

            # N4 (review round 1): count a log as swept only once it is CONFIRMED gone -
            # `-ErrorAction SilentlyContinue` on the delete swallows a failure (e.g. the file is
            # still open elsewhere), and incrementing unconditionally beforehand would report a
            # log as removed when it was not.
            foreach ($suffix in @(".out.log", ".err.log")) {
                $logPath = "$($rec.Path)$suffix"
                if (Test-Path -LiteralPath $logPath) {
                    Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
                    if (-not (Test-Path -LiteralPath $logPath)) { $sweptLogs++ }
                }
            }
        }
        catch {
            $errors += "$($rec.Path): $($_.Exception.Message)"
            Write-Host "ERROR $($rec.Path): $($_.Exception.Message)"
        }
    }

    [pscustomobject]@{
        SweptWorktrees = $sweptWorktrees
        SweptLogs      = $sweptLogs
        SkippedYoung   = $skippedYoung
        Errors         = $errors
    }
}
