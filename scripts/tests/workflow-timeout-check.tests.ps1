# Pester regression for scripts/workflow-timeout-check.ps1.
#
# Proves the gate catches the actual defect class it exists for: a job with no
# `timeout-minutes` at all, and the AC-2 trap named in verify-main.yml's own header - a
# `timeout-minutes` present only on a STEP, which does not bound the job as a whole. Every
# fixture below is a throwaway string, not a copy of a real workflow file, same as
# scripts/tests/pr-gates-invariants-check.tests.ps1's own fixtures - this file never touches a
# real `.github/workflows/*.yml` except in the last Context, which pins the gate against this
# repository's OWN workflow directory as the positive proof that the fix actually landed there.
#
# NOT registered in scripts/pester-gates.json: the gate under test never shells out to `gh` or
# anything else worth mocking, same reasoning scripts/tests/verify-stage-id-map-check.tests.ps1
# states for itself. scripts/tests/run-tests.ps1 discovers this file by directory scan regardless
# of that manifest.

if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH."
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "workflow-timeout-check.ps1" {

    BeforeAll {
        $script:ScriptsDir = Split-Path -Parent $PSScriptRoot
        $script:RepoRootReal = Split-Path -Parent $script:ScriptsDir
        $script:CheckScript = Join-Path $script:ScriptsDir "workflow-timeout-check.ps1"

        $script:ScratchDir = Join-Path ([System.IO.Path]::GetTempPath()) ("workflow-timeout-check-" + [Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $script:ScratchDir | Out-Null

        function New-Fixture([string]$Name, [string]$Text) {
            $fixturePath = Join-Path $script:ScratchDir $Name
            [System.IO.File]::WriteAllText($fixturePath, $Text, [System.Text.UTF8Encoding]::new($false))
            return $fixturePath
        }

        function Invoke-Check([string[]]$Paths) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = (Get-Process -Id $PID).Path
            $psi.ArgumentList.Add("-NoProfile")
            $psi.ArgumentList.Add("-ExecutionPolicy")
            $psi.ArgumentList.Add("Bypass")
            $psi.ArgumentList.Add("-File")
            $psi.ArgumentList.Add($script:CheckScript)
            $psi.ArgumentList.Add("-Path")
            foreach ($p in $Paths) { $psi.ArgumentList.Add($p) }
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $stdout = $proc.StandardOutput.ReadToEnd()
            $stderr = $proc.StandardError.ReadToEnd()
            $proc.WaitForExit()
            return [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = ($stdout + $stderr) }
        }
    }

    AfterAll {
        Remove-Item -Recurse -Force -LiteralPath $script:ScratchDir -ErrorAction SilentlyContinue
    }

    Context "a job with a job-level timeout-minutes" {
        It "passes (exit 0)" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  fixture-job:
    runs-on: [self-hosted, linux]
    timeout-minutes: 45
    steps:
      - run: echo hi
"@
            $path = New-Fixture "with-timeout.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }
    }

    Context "a job with no timeout-minutes anywhere" {
        It "fails (exit 1) and names the job" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  fixture-job:
    runs-on: [self-hosted, linux]
    steps:
      - run: echo hi
"@
            $path = New-Fixture "no-timeout.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match "fixture-job"
        }
    }

    Context "the AC-2 trap: timeout-minutes present only on a step, not the job" {
        It "fails (exit 1) - a step-level limit does not bound the whole job" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  fixture-job:
    runs-on: [self-hosted, linux]
    steps:
      - name: only this step is bounded
        timeout-minutes: 5
        continue-on-error: true
        run: echo hi
      - name: this one can still hang for six hours
        run: echo hi
"@
            $path = New-Fixture "step-level-only.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match "fixture-job"
        }
    }

    Context "multiple jobs, only one missing the limit" {
        It "fails (exit 1) and names only the offending job" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  good-job:
    runs-on: [gates]
    timeout-minutes: 10
    steps:
      - run: echo hi
  bad-job:
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            $path = New-Fixture "mixed.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match "bad-job"
            $result.Output | Should -Not -Match "'good-job'"
        }
    }

    Context "a job header with a trailing comment" {
        It "still finds the job and still fails it for missing timeout-minutes" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  bad-job: # newly added
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            $path = New-Fixture "header-trailing-comment.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match "bad-job"
        }
    }

    Context "jobs: itself with a trailing comment (B-2)" {
        It "still finds the section and passes a compliant job (exit 0)" {
            $yaml = @"
name: fixture
on: push
jobs:  # all the jobs
  a:
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - run: echo hi
"@
            $path = New-Fixture "jobs-line-trailing-comment.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }

        It "still finds the section and still fails a job missing timeout-minutes" {
            $yaml = @"
name: fixture
on: push
jobs:  # all the jobs
  a:
    runs-on: ubuntu-latest
    steps:
      - run: echo hi
"@
            $path = New-Fixture "jobs-line-trailing-comment-bad.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match "job 'a'"
        }
    }

    Context "a job-level continue-on-error: true" {
        It "fails (exit 1) even when timeout-minutes is also present" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  fixture-job:
    runs-on: [gates]
    timeout-minutes: 10
    continue-on-error: true
    steps:
      - run: echo hi
"@
            $path = New-Fixture "job-level-continue-on-error.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match "continue-on-error"
        }

        It "still fires with a trailing comment (B-2): a comment must not defeat the rule this gate exists to enforce" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  fixture-job:
    runs-on: [gates]
    timeout-minutes: 10
    continue-on-error: true  # known-flaky lane
    steps:
      - run: echo hi
"@
            $path = New-Fixture "job-level-continue-on-error-comment.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match "continue-on-error"
        }

        It "does not fire on a STEP-level continue-on-error (the AC-2 shape this gate must not conflate)" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  fixture-job:
    runs-on: [gates]
    timeout-minutes: 10
    steps:
      - name: this step alone tolerates failure
        continue-on-error: true
        run: echo hi
