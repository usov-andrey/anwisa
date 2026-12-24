# Shared `gh` CLI layer: resolving the `gh` executable, resolving the owner/repo slug (both
# the simple single-hop form and the local-clone-hop-following form), and invoking `gh` itself
# with a single, safe-under-Stop return contract.
#
# Why this file exists. `Resolve-GhExe` was defined in 26 files under scripts/,
# `Invoke-Gh` in 21, `Resolve-Repo` in 17, `Resolve-RepoSlug` in 8, `Get-OriginUrl` in 6 - and
# the copies had already drifted: two `Resolve-GhExe` signature shapes (a `$GhPath` parameter
# vs. a closure over an outer script-scope variable), four different error texts, and three
# incompatible `Invoke-Gh` return contracts (bare `{ExitCode, Output}` with no
# `$ErrorActionPreference` handling - which lets a `gh` stderr banner on an otherwise
# successful call throw a TERMINATING exception under a caller's file-level `Stop` before
# `$code`/`$out` are ever read; the same shape with `Continue` added;
# and `{ExitCode, Output, StdErr}` with `Continue` plus a stdout/stderr split by
# `ErrorRecord` type). Same precedent, same rule as `Set-GhOutputEncoding` and
# `Resolve-Pwsh` moving into scripts/lib/proc.ps1: "moves, not
# copies" - a shared definition here, dot-sourced, not a 27th copy.
#
# Which shape won and why: the `{ExitCode, Output, StdErr}` / `Continue` contract
# (`scripts/roadmap-link-check.ps1`'s `Invoke-Gh`) is the only one of the three
# that is provably safe under a caller's `$ErrorActionPreference = "Stop"` AND keeps a stderr
# banner out of an `Output` a caller parses as JSON. The other two either throw on a clean
# stderr banner (closed by construction here - AC-1) or fold the banner
# into `Output`. `Resolve-GhExe`'s `Test-Path`-validating form (from
# the old worktree and branch cleanup scripts) won over the five files that returned an
# explicit `-GhPath` unchecked, since failing fast on a bad explicit path is strictly safer and
# was already live behavior for two callers, not a new behavior invented for this move.
# `Invoke-Gh` takes `$GhExe` as an explicit parameter (`required-checks-sync-check.ps1`'s own (Historical: tag anwisa-2.x-final.)
# shape), not a `$script:GhExe` closure: a shared library function cannot rely on a variable
# name a caller happens to have used, and this is likewise already a live shape in this
# codebase, not a novel one.
#
# Dot-sourced: . "$PSScriptRoot/lib/gh.ps1"

# Finds the `gh` executable. An explicit `-GhPath` is validated (the
# old worktree and branch cleanup scripts' behavior, adopted as canonical: an
# explicit path that does not exist is a caller mistake worth failing fast on, not a value to
# pass through unchecked). With no `-GhPath`, falls back to a PATH lookup restricted to
# `-CommandType Application` (so a PowerShell function or alias named `gh` is never picked up
# in place of the real binary).
function Resolve-GhExe {
    param([string]$GhPath)

    if ($GhPath) {
        if (-not (Test-Path -LiteralPath $GhPath)) { throw "'gh' executable not found at '$GhPath'." }
        return (Get-Item -LiteralPath $GhPath).FullName
    }
    $cmd = Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "'gh' was not found on PATH. Install the GitHub CLI - winget install --id GitHub.cli (Windows) or brew install gh (macOS) - without it this script cannot talk to GitHub (skill dev-process 1.4: missing tool is a failure, not a skip)."
}

# `git remote get-url origin`, run from an arbitrary directory (not necessarily the caller's
# own `$PWD`) via a push/pop rather than `git -C`, matching every existing copy.
function Get-OriginUrl {
    param([Parameter(Mandatory = $true)][string]$Dir)

    Push-Location $Dir
    try { return & git remote get-url origin 2>$null }
    finally { Pop-Location }
}

