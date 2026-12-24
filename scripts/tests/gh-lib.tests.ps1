# Contract tests for scripts/lib/gh.ps1 - the shared definitions themselves,
# not any one caller's gate logic (those stay mocked, per every *.tests.ps1 under scripts/tests/
# that calls `Mock Invoke-Gh`). Modeled on scripts/tests/invoke-gh-launch-failure.tests.ps1's
# bootstrap (self-relaunch under pwsh 7, then the self-run Pester driver) - same reason: this
# file needs pwsh 7's own executable as a real, always-present stand-in for `gh` so the
# stderr-banner and stale-exit-code cases below are exercised against a REAL child process, not
# a mock.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - this test file needs pwsh 7 as a stand-in 'gh' child process and cannot prove anything about scripts/lib/gh.ps1 without it (skill dev-process 1.4)." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "scripts/lib/gh.ps1" {

    BeforeAll {
        $script:ScriptsRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $script:ScriptsRoot "lib/gh.ps1")
        # This session's own pwsh.exe - a real, always-present executable used as a stand-in
        # `gh` (same trick as invoke-gh-launch-failure.tests.ps1): it actually launches and can
        # be told to exit with any code, or write to stderr, without depending on network/auth
        # or a real `gh` install being present on the test runner.
        $script:RealPsExe = (Get-Process -Id $PID).Path
        $script:BadExePath = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-fake-gh-88-" + [guid]::NewGuid().ToString("N") + ".exe")
    }

    Context "Resolve-GhExe" {
        It "an explicit -GhPath that exists is returned as its FullName" {
            $resolved = Resolve-GhExe -GhPath $script:RealPsExe
            $resolved | Should -Be (Get-Item -LiteralPath $script:RealPsExe).FullName
        }

        It "an explicit -GhPath that does not exist throws, naming the path" {
            { Resolve-GhExe -GhPath $script:BadExePath } | Should -Throw "*$script:BadExePath*"
        }

        It "with no -GhPath, falls back to a PATH lookup restricted to an Application (not a function/alias)" {
            function gh { "this must never be returned - Resolve-GhExe must only resolve an Application" }
            try {
                $cmd = Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
                if (-not $cmd) {
                    Set-ItResult -Skipped -Because "no real 'gh' Application is on PATH on this runner"
                    return
                }
                $resolved = Resolve-GhExe
                $resolved | Should -Be $cmd.Source
            }
            finally {
                Remove-Item Function:\gh -ErrorAction SilentlyContinue
            }
        }

        It "no -GhPath and no 'gh' Application on PATH throws with install instructions" {
            $realPath = $env:PATH
            try {
                $env:PATH = ""
                { Resolve-GhExe } | Should -Throw "*Install the GitHub CLI*"
            }
            finally {
                $env:PATH = $realPath
            }
        }
    }

    Context "Get-GithubSlugFromUrl" {
        It "parses an https github.com URL" {
            Get-GithubSlugFromUrl "https://github.com/usov-andrey/anwisa.git" | Should -Be "usov-andrey/anwisa"
        }

        It "parses an ssh github.com URL" {
            Get-GithubSlugFromUrl "git@github.com:usov-andrey/anwisa.git" | Should -Be "usov-andrey/anwisa"
        }

        It "returns null (never throws) on a non-github.com URL" {
            Get-GithubSlugFromUrl "https://example.com/owner/repo.git" | Should -BeNullOrEmpty
        }
    }

    Context "Get-OriginUrl / Resolve-Repo / Resolve-RepoSlug, against a temporary repository with a made-up origin" {
        BeforeAll {
            # Not this checkout: its origin differs between a fork, a copy and the real repository.
            $script:OriginRepo = Join-Path $TestDrive "origin-repo"
            $script:OriginSubDir = Join-Path $script:OriginRepo "scripts"
            New-Item -ItemType Directory -Path $script:OriginSubDir -Force | Out-Null
            & git -C $script:OriginRepo init --quiet
            & git -C $script:OriginRepo remote add origin "https://github.com/made-up-owner/made-up-repo.git"
        }

        It "Get-OriginUrl reads the origin of the repository a directory belongs to" {
            Get-OriginUrl -Dir $script:OriginSubDir | Should -Be "https://github.com/made-up-owner/made-up-repo.git"
        }

        It "Resolve-Repo: an explicit -Repo wins outright, no git call needed" {
            Resolve-Repo -Repo "explicit/repo" -StartDir "C:\does\not\exist" | Should -Be "explicit/repo"
        }

        It "Resolve-Repo: with no -Repo, resolves the repository's owner/repo from origin" {
            Resolve-Repo -StartDir $script:OriginSubDir | Should -Be "made-up-owner/made-up-repo"
        }

        It "Resolve-RepoSlug: an explicit -Repo wins outright, no git call needed" {
            Resolve-RepoSlug -Repo "explicit/repo" -StartDir "C:\does\not\exist" | Should -Be "explicit/repo"
        }

        It "Resolve-RepoSlug: with no -Repo, resolves the repository's owner/repo directly (0 local-clone hops)" {
            Resolve-RepoSlug -StartDir $script:OriginSubDir | Should -Be "made-up-owner/made-up-repo"
        }

        It "Resolve-RepoSlug: follows a local-clone hop when origin points at another local checkout" {
            # Builds: outerRepo (a bare-bones git init, real github.com origin) <- innerRepo
            # (git init, origin = outerRepo's own local PATH, not a github.com URL). Resolving
            # from innerRepo must hop once, land on outerRepo, and read ITS origin.
            $tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-hop-88-" + [guid]::NewGuid().ToString("N"))
            $outerRepo = Join-Path $tmpRoot "outer"
            $innerRepo = Join-Path $tmpRoot "inner"
            New-Item -ItemType Directory -Path $outerRepo -Force | Out-Null
            New-Item -ItemType Directory -Path $innerRepo -Force | Out-Null
            try {
                Push-Location $outerRepo
                try {
                    & git init --quiet 2>&1 | Out-Null
                    & git remote add origin "https://github.com/usov-andrey/anwisa.git" 2>&1 | Out-Null
                }
                finally { Pop-Location }

                Push-Location $innerRepo
                try {
                    & git init --quiet 2>&1 | Out-Null
                    & git remote add origin $outerRepo 2>&1 | Out-Null
                }
                finally { Pop-Location }

                Resolve-RepoSlug -StartDir $innerRepo | Should -Be "usov-andrey/anwisa"
            }
            finally {
                Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        It "Resolve-RepoSlug: a dead end (no origin, not a local checkout either) throws" {
            $tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("rfg-deadend-88-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null
            try {
                Push-Location $tmpRoot
                try { & git init --quiet 2>&1 | Out-Null } finally { Pop-Location }
                { Resolve-RepoSlug -StartDir $tmpRoot } | Should -Throw
            }
            finally {
                Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Confirm-TargetRootProvided (fail-closed target resolution)" {
        It "an empty/omitted -RepoRoot throws a clear caller error, naming -RepoRoot" {
            { Confirm-TargetRootProvided -RepoRoot '' } | Should -Throw "*-RepoRoot*"
        }

        It "a whitespace-only -RepoRoot throws" {
            { Confirm-TargetRootProvided -RepoRoot '   ' } | Should -Throw "*-RepoRoot*"
        }

        It "a non-empty -RepoRoot does not throw and returns nothing actionable (a void guard)" {
            { Confirm-TargetRootProvided -RepoRoot 'C:\some\path' } | Should -Not -Throw
        }

        It "-ParamName customizes which flag the error names (e.g. -StartDir)" {
            { Confirm-TargetRootProvided -RepoRoot '' -ParamName 'StartDir' } | Should -Throw "*-StartDir*"
        }
    }

    Context "Invoke-Gh" {
        It "a call that runs and exits 0 reports ExitCode 0" {
            $r = Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "exit 0")
            $r.ExitCode | Should -Be 0
        }

        It "a SECOND call, to a path that cannot launch at all, does not silently reuse a prior successful exit code" {
            Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "exit 0") | Out-Null
            { Invoke-Gh -GhExe $script:BadExePath -GhArgs @("pr", "view", "1") } | Should -Throw
        }

        It "a launch that produces no exit code at all does not silently inherit a stale previous exit code" {
            Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "exit 0") | Out-Null
            # "Write-Output" names a cmdlet, not an external executable - `&` runs it in-process,
            # which never touches $LASTEXITCODE at all (same forced repro as
            # invoke-gh-launch-failure.tests.ps1).
            { Invoke-Gh -GhExe "Write-Output" -GhArgs @("probe") } | Should -Throw "*produced no exit code*"
        }

        It "a stderr banner on an otherwise-successful call does not throw, even under the caller's own EAP=Stop" {
            $previousEap = $ErrorActionPreference
            $ErrorActionPreference = "Stop"
            try {
                { Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "[Console]::Error.WriteLine('a new release of gh is available'); exit 0") } | Should -Not -Throw
            }
            finally {
                $ErrorActionPreference = $previousEap
            }
        }

        It "that same stderr banner lands on StdErr, not mixed into Output" {
            $r = Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "Write-Output 'the real payload'; [Console]::Error.WriteLine('a new release of gh is available'); exit 0")
            $r.ExitCode | Should -Be 0
            $r.Output | Should -Be "the real payload"
            $r.StdErr | Should -Match "a new release of gh is available"
        }

        It "a genuine gh failure (non-zero exit) is reported, not thrown" {
            $r = Invoke-Gh -GhExe $script:RealPsExe -GhArgs @("-NoProfile", "-Command", "[Console]::Error.WriteLine('gh: rate limit exceeded'); exit 1")
            $r.ExitCode | Should -Be 1
            $r.StdErr | Should -Match "rate limit exceeded"
        }
    }

    # `?status=queued` alone missed a run whose own `status` was `pending` (run
    # `33940513508`, queued 78+ minutes) - the fix queries the API once per
    # non-terminal status and merges the results. `Mock Invoke-Gh` here, not the real-process
    # shape the `Invoke-Gh` context above uses: these scenarios are about the merge/pagination
    # logic, not the child-process contract, same split every *.tests.ps1 under scripts/tests/
    # already makes (gate-level scripts mock `Invoke-Gh`; this file's own `Invoke-Gh` context
    # is the one place a real process is needed, to prove the contract against a real exit
    # code/stderr split).
    Context "Get-InFlightWorkflowRuns (Mock Invoke-Gh)" {

        function script:New-FakeRun([int]$Id, [string]$Status) {
            return [pscustomobject]@{ id = $Id; name = "run-$Id"; status = $Status; created_at = "2026-09-05T00:00:00Z" }
        }

        It "a run reporting 'pending' (not 'queued') is still returned - the exact miss above" {
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                $url = $GhArgs[1]
                if ($url -match 'status=pending') {
                    return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @((New-FakeRun 111 "pending")) } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @() } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
            }

            $runs = Get-InFlightWorkflowRuns -GhExe "gh" -Repo "example/repo"

            @($runs).Count | Should -Be 1
            $runs[0].id | Should -Be 111
            $runs[0].status | Should -Be "pending"
        }

        It "merges runs across multiple non-terminal statuses (queued + in_progress) into one array" {
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                $url = $GhArgs[1]
                if ($url -match 'status=queued') {
                    return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @((New-FakeRun 201 "queued")) } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
                }
                if ($url -match 'status=in_progress') {
                    return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @((New-FakeRun 202 "in_progress")) } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @() } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
            }

            $runs = @(Get-InFlightWorkflowRuns -GhExe "gh" -Repo "example/repo" | Sort-Object -Property id)

            $runs.Count | Should -Be 2
            $runs[0].id | Should -Be 201
            $runs[1].id | Should -Be 202
        }

        It "paginates a single status past the first page - a run does not fall off the end once a status alone exceeds -PerPage" {
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                $url = $GhArgs[1]
                if ($url -notmatch 'status=queued') {
                    return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @() } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
                }
                if ($url -match 'page=1(?!\d)') {
                    # A full page (PerPage=2 below) - the oldest run (id 301) is on page 2 and
                    # must not be dropped.
                    return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @((New-FakeRun 302 "queued"), (New-FakeRun 303 "queued")) } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @((New-FakeRun 301 "queued")) } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
            }

            $runs = @(Get-InFlightWorkflowRuns -GhExe "gh" -Repo "example/repo" -PerPage 2 | Sort-Object -Property id)

            $runs.Count | Should -Be 3
            $runs[0].id | Should -Be 301
        }

        It "de-duplicates by run id if the same run is somehow observed under two statuses" {
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                $url = $GhArgs[1]
                if ($url -match 'status=queued' -or $url -match 'status=pending') {
                    return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @((New-FakeRun 401 "transitioning")) } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @() } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
            }

            $runs = @(Get-InFlightWorkflowRuns -GhExe "gh" -Repo "example/repo")

            $runs.Count | Should -Be 1
        }

        It "a completed run is never returned - only the five non-terminal statuses are ever queried" {
            $seenStatuses = [System.Collections.Generic.HashSet[string]]::new()
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                $url = $GhArgs[1]
                if ($url -match 'status=([^&]+)') { [void]$seenStatuses.Add($Matches[1]) }
                return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @() } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
            }

            Get-InFlightWorkflowRuns -GhExe "gh" -Repo "example/repo" | Out-Null

            $seenStatuses | Should -Not -Contain "completed"
            ($seenStatuses -join ',') | Should -Match "queued"
            ($seenStatuses -join ',') | Should -Match "pending"
        }

        It "gh api failing on one status call throws, naming that status" {
            Mock Invoke-Gh {
                param([string[]]$GhArgs)
                $url = $GhArgs[1]
                if ($url -match 'status=pending') {
                    return [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = 'gh: rate limit exceeded' }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = (@{ workflow_runs = @() } | ConvertTo-Json -Depth 10 -Compress); StdErr = '' }
            }

            { Get-InFlightWorkflowRuns -GhExe "gh" -Repo "example/repo" } | Should -Throw "*status=pending*"
        }
    }
}