"@
            $path = New-Fixture "step-level-continue-on-error.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }
    }

    Context "a reusable-workflow call job (N3 false positive)" {
        It "passes (exit 0) without timeout-minutes - GitHub itself refuses that combination" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  fixture-job:
    uses: ./.github/workflows/other.yml
    secrets: inherit
"@
            $path = New-Fixture "reusable-workflow-call.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }
    }

    Context "timeout-minutes from an expression (N3 false positive)" {
        It "passes (exit 0) - a variable-resolved value still counts as declared" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  fixture-job:
    runs-on: [gates]
    timeout-minutes: `${{ vars.JOB_TIMEOUT }}
    steps:
      - run: echo hi
"@
            $path = New-Fixture "timeout-from-expression.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }
    }

    Context "a job-level timeout-minutes with a trailing comment (B-2)" {
        It "passes (exit 0) - a comment must not make an honest, correctly-limited job look unlimited" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  fixture-job:
    runs-on: [gates]
    timeout-minutes: 10  # cheap, gh-only
    steps:
      - run: echo hi
"@
            $path = New-Fixture "timeout-trailing-comment.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }
    }

    Context "a quoted job key defeats the header regex (B2 follow-up cross-check)" {
        It "fails as a usage error (exit 2) instead of silently scanning a partial job list" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  good-job:
    runs-on: [gates]
    timeout-minutes: 10
    steps:
      - run: echo hi
  "sneaky-job":
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            $path = New-Fixture "quoted-job-key.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 2
        }
    }

    Context "a JSON flow-style job defeats the header regex (B-1)" {
        It "fails closed (exit 2) instead of silently scanning past the unparseable job" {
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  good-job:
    runs-on: [gates]
    timeout-minutes: 10
    steps:
      - run: echo hi
  flow-job: {runs-on: ubuntu-latest, steps: [{run: echo hi}]}
"@
            $path = New-Fixture "flow-style-job.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 2
        }
    }

    Context "a YAML anchor on a job header, merged into a sibling via '<<:' (seventh mutation)" {
        It "fails closed (exit 2) - the OLD runs-on/uses cross-check alone would have missed this by coincidence" {
            # 'base: &base' is a job header the header regex cannot recognize (trailing "&base" is
            # neither empty nor a comment), so its own runs-on: line is orphaned from $headers -
            # yet the raw count of runs-on/uses lines in the whole jobs: block (still 1, from
            # 'base') happens to equal the header count (1, just 'extra') by coincidence, since
            # 'extra' merges in its config via '<<: *base' and supplies no runs-on/uses line of
            # its own. The job-key-line cross-check is the signal that is not fooled by this.
            $yaml = @"
name: fixture
on:
  pull_request:
jobs:
  base: &base
    runs-on: [gates]
    timeout-minutes: 10
    steps:
      - run: echo hi
  extra:
    <<: *base
"@
            $path = New-Fixture "anchor-merge-key.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 2
        }
    }

    Context "a blank line carrying exactly two spaces between two jobs (B-1)" {
        It "passes (exit 0) - a YAML-blank line must not be counted as a job-key line" {
            $yaml = "name: fixture`non:`n  pull_request:`njobs:`n  good-job:`n    runs-on: [gates]`n    timeout-minutes: 10`n    steps:`n      - run: echo hi`n  `n  other-job:`n    runs-on: [gates]`n    timeout-minutes: 10`n    steps:`n      - run: echo hi`n"
            $path = New-Fixture "form1-blank-two-spaces.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
            $result.Output | Should -Match "Scanned 2 job\(s\)"
        }
    }

    Context "a two-space blank line inside a run: | block scalar (B-1)" {
        It "passes (exit 0) - YAML treats a whitespace-only line as blank regardless of the surrounding block's own indentation" {
            $yaml = "name: fixture`non:`n  pull_request:`njobs:`n  good-job:`n    runs-on: [gates]`n    timeout-minutes: 10`n    steps:`n      - run: |`n        echo start`n  `n        echo end`n"
            $path = New-Fixture "form2-blank-in-run-block.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }
    }

    Context "a legal top-level key placed after jobs: (B-1)" {
        It "passes (exit 0) on permissions: after jobs: - the jobs: section must end there, not run to end of file" {
            $yaml = "name: fixture`non:`n  pull_request:`njobs:`n  good-job:`n    runs-on: [gates]`n    timeout-minutes: 10`n    steps:`n      - run: echo hi`npermissions:`n  contents: read`n"
            $path = New-Fixture "form3a-permissions-after-jobs.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }

        It "passes (exit 0) on concurrency: after jobs:" {
            $yaml = "name: fixture`non:`n  pull_request:`njobs:`n  good-job:`n    runs-on: [gates]`n    timeout-minutes: 10`n    steps:`n      - run: echo hi`nconcurrency:`n  group: x`n  cancel-in-progress: true`n"
            $path = New-Fixture "form3b-concurrency-after-jobs.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }

        It "passes (exit 0) on on: after jobs: - the shape that used to trip the OTHER (runs-on/uses) cross-check too" {
            $yaml = "name: fixture`njobs:`n  good-job:`n    runs-on: [gates]`n    timeout-minutes: 10`n    steps:`n      - run: echo hi`non:`n  push:`n    branches: [main]`n"
            $path = New-Fixture "form3c-on-after-jobs.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 0
        }
    }

    Context "a job-level continue-on-error as an unevaluatable expression (B-2, eighth mutation)" {
        It "fails (exit 1) - this gate cannot tell whether the expression resolves to true, so it does not bless it" {
            $yaml = "name: fixture`non:`n  push:`njobs:`n  build:`n    runs-on: ubuntu-latest`n    timeout-minutes: 10`n    continue-on-error: `${{ github.event_name == 'push' }}`n    steps:`n      - run: echo hi`n"
            $path = New-Fixture "continue-on-error-expression.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match "continue-on-error"
        }
    }

    Context "a job-level continue-on-error quoted as a string (N-2 secondary)" {
        It "fails (exit 1) - `"true`" is treated the same as an unquoted true" {
            $yaml = "name: fixture`non:`n  push:`njobs:`n  build:`n    runs-on: ubuntu-latest`n    timeout-minutes: 10`n    continue-on-error: `"true`"`n    steps:`n      - run: echo hi`n"
            $path = New-Fixture "continue-on-error-quoted-true.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match "continue-on-error"
        }
    }

    Context "a *.yaml file discovered alongside *.yml" {
        It "is scanned by the real directory-discovery path, not just when named via -Path" {
            $scanDir = Join-Path $script:ScratchDir ("yaml-scan-" + [Guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Force -Path $scanDir | Out-Null
            try {
                $okYaml = @"
name: ok
on:
  pull_request:
jobs:
  ok-job:
    runs-on: [gates]
    timeout-minutes: 10
    steps:
      - run: echo hi
"@
                $badYaml = @"
name: nightly
on:
  schedule:
    - cron: '0 0 * * *'
jobs:
  nightly-job:
    runs-on: [gates]
    steps:
      - run: echo hi
"@
                [System.IO.File]::WriteAllText((Join-Path $scanDir "ok.yml"), $okYaml, [System.Text.UTF8Encoding]::new($false))
                [System.IO.File]::WriteAllText((Join-Path $scanDir "nightly.yaml"), $badYaml, [System.Text.UTF8Encoding]::new($false))

                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = (Get-Process -Id $PID).Path
                $psi.ArgumentList.Add("-NoProfile")
                $psi.ArgumentList.Add("-ExecutionPolicy")
                $psi.ArgumentList.Add("Bypass")
                $psi.ArgumentList.Add("-File")
                $psi.ArgumentList.Add($script:CheckScript)
                $psi.ArgumentList.Add("-WorkflowsDir")
                $psi.ArgumentList.Add($scanDir)
                $psi.UseShellExecute = $false
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.CreateNoWindow = $true
                $proc = [System.Diagnostics.Process]::Start($psi)
                $stdout = $proc.StandardOutput.ReadToEnd()
                $stderr = $proc.StandardError.ReadToEnd()
                $proc.WaitForExit()

                $proc.ExitCode | Should -Be 1
                ($stdout + $stderr) | Should -Match "nightly-job"
                ($stdout + $stderr) | Should -Match "Scanned 2 job\(s\) across 2 workflow file\(s\)"
            }
            finally {
                Remove-Item -Recurse -Force -LiteralPath $scanDir -ErrorAction SilentlyContinue
            }
        }
    }

    Context "a file with no jobs: section" {
        It "fails as a usage error (exit 2)" {
            $yaml = @"
name: fixture
on:
  pull_request:
"@
            $path = New-Fixture "no-jobs-section.yml" $yaml
            $result = Invoke-Check @($path)
            $result.ExitCode | Should -Be 2
        }
    }

    Context "a named file that does not exist" {
        It "fails as a usage error (exit 2)" {
            $missing = Join-Path $script:ScratchDir "does-not-exist.yml"
            $result = Invoke-Check @($missing)
            $result.ExitCode | Should -Be 2
        }
    }

    Context "the real repository" {
        It "every job in every .github/workflows/*.yml file declares a job-level timeout-minutes" {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = (Get-Process -Id $PID).Path
            $psi.ArgumentList.Add("-NoProfile")
            $psi.ArgumentList.Add("-ExecutionPolicy")
            $psi.ArgumentList.Add("Bypass")
            $psi.ArgumentList.Add("-File")
            $psi.ArgumentList.Add($script:CheckScript)
            $psi.WorkingDirectory = $script:RepoRootReal
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $stdout = $proc.StandardOutput.ReadToEnd()
            $stderr = $proc.StandardError.ReadToEnd()
            $proc.WaitForExit()
            if ($proc.ExitCode -ne 0) {
                Write-Host ($stdout + $stderr)
            }
            $proc.ExitCode | Should -Be 0
        }
    }
}