# Parses "owner/repo" out of a github.com remote URL, https or ssh form. Returns $null
# (never throws) on a non-github.com URL - callers decide what a miss means for them.
function Get-GithubSlugFromUrl {
    param([string]$Url)

    if ($Url -match 'github\.com[:/]+([^/]+)/([^/.]+?)(\.git)?/?$') {
        return "$($Matches[1])/$($Matches[2])"
    }
    return $null
}

# Single-hop owner/repo resolution: an explicit `-Repo` wins outright; otherwise
# `origin`'s URL in `-StartDir` must itself be a github.com URL. This is the majority shape
# (pr-size-check.ps1, roadmap-link-check.ps1, and others) - no local-clone
# hop-following. Use `Resolve-RepoSlug` below for the hop-following variant.
function Resolve-Repo {
    param([string]$Repo, [Parameter(Mandatory = $true)][string]$StartDir)

    if ($Repo) { return $Repo }
    $url = Get-OriginUrl -Dir $StartDir
    if (-not $url) { throw "Could not resolve owner/repo: -Repo was not given and 'git remote get-url origin' returned nothing." }
    $slug = Get-GithubSlugFromUrl $url
    if ($slug) { return $slug }
    throw "Could not parse owner/repo out of origin URL: $url"
}

# Owner/repo resolution that follows a chain of LOCAL git-clone hops before giving up - the
# shape `defect-triage-check.ps1`/`blocked-triage-check.ps1`/`next-tasks.ps1` and five others (Historical: tag anwisa-2.x-final.)
# use for `.githooks/pre-push`'s temp-clone scenario, where `origin`'s URL is itself a local
# path pointing at another git checkout rather than a github.com URL directly. Follows up to
# 5 hops; each hop's origin URL is tried as a github.com URL first, then as a further local
# clone to descend into.
function Resolve-RepoSlug {
    param([string]$Repo, [Parameter(Mandatory = $true)][string]$StartDir)

    if ($Repo) { return $Repo }

    $maxHops = 5
    $dir = $StartDir
    for ($hop = 0; $hop -lt $maxHops; $hop++) {
        $url = Get-OriginUrl -Dir $dir
        if (-not $url) { throw "could not resolve owner/repo: 'git remote get-url origin' in '$dir' returned nothing" }

        $slug = Get-GithubSlugFromUrl $url
        if ($slug) { return $slug }

        $candidate = $url.Trim()
        $resolvedCandidate = try { (Resolve-Path -LiteralPath $candidate -ErrorAction Stop).ProviderPath } catch { $candidate }
        if ((Test-Path -LiteralPath $resolvedCandidate -PathType Container) -and (Test-Path -LiteralPath (Join-Path $resolvedCandidate ".git"))) {
            $dir = $resolvedCandidate
            continue
        }

        throw "origin URL '$url' (resolved from '$dir') is neither a github.com URL nor a local git checkout - cannot resolve owner/repo"
    }
    throw "could not resolve a github.com URL for owner/repo after following $maxHops local-clone hop(s) starting from '$StartDir'"
}

# A script that reads or mutates a SPECIFIC repository's state must never
# have a default target that resolves to its own on-disk location (Split-Path -Parent
# $PSScriptRoot, or any other silent guess including the caller's own $PWD - the actual
# incident this issue reports was a caller whose $PWD happened to already BE anwisa's own
# checkout). A missing -Repo/-RepoRoot/-StartDir is a caller error: throw with a clear message,
# never fall back.
# Call this BEFORE Resolve-Repo/Resolve-RepoSlug in every such script - those two functions
# only validate `-Repo`; the target-root argument they take as `-StartDir` is untouched by
# them and needs this separate check.
function Confirm-TargetRootProvided {
    param(
        [string]$RepoRoot,
        [string]$ParamName = 'RepoRoot',
        [string]$Context = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) { return }
    $suffix = if ($Context) { " ($Context)" } else { '' }
    throw "target repository root is required$suffix; pass -$ParamName explicitly - it never defaults to this script's own checkout or the caller's ambient `$PWD."
}

# Runs `gh`, returning `{ExitCode, Output, StdErr}` - never throwing on `gh` itself failing
# (a non-zero exit code is reported, not raised). Throws only on a genuine launch failure:
# a terminating error from `&` (caught explicitly) or a launch that leaves no exit code behind
# at all (`$LASTEXITCODE` is reset to `$null` before the call so a stale exit
# code from an EARLIER, unrelated `gh` call can never be misread as this call's result).
#
# `$ErrorActionPreference = "Continue"` is scoped to this function only (no `$script:`), so it
# shadows a caller's file-level `Stop` for exactly this call and nothing else: a
# captured native stderr line becomes a terminating exception the instant PowerShell wraps it
# via `2>&1` under `Stop`, before `$code`/`$out` are ever assigned - even on an exit-0 run
# (e.g. gh's own "a new release of gh is available" banner). Splitting `$out` by
# `ErrorRecord`-vs-plain-`[string]` keeps that stderr banner out of `Output`
# (which a caller may parse as JSON) while still preserving it, separately, on `StdErr`.
#
# Two opt-in, environment-driven hooks, both inert when their variable is unset
# (every interactive caller and every test that does not set them sees the old behavior):
#   - ANWISA_GH_PREFETCH: path of a JSON object {key -> stdout} written by the factory loop
#     from ONE batched GraphQL query per pass (scripts/lib/gh-pr-batch.ps1). A read whose exact
#     argument list is a key is answered from the file, with no network call.
#   - ANWISA_GH_CALL_LOG: path of a JSONL file; every call (live or answered from the prefetch
#     file) appends one line - kind (graphql/rest/meta/cache), step (ANWISA_GH_STEP), agent
#     (ANWISA_GH_AGENT), exit code, and whether GitHub refused it with a rate limit.
function Invoke-Gh {
    param([Parameter(Mandatory = $true)][string]$GhExe, [string[]]$GhArgs)

    $cached = Get-GhPrefetchedOutput -GhArgs $GhArgs
    if ($null -ne $cached) {
        Write-GhCallLog -GhArgs $GhArgs -ExitCode 0 -Cached
        return [pscustomobject]@{ ExitCode = 0; Output = $cached; StdErr = '' }
    }

    $result = Invoke-GhLive -GhExe $GhExe -GhArgs $GhArgs
    Write-GhCallLog -GhArgs $GhArgs -ExitCode $result.ExitCode -ErrorText $(if ($result.ExitCode -ne 0) { "$($result.StdErr)`n$($result.Output)" } else { '' })
    return $result
}

# Pure. The endpoint of a `gh api ...` argument list: the first positional argument, skipping
# every option together with its value (`-X PATCH repos/...`: PATCH is not the path).
function Get-GhApiPath {
    param([string[]]$GhArgs)
    $a = @($GhArgs | ForEach-Object { [string]$_ })
    $i = 1
    while ($i -lt $a.Count) {
        if ($a[$i] -in @('-X', '--method', '-H', '--header', '--jq', '-q', '--template', '-t', '--cache', '--hostname', '--input', '-p', '--preview', '-f', '-F', '--field', '--raw-field')) { $i += 2; continue }
        if ($a[$i] -match '^-') { $i++; continue }
        return $a[$i]
    }
    return $null
}

# Pure. What a `gh` call costs: 'graphql' for `gh api graphql` and the porcelain
# commands gh implements over GraphQL (pr/issue/repo/project/search/label list...), 'rest' for
# `gh api <path>` and the REST-backed porcelain (run/workflow/release/label create...), 'meta'
# for `gh api rate_limit` (GitHub does not count it) and local-only commands (auth/version).
function Get-GhCallKind {
    param([string[]]$GhArgs)
    $a = @($GhArgs | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    if ($a.Count -eq 0) { return 'meta' }
    $top = $a[0]
    if ($top -eq 'api') {
        $path = Get-GhApiPath -GhArgs $a
        if ($path -eq 'graphql') { return 'graphql' }
        if ($path -match '^/?rate_limit') { return 'meta' }
        return 'rest'
    }
    if ($top -in @('auth', 'version', '--version', 'config', 'alias', 'completion', 'help', 'extension')) { return 'meta' }
    if ($top -in @('run', 'workflow', 'release', 'cache', 'secret', 'variable', 'gist', 'ssh-key', 'gpg-key', 'ruleset', 'attestation')) { return 'rest' }
    if ($top -eq 'label') { return $(if ($a.Count -gt 1 -and $a[1] -eq 'list') { 'graphql' } else { 'rest' }) }
    return 'graphql'
}

# Pure. True when a failed call's text is GitHub refusing on a rate limit - the primary
# ("API rate limit exceeded"), the GraphQL one ("graphql_rate_limit", "RATE_LIMIT") or the
# secondary one ("secondary rate limit", "abuse detection").
function Test-GhRateLimitText {
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return ($Text -match '(?i)(secondary rate limit|graphql_rate_limit|\bRATE_LIMITED?\b|API rate limit (already )?exceeded|abuse detection|retry-after)')
}

# Pure. Seconds from a `Retry-After: N` header (or `retry-after N` text) in $Text, else $null.
function Get-GhRetryAfterSeconds {
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    if ($Text -match '(?im)^\s*retry-after\s*[:=]?\s*(\d+)\s*$') { return [int]$Matches[1] }
    if ($Text -match '(?i)retry-after\W{0,3}(\d+)') { return [int]$Matches[1] }
    return $null
}

# The loop-log description of a call: the command without its values (a body or a query text
# never lands in the log).
function Get-GhCallLabel {
    param([string[]]$GhArgs)
    $a = @($GhArgs | ForEach-Object { [string]$_ })
    if ($a.Count -eq 0) { return '' }
    if ($a[0] -eq 'api') {
        $path = Get-GhApiPath -GhArgs $a
        return ("api " + (([string]$path) -replace '\?.*$', '') -replace '/\d+(/|$)', '/N$1').Trim()
    }
    return (@($a | Select-Object -First 2) -join ' ')
}

# The prefetch key of one argument list: the exact arguments, unit-separated.
function Get-GhPrefetchKey {
    param([string[]]$GhArgs)
    return (@($GhArgs | ForEach-Object { [string]$_ }) -join [char]0x1f)
}

# Stdout for $GhArgs from the ANWISA_GH_PREFETCH file, or $null (no file, unreadable, or no
# such key). Read once per process and kept.
function Get-GhPrefetchedOutput {
    param([string[]]$GhArgs)
    $path = $env:ANWISA_GH_PREFETCH
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    if ($script:GhPrefetchPath -ne $path) {
        $script:GhPrefetchPath = $path
        $script:GhPrefetch = @{}
        try {
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                $script:GhPrefetch = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
                if ($null -eq $script:GhPrefetch) { $script:GhPrefetch = @{} }
            }
        } catch { $script:GhPrefetch = @{} }
    }
    $key = Get-GhPrefetchKey -GhArgs $GhArgs
    if ($script:GhPrefetch.ContainsKey($key)) { return [string]$script:GhPrefetch[$key] }
    return $null
}

# Appends one call record to ANWISA_GH_CALL_LOG. Never throws: accounting must not break a call.
function Write-GhCallLog {
    param([string[]]$GhArgs, [int]$ExitCode = 0, [string]$ErrorText = '', [switch]$Cached)
    $path = $env:ANWISA_GH_CALL_LOG
    if ([string]::IsNullOrWhiteSpace($path)) { return }
    try {
        $limited = ($ExitCode -ne 0) -and (Test-GhRateLimitText -Text $ErrorText)
        $rec = [ordered]@{
            t       = [datetime]::UtcNow.ToString('o')
            agent   = [string]$env:ANWISA_GH_AGENT
            step    = [string]$env:ANWISA_GH_STEP
            kind    = $(if ($Cached) { 'cache' } else { Get-GhCallKind -GhArgs $GhArgs })
            cmd     = Get-GhCallLabel -GhArgs $GhArgs
            exit    = $ExitCode
            limited = [bool]$limited
        }
        if ($limited) {
            $rec.retryAfter = Get-GhRetryAfterSeconds -Text $ErrorText
            $rec.error = (([string]$ErrorText).Trim() -split "`r?`n" | Where-Object { $_ } | Select-Object -First 1)
        }
        $dir = Split-Path -Parent $path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [IO.File]::AppendAllText($path, (($rec | ConvertTo-Json -Compress) + "`n"), [Text.UTF8Encoding]::new($false))
    } catch { }
}

# The records of a gh call log (JSONL), oldest first; unreadable lines are skipped.
function Read-GhCallLog {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($line in @(Get-Content -LiteralPath $Path -Encoding UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $out.Add(($line | ConvertFrom-Json)) } catch { }
    }
    return $out.ToArray()
}

# Pure. Calls by kind and rate-limited refusals of a call log (an agent run's `ghCalls`).
function Get-GhCallLogSummary {
    param([AllowEmptyCollection()][object[]]$Calls = @())
    $s = [ordered]@{ graphql = 0; rest = 0; cache = 0; meta = 0; limited = 0 }
    foreach ($c in @($Calls | Where-Object { $_ })) {
        $k = [string]$c.kind
        if (-not $s.Contains($k) -or $k -eq 'limited') { $k = 'graphql' }
        $s[$k] = [int]$s[$k] + 1
        if ($c.limited) { $s.limited = [int]$s.limited + 1 }
    }
    return $s
}

# The `gh` process itself - the body Invoke-Gh had before rate-limit handling, unchanged.
function Invoke-GhLive {
    param([Parameter(Mandatory = $true)][string]$GhExe, [string[]]$GhArgs)

    $ErrorActionPreference = "Continue"
    $global:LASTEXITCODE = $null
    # Gh writes UTF-8; a caller that never forced the console decode (the old launcher did not)
    # read a Cyrillic PR body as mojibake and failed the body gates on a correct body.
    if (Get-Command Set-GhOutputEncoding -ErrorAction SilentlyContinue) { Set-GhOutputEncoding }
    try {
        $out = & $GhExe @GhArgs 2>&1
    }
    catch {
        throw "Invoke-Gh: '$GhExe' raised a terminating error before returning an exit code: $($_.Exception.Message)"
    }
    $code = $LASTEXITCODE
    if ($null -eq $code) {
        throw "'$GhExe' produced no exit code - the launch itself likely failed (missing/invalid gh path), not 'gh' running and returning an error: $($out -join "`n")"
    }
    $stdoutLines = @($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })
    $stderrLines = @($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
    return [pscustomobject]@{
        ExitCode = $code
        Output   = ($stdoutLines -join "`n")
        StdErr   = ($stderrLines -join "`n")
    }
}

# The GitHub Actions REST `status` filter has no single value meaning "not completed".
# `?status=queued` alone misses every other non-terminal run status - most concretely
# `pending`, which a run carries briefly before its own job flips to `queued`/`in_progress`
# (`runner-idle-check.ps1`/`pipeline-health-check.ps1` both hit this live: a run that had sat (Historical: tag anwisa-2.x-final.)
# queued longest, run `33940513508`, reported `status=pending` at the run level even
# though its job was already `queued`, so it silently dropped out of both scripts' sample).
# Per GitHub's own documented `status` enum for "List workflow runs for a repository", these
# five values are every status a run can carry before reaching a terminal state; everything
# else in that enum (`completed`, `action_required`, `cancelled`, `failure`, `neutral`,
# `skipped`, `stale`, `success`, `timed_out`) is a completed run or one of its conclusions.
# The resolution: enumerate the non-completed
# statuses and query the API once per status - never one unfiltered request filtered
# client-side, which would silently drop the oldest (most interesting) run past the first
# page once the repository's total run count passes `-PerPage`.
$script:InFlightWorkflowRunStatuses = @('queued', 'in_progress', 'requested', 'waiting', 'pending')

# Every workflow run across this repository that has not yet reached a terminal state -
# the union of one `?status=<value>` API call per value in `$script:InFlightWorkflowRunStatuses`
# above, each call itself paginated (a `-PerPage`-sized single page is not
# enough once a single status alone carries more runs than that - the oldest, most-waited-on
# run must not fall off the end of an un-paginated call). De-duplicated by run id (the
# statuses are mutually exclusive at any instant, but a run observed mid-transition between
# two calls could in principle appear in both responses).
#
# Returns the raw `.workflow_runs[]` element shape (same fields as
# `gh api repos/{repo}/actions/runs?status=...` always returned) - callers project whichever
# fields they need, exactly as they did against the single-status call this replaces.
function Get-InFlightWorkflowRuns {
    param(
        [Parameter(Mandatory = $true)][string]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [int]$PerPage = 100
    )

    $byId = [ordered]@{}
    foreach ($status in $script:InFlightWorkflowRunStatuses) {
        $page = 1
        while ($true) {
            $result = Invoke-Gh -GhExe $GhExe -GhArgs @("api", "repos/$Repo/actions/runs?status=$status&per_page=$PerPage&page=$page")
            if ($result.ExitCode -ne 0) {
                $detail = if ($result.StdErr) { $result.StdErr } else { $result.Output }
                throw "gh api repos/$Repo/actions/runs?status=$status (page $page) failed: $detail"
            }
            $response = ($result.Output | Out-String) | ConvertFrom-Json
            # Same JSON-`null`-vs-empty-array guard every sibling call in this codebase applies
            # to a `gh api` collection field (`.runners`/`.labels`/`.jobs`/`blockedBy.nodes`).
            $runs = @(if ($response.workflow_runs) { $response.workflow_runs } else { @() })
            foreach ($run in $runs) {
                $byId[[string]$run.id] = $run
            }
            if ($runs.Count -lt $PerPage) { break }
            $page++
        }
    }
    return @($byId.Values)
}

# Parses a `gh api`/`gh ... --json` array response into a real array.
#
# The `ForEach-Object` before `@()` is the load-bearing part: Windows PowerShell 5.1's
# ConvertFrom-Json collapses a 2+ element JSON array into a single pipeline object, and a
# caller that then indexes or counts it silently sees one item. Callers here require pwsh 7,
# where that is fixed, but the shape is kept so a 5.1 host cannot reintroduce the bug.
#
# Moved here from scripts/self-approval-notice-check.ps1 and scripts/defect-fix-test-check.ps1 (Historical: tag anwisa-2.x-final.)
# (function-duplication-check flagged the byte-identical copy as new debt),
# and again from scripts/self-approval-notice-check.ps1, for a second consumer (Historical: tag anwisa-2.x-final.)
# that would otherwise have needed its own copy (since removed whole; the "moves, not
# copies" rule this file's own header states, enforced by
# scripts/function-duplication-check.ps1, is what this history illustrates).
function ConvertFrom-GhJsonArray {
    param([string]$Text)

    return @($Text | ConvertFrom-Json | ForEach-Object { $_ })
}

# The PR numbers a sweeping check should examine: the single `-PRNumber` a caller named, or
# the most recently merged `-Limit` PRs when it named none (the dispatcher-tick shape, and the
# one that catches a PR which has already merged).
#
# Moved here for the same reason as ConvertFrom-GhJsonArray above. `$GhExe` and
# `$Repo` are explicit parameters rather than the `$script:`-scoped variables the two original
# copies closed over: a shared definition that reaches into its caller's script scope would
# work only by coincidence of variable naming, which is how the copies in the original
# inventory drifted apart in the first place.
function Get-PRNumbersToCheck {
    param(
        [Parameter(Mandatory = $true)][string]$GhExe,
        [Parameter(Mandatory = $true)][string]$Repo,
        [int]$PRNumber = 0,
        [int]$Limit = 10
    )

    if ($PRNumber -gt 0) { return @($PRNumber) }
    $listResult = Invoke-Gh -GhExe $GhExe -GhArgs @("pr", "list", "--repo", $Repo, "--state", "merged", "--limit", "$Limit", "--json", "number")
    if ($listResult.ExitCode -ne 0) { throw "gh pr list failed: $($listResult.Output) $($listResult.StdErr)" }
    return @(ConvertFrom-GhJsonArray $listResult.Output | ForEach-Object { [int]$_.number })
}
