# Pester regression for scripts/pr-gates-invariants-check.ps1: proves the three
# standing invariants of .github/workflows/pr-gates.yml documented only as prose (a comment
# inside that file itself) are now machine-checked, and that the check actually catches a
# planted mutation of each one - not merely green because it runs.
#
# Self-relaunch-under-pwsh-7 shape (gate-canon.md Rule 1 items 1/2 - pwsh 7 +
# real Pester, no fake-gh PATH shim; this file never calls `gh` at all, so there is nothing to
# migrate off of and no entry belongs in scripts/pester-gates.json).
#
# Invoked as a real child process against a -Path fixture, same convention
# scripts/tests/hook-gates-check.tests.ps1 uses for scripts/hook-gates-check.ps1 - the gate
# script under test is a full CmdletBinding script with top-level exit-code logic, not a
# library of functions meant to be dot-sourced.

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

Describe "pr-gates-invariants-check.ps1 - standing invariants of pr-gates.yml" {

    BeforeAll {
        $script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $script:CheckScript = Join-Path $script:RepoRoot "scripts\pr-gates-invariants-check.ps1"
        $script:RealYamlPath = Join-Path $script:RepoRoot ".github\workflows\pr-gates.yml"
        $script:RealYamlText = Get-Content -Raw -LiteralPath $script:RealYamlPath

        $script:ScratchDir = Join-Path ([System.IO.Path]::GetTempPath()) ("pr-gates-invariants-check-" + [Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $script:ScratchDir | Out-Null

        function Invoke-Check([string]$YamlText) {
            $fixturePath = Join-Path $script:ScratchDir ([Guid]::NewGuid().ToString("N") + ".yml")
            [System.IO.File]::WriteAllText($fixturePath, $YamlText, [System.Text.UTF8Encoding]::new($false))

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = (Get-Process -Id $PID).Path
            $psi.ArgumentList.Add("-NoProfile")
            $psi.ArgumentList.Add("-ExecutionPolicy")
            $psi.ArgumentList.Add("Bypass")
            $psi.ArgumentList.Add("-File")
            $psi.ArgumentList.Add($script:CheckScript)
            $psi.ArgumentList.Add("-Path")
            $psi.ArgumentList.Add($fixturePath)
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
        if ($script:ScratchDir -and (Test-Path -LiteralPath $script:ScratchDir)) {
            Remove-Item -LiteralPath $script:ScratchDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "exits 0 on the real, current .github/workflows/pr-gates.yml" {
        $res = Invoke-Check $script:RealYamlText
        $res.ExitCode | Should -Be 0 -Because $res.Output
    }

    Context "checkout reuse on the gates runner" {
        BeforeAll {
            function Get-RealJob([string]$Name) {
                $match = [regex]::Match($script:RealYamlText.Replace("`r`n", "`n"),
                    "(?ms)^  ${Name}:\n(?<body>.*?)(?=^  [a-z][a-z-]+:\s*$|\z)")
                $match.Success | Should -BeTrue
                $match.Groups['body'].Value
            }

            function New-RunnerCheckout([string]$Path, [int]$Depth, [string]$Source = $script:RepoRoot) {
                git clone --quiet --no-local --depth $Depth $Source $Path
                $LASTEXITCODE | Should -Be 0
            }

            # This checkout's HEAD tree under a history of three commits. A depth-2 clone of the
            # checkout itself is shallow only when its history is longer than that, and a new
            # repository starts with one commit.
            function New-DeepSource([string]$Path) {
                git clone --quiet --no-local --depth 1 $script:RepoRoot $Path
                $LASTEXITCODE | Should -Be 0
                foreach ($n in 1..2) {
                    git -C $Path -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false `
                        commit --quiet --no-verify --allow-empty -m "made-up commit $n"
                    $LASTEXITCODE | Should -Be 0
                }
            }

            function Invoke-RunnerStep([string]$Path, [string]$Command) {
                Push-Location $Path
                try {
                    $output = bash -e -c $Command 2>&1 | Out-String
                    $LASTEXITCODE | Should -Be 0 -Because $output
                }
                finally { Pop-Location }
            }
        }

        It "isolates checker jobs and resolves the overlap main check from the sparse tree" {
            $root = Join-Path $script:ScratchDir 'shared-workspace'
            New-RunnerCheckout $root 1
            foreach ($name in @('pr-body', 'linked-issue', 'pr-overlap', 'rule-answer-check', 'gate-removal-notice')) {
                $job = Get-RealJob $name
                $checkoutPath = [regex]::Match($job, '(?m)^          path: (\S+)$').Groups[1].Value
                $checkoutPath | Should -Be ".pr-gates-$name"
                $job | Should -Match "(?m)^        working-directory: $([regex]::Escape($checkoutPath))$"
                $job | Should -Match '(?m)^          sparse-checkout-cone-mode: false$'
                $job | Should -Match '(?m)^        if: \$\{\{ always\(\) \}\}$'
                $rules = [regex]::Match($job, '(?m)^          sparse-checkout: \|\n((?: {12}/[^\n]+\n)+)').Groups[1].Value
                $rules | Should -Not -BeNullOrEmpty
                $checker = Join-Path $root $checkoutPath
                New-RunnerCheckout $checker 1
                ($rules -replace '(?m)^ {12}', '') | git -C $checker sparse-checkout set --no-cone --stdin
                $LASTEXITCODE | Should -Be 0
                Test-Path "$checker/scripts/run-light-gates.py" | Should -BeFalse
                Test-Path "$root/scripts/run-light-gates.py" | Should -BeTrue
                if ($name -eq 'pr-overlap') {
                    $supplier = (Get-Content -Raw "$root/.anwisa/factory.json" | ConvertFrom-Json).anwisaRepo
                    & {
                        . "$checker/scripts/pr-overlap-gate.ps1" -PRNumber 0
                        Get-PrOverlapMainCheck -RootDir $checker -Repo $supplier
                    } | Should -Be 'verify-main.yml'
                    $contextReport = & pwsh -NoProfile -File "$checker/scripts/context-size.ps1" 2>&1 | Out-String
                    $LASTEXITCODE | Should -Be 0 -Because $contextReport
                }
                $cleanup = [regex]::Match($job, '(?m)^        run: (rm -rf -- "[^"]+")$').Groups[1].Value
                $cleanup | Should -Not -BeNullOrEmpty
                Invoke-RunnerStep $root $cleanup
                Test-Path $checker | Should -BeFalse
            }
        }

        It "makes checkout recreate a legacy sparse root and keeps a healthy shallow root" {
            $job = Get-RealJob 'light-gates'
            $step = [regex]::Match($job, '(?m)^      - name: discard a previously sparse workspace\n        shell: bash\n        run: \|\n((?: {10}[^\n]+\n)+)')
            $step.Success | Should -BeTrue
            $command = $step.Groups[1].Value -replace '(?m)^ {10}', ''
            $checkout = Join-Path $script:ScratchDir 'legacy-workspace'
            New-RunnerCheckout $checkout 1
            Invoke-RunnerStep $checkout $command
            Test-Path "$checkout/.git" | Should -BeTrue
            git -C $checkout sparse-checkout set --no-cone /scripts/lib/gh.ps1
            $LASTEXITCODE | Should -Be 0
            Test-Path "$checkout/scripts/run-light-gates.py" | Should -BeFalse
            Invoke-RunnerStep $checkout $command
            Test-Path "$checkout/.git" | Should -BeFalse
            Remove-Item -LiteralPath $checkout -Recurse -Force
            $source = Join-Path $script:ScratchDir 'deep-source'
            New-DeepSource $source
            New-RunnerCheckout $checkout 2 $source
            Test-Path "$checkout/scripts/run-light-gates.py" | Should -BeTrue
            Test-Path "$checkout/scripts/step-timeout-trace.ps1" | Should -BeTrue
            (git -C $checkout rev-parse --is-shallow-repository) | Should -Be 'true'
        }
    }

    It "exits 2 when the target file does not exist" {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = (Get-Process -Id $PID).Path
        $psi.ArgumentList.Add("-NoProfile"); $psi.ArgumentList.Add("-ExecutionPolicy"); $psi.ArgumentList.Add("Bypass")
        $psi.ArgumentList.Add("-File"); $psi.ArgumentList.Add($script:CheckScript)
        $psi.ArgumentList.Add("-Path"); $psi.ArgumentList.Add((Join-Path $script:ScratchDir "does-not-exist.yml"))
        $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $proc.WaitForExit()
        $proc.ExitCode | Should -Be 2
    }

    It "exits 2 on a file with no top-level 'jobs:' key" {
        $res = Invoke-Check "name: not-a-workflow`non: push`n"
        $res.ExitCode | Should -Be 2
    }

    Context "AC-1 - every job must run on 'runs-on: [gates]'" {
        It "passes a minimal synthetic fixture where every job is on [gates]" {
            $yaml = @"
name: pr-gates
concurrency:
  group: pr-gates-`${{ github.event_name }}-`${{ github.event.pull_request.number }}
  cancel-in-progress: true
jobs:
  good-job:
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            $res = Invoke-Check $yaml
            $res.ExitCode | Should -Be 0 -Because $res.Output
        }

        It "is mutation-proof: a job on '[self-hosted, linux]' instead of '[gates]' is caught" {
            $mutated = $script:RealYamlText -replace '(?m)(^  linked-issue:\r?\n(?:    #.*\r?\n)*    )runs-on: \$\{\{ [^\r\n]* \|\| ''gates'' \}\}', '${1}runs-on: [self-hosted, linux]'
            $mutated | Should -Not -Be $script:RealYamlText -Because "the replace above must actually match something in the real file, or this test proves nothing"

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-1"
            $res.Output | Should -Match "linked-issue"
        }

        It "the public-CI switch is judged by its fallback - a fallback other than 'gates' is caught" {
            $mutated = $script:RealYamlText -replace "(?m)(^  linked-issue:\r?\n(?:    #.*\r?\n)*    runs-on: \$\{\{ [^\r\n]* \|\| )'gates'( \}\})", '${1}''verify''${2}'
            $mutated | Should -Not -Be $script:RealYamlText -Because "the replace above must actually match something in the real file, or this test proves nothing"

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-1"
            $res.Output | Should -Match "linked-issue"
        }

        It "is mutation-proof: a job with no 'runs-on:' line at all is caught" {
            $mutated = $script:RealYamlText -replace '(?m)(^  linked-issue:\r?\n(?:    #.*\r?\n)*)    runs-on: \$\{\{ [^\r\n]* \|\| ''gates'' \}\}\r?\n', '${1}'
            $mutated | Should -Not -Be $script:RealYamlText

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-1"
            $res.Output | Should -Match "linked-issue"
        }
    }

    Context "AC-2, revised (superseding its original text - see this repository's pr-gates.yml header) - no job-level 'if:'" {
        It "passes a minimal synthetic fixture with only step-level 'if:'" {
            $yaml = @"
name: pr-gates
concurrency:
  group: pr-gates-`${{ github.event_name }}-`${{ github.event.pull_request.number }}
  cancel-in-progress: true
jobs:
  good-job:
    runs-on: [gates]
    steps:
      - name: maybe skip
        if: `${{ github.event_name == 'pull_request' }}
        run: echo hi
"@
            $res = Invoke-Check $yaml
            $res.ExitCode | Should -Be 0 -Because $res.Output
        }

        It "is mutation-proof: re-introducing the exact job-level 'if' the fix removed makes the check fail again" {
            # Same shape .github/workflows/pr-gates.yml carried before the fix, spliced back onto
            # the real (fixed) file's own 'linked-issue' job.
            $mutated = $script:RealYamlText -replace `
                '(?m)^  linked-issue:\r?\n(    #.*\r?\n)+    runs-on: \$\{\{ [^\r\n]* \|\| ''gates'' \}\}', `
                "  linked-issue:`n    if: `${{ github.event_name == 'pull_request' }}`n    runs-on: [gates]"
            $mutated | Should -Not -Be $script:RealYamlText -Because "the replace above must actually match something in the real file, or this test proves nothing"

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-2"
            $res.Output | Should -Match "linked-issue"
        }
    }

    Context "AC-3 - top-level 'concurrency.group' must contain 'github.event_name'" {
        It "passes a minimal synthetic fixture whose group contains github.event_name" {
            $yaml = @"
name: pr-gates
concurrency:
  group: pr-gates-`${{ github.event_name }}-`${{ github.event.pull_request.number }}
  cancel-in-progress: true
jobs:
  good-job:
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            $res = Invoke-Check $yaml
            $res.ExitCode | Should -Be 0 -Because $res.Output
        }

        # The real file queues (`cancel-in-progress: false`), which makes AC-3 not
        # applicable to it, so the mutant also turns cancelling back on.
        It "is mutation-proof: dropping 'github.event_name' from the real file's own concurrency.group is caught" {
            $mutated = $script:RealYamlText -replace `
                [regex]::Escape('group: pr-gates-${{ github.event_name }}-'), `
                'group: pr-gates-' -replace '(?m)^  cancel-in-progress: false', '  cancel-in-progress: true'
            $mutated | Should -Not -Be $script:RealYamlText -Because "the replace above must actually match something in the real file, or this test proves nothing"

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-3"
        }

        It "is mutation-proof: deleting the whole 'concurrency:' key is caught" {
            $mutated = $script:RealYamlText -replace '(?m)^concurrency:\r?\n(?:[ \t].*\r?\n?)*', ''
            $mutated | Should -Not -Be $script:RealYamlText

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-3"
        }
    }

    Context "AC-5 - two runs of the same head must not cancel each other" {
        It "is mutation-proof: the old PR-numbered cancel-in-progress group (the same-head race) is caught" {
            $mutated = $script:RealYamlText -replace `
                [regex]::Escape('-${{ github.event.pull_request.head.sha }}'), '' `
                -replace '(?m)^  cancel-in-progress: false', '  cancel-in-progress: true'
            $mutated | Should -Match ([regex]::Escape('group: pr-gates-${{ github.event_name }}-${{ github.event.pull_request.number }}') + '\r?\n  cancel-in-progress: true')

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-5"
        }

        It "is mutation-proof: a head-SHA group that still cancels in progress is caught" {
            $mutated = $script:RealYamlText -replace '(?m)^  cancel-in-progress: false', '  cancel-in-progress: true'
            $mutated | Should -Not -Be $script:RealYamlText

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-5"
        }

        It "is mutation-proof: queueing without the head SHA in the group is caught" {
            $mutated = $script:RealYamlText -replace [regex]::Escape('-${{ github.event.pull_request.head.sha }}'), ''
            $mutated | Should -Not -Be $script:RealYamlText

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-5"
        }

        # With the default single pending slot, a same-second pair behind a
        # running run of the head still cancels one of its members.
        It "is mutation-proof: the default single pending slot (no 'queue: max') is caught" {
            $mutated = $script:RealYamlText -replace '(?m)^  queue: max\r?\n', ''
            $mutated | Should -Not -Be $script:RealYamlText

            $res = Invoke-Check $mutated
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-5"

            foreach ($lineEnding in @("`n", "`r`n")) {
                $yamlText = $script:RealYamlText -replace '\r?\n', $lineEnding
                $mutated = $yamlText -replace '(?m)^  queue: max(?=\r?$)', '  queue: single'
                $mutated | Should -Not -Be $yamlText -Because "the queue mutation must apply on both LF and CRLF checkouts"
                $res = Invoke-Check $mutated
                $res.ExitCode | Should -Be 1
                $res.Output | Should -Match "AC-5"
            }
        }

        It "does not apply to a pull_request workflow whose jobs are not required contexts" {
            $yaml = @"
name: fixture
on:
  pull_request:
    types: [closed]
concurrency:
  group: fixture-`${{ github.event_name }}
  cancel-in-progress: true
jobs:
  refresh-something:
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            $res = Invoke-Check $yaml
            $res.ExitCode | Should -Be 0 -Because $res.Output
            $res.Output | Should -Not -Match "AC-5"

            $res = Invoke-Check ($yaml -replace 'refresh-something:', 'linked-issue:')
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-5"
        }
    }

    It "finds zero violations of any invariant in the real, current .github/workflows/pr-gates.yml" {
        $res = Invoke-Check $script:RealYamlText
        $res.ExitCode | Should -Be 0 -Because "if this fails, either the file drifted from one of the three invariants or the check itself has a false positive - $($res.Output)"
    }
}

Describe "pr-gates-invariants-check.ps1 - discovers every gates-lane workflow, not just pr-gates.yml" {

    BeforeAll {
        $script:RepoRoot2 = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $script:CheckScript2 = Join-Path $script:RepoRoot2 "scripts\pr-gates-invariants-check.ps1"
        $script:WorkflowsDir = Join-Path $script:RepoRoot2 ".github\workflows"

        # Own scratch dir - the first Describe block's AfterAll already removed its own by the
        # time this block runs.
        $script:ScratchDir2 = Join-Path ([System.IO.Path]::GetTempPath()) ("pr-gates-invariants-check-1019-" + [Guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $script:ScratchDir2 | Out-Null

        # Local copy of the first Describe block's Invoke-Check helper - a Pester BeforeAll's
        # functions are scoped to their own Describe block, not shared across Describe blocks.
        function Invoke-Check([string]$YamlText) {
            $fixturePath = Join-Path $script:ScratchDir2 ([Guid]::NewGuid().ToString("N") + ".yml")
            [System.IO.File]::WriteAllText($fixturePath, $YamlText, [System.Text.UTF8Encoding]::new($false))

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = (Get-Process -Id $PID).Path
            $psi.ArgumentList.Add("-NoProfile")
            $psi.ArgumentList.Add("-ExecutionPolicy")
            $psi.ArgumentList.Add("Bypass")
            $psi.ArgumentList.Add("-File")
            $psi.ArgumentList.Add($script:CheckScript2)
            $psi.ArgumentList.Add("-Path")
            $psi.ArgumentList.Add($fixturePath)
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

        function Invoke-CheckNoPath() {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = (Get-Process -Id $PID).Path
            $psi.ArgumentList.Add("-NoProfile")
            $psi.ArgumentList.Add("-ExecutionPolicy")
            $psi.ArgumentList.Add("Bypass")
            $psi.ArgumentList.Add("-File")
            $psi.ArgumentList.Add($script:CheckScript2)
            $psi.ArgumentList.Add("-RepoRoot")
            $psi.ArgumentList.Add($script:RepoRoot2)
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

        function Invoke-CheckOnFixtureDir([string]$FixtureWorkflowsDir) {
            $fixtureRoot = Split-Path -Parent (Split-Path -Parent $FixtureWorkflowsDir)
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = (Get-Process -Id $PID).Path
            $psi.ArgumentList.Add("-NoProfile")
            $psi.ArgumentList.Add("-ExecutionPolicy")
            $psi.ArgumentList.Add("Bypass")
            $psi.ArgumentList.Add("-File")
            $psi.ArgumentList.Add($script:CheckScript2)
            $psi.ArgumentList.Add("-RepoRoot")
            $psi.ArgumentList.Add($fixtureRoot)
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
        if ($script:ScratchDir2 -and (Test-Path -LiteralPath $script:ScratchDir2)) {
            Remove-Item -LiteralPath $script:ScratchDir2 -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "with no -Path, checks every real gates-lane workflow file and finds zero violations" {
        $res = Invoke-CheckNoPath
        $res.ExitCode | Should -Be 0 -Because $res.Output
        $res.Output | Should -Match "pr-gates\.yml"
    }

    It "the real expedite.yml passes - its job-level 'if:' jobs are marked and not required contexts" {
        $expPath = Join-Path $script:WorkflowsDir "expedite.yml"
        $res = Invoke-Check (Get-Content -Raw -LiteralPath $expPath)
        $res.ExitCode | Should -Be 0 -Because $res.Output
    }

    It "is mutation-proof: dropping the job-level-if-ok marker from expedite.yml is caught" {
        $expText = Get-Content -Raw -LiteralPath (Join-Path $script:WorkflowsDir "expedite.yml")
        $mutated = $expText -replace '(?m)^    # job-level-if-ok:.*\r?\n', ''
        $mutated | Should -Not -Be $expText -Because "the replace above must actually match something in the real file, or this test proves nothing"

        $res = Invoke-Check $mutated
        $res.ExitCode | Should -Be 1
        $res.Output | Should -Match "AC-2"
        $res.Output | Should -Match "sync"
    }

    It "the marker never excuses a required context's name (id or job-level name:)" {
        foreach ($jobHeader in @("  light-gates:", "  some-job:`n    name: verify")) {
            $yaml = @"
name: fixture
on:
  pull_request: {}
concurrency:
  group: fixture-`${{ github.event_name }}
  cancel-in-progress: true
jobs:
$jobHeader
    # job-level-if-ok: trying to excuse a required name
    if: `${{ github.event_name == 'pull_request' }}
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            $res = Invoke-Check $yaml
            $res.ExitCode | Should -Be 1 -Because $res.Output
            $res.Output | Should -Match "AC-2"
        }
    }

    It "without a readable required-checks manifest no job-level 'if:' is excused" {
        $scratch = Join-Path $script:ScratchDir2 ("no-manifest-" + [Guid]::NewGuid().ToString("N"))
        $workflowsDir = Join-Path $scratch ".github\workflows"
        New-Item -ItemType Directory -Force -Path $workflowsDir | Out-Null
        try {
            $yaml = @"
name: fixture
on:
  workflow_dispatch: {}
concurrency:
  group: fixture-`${{ github.event_name }}
  cancel-in-progress: true
jobs:
  helper:
    # job-level-if-ok: not a required context
    if: `${{ github.event_name == 'workflow_dispatch' }}
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            Set-Content -LiteralPath (Join-Path $workflowsDir "fixture.yml") -Value $yaml -Encoding UTF8 -NoNewline
            $res = Invoke-CheckOnFixtureDir $workflowsDir
            $res.ExitCode | Should -Be 1 -Because $res.Output
            $res.Output | Should -Match "AC-2"
        }
        finally {
            Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "an explicit cancel-in-progress: false makes AC-3 not applicable, but does not exempt a missing 'group:' line" {
        $fixture = @"
name: fixture
on:
  workflow_dispatch: {}
concurrency:
  group: `${{ github.workflow }}
  cancel-in-progress: false
jobs:
  helper:
    runs-on: [gates]
    steps:
      - run: echo hi
"@
        $res = Invoke-Check $fixture
        $res.ExitCode | Should -Be 0 -Because $res.Output
        $res.Output | Should -Match "AC-3 not applicable"

        $res = Invoke-Check ($fixture -replace [regex]::Escape('group: ${{ github.workflow }}'), '')
        $res.ExitCode | Should -Be 1
        $res.Output | Should -Match "AC-3"
    }

    It "discovery is by content, not by a fixed filename list: a new gates-lane file with a bad concurrency.group is found and fails" {
        $scratch = Join-Path $script:ScratchDir2 ("discovery-" + [Guid]::NewGuid().ToString("N"))
        $workflowsDir = Join-Path $scratch ".github\workflows"
        New-Item -ItemType Directory -Force -Path $workflowsDir | Out-Null
        try {
            $newFileYaml = @"
name: brand-new-gates-workflow
on:
  workflow_dispatch: {}
concurrency:
  group: brand-new-gates-workflow
  cancel-in-progress: true
jobs:
  do-the-thing:
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            Set-Content -LiteralPath (Join-Path $workflowsDir "brand-new-gates-workflow.yml") -Value $newFileYaml -Encoding UTF8 -NoNewline

            $res = Invoke-CheckOnFixtureDir $workflowsDir
            $res.ExitCode | Should -Be 1
            $res.Output | Should -Match "AC-3"
            $res.Output | Should -Match "brand-new-gates-workflow\.yml"
        }
        finally {
            Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "discovery skips verify.yml (the verify lane by design) even though its reuse job is on [gates], and the real repo passes" {
        $scratch = Join-Path $script:ScratchDir2 ("discovery-" + [Guid]::NewGuid().ToString("N"))
        $workflowsDir = Join-Path $scratch ".github\workflows"
        New-Item -ItemType Directory -Force -Path $workflowsDir | Out-Null
        try {
            $verifyYaml = @"
name: verify
concurrency:
  group: verify-`${{ github.event.pull_request.number }}
  cancel-in-progress: true
jobs:
  reuse:
    runs-on: [gates]
    steps:
      - run: echo hi
  verify:
    needs: reuse
    runs-on: `${{ needs.reuse.outputs.reuse == 'true' && 'gates' || 'verify' }}
    steps:
      - run: echo hi
"@
            Set-Content -LiteralPath (Join-Path $workflowsDir "verify.yml") -Value $verifyYaml -Encoding UTF8 -NoNewline
            Set-Content -LiteralPath (Join-Path $workflowsDir "on-lane-workflow.yml") -Value "name: x`njobs:`n  a:`n    runs-on: [gates]`n    steps:`n      - run: echo hi`nconcurrency:`n  group: x-`${{ github.event_name }}`n  cancel-in-progress: true`n" -Encoding UTF8 -NoNewline
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = (Get-Process -Id $PID).Path
            foreach ($a in @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $script:CheckScript2, "-RepoRoot", $scratch)) { $psi.ArgumentList.Add($a) }
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $out = $proc.StandardOutput.ReadToEnd()
            $null = $proc.StandardError.ReadToEnd()
            $proc.WaitForExit()
            $out | Should -Not -Match 'verify\.yml'
            $out | Should -Match 'on-lane-workflow\.yml'
        }
        finally {
            Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "discovery ignores a workflow file with no job on the 'gates' lane at all" {
        $scratch = Join-Path $script:ScratchDir2 ("discovery-" + [Guid]::NewGuid().ToString("N"))
        $workflowsDir = Join-Path $scratch ".github\workflows"
        New-Item -ItemType Directory -Force -Path $workflowsDir | Out-Null
        try {
            $offLaneYaml = @"
name: unrelated-heavy-workflow
on:
  workflow_dispatch: {}
jobs:
  build:
    runs-on: [self-hosted, linux]
    steps:
      - run: echo hi
"@
            Set-Content -LiteralPath (Join-Path $workflowsDir "unrelated-heavy-workflow.yml") -Value $offLaneYaml -Encoding UTF8 -NoNewline

            $onLaneYaml = @"
name: on-lane-workflow
on:
  workflow_dispatch: {}
concurrency:
  group: on-lane-workflow-`${{ github.event_name }}
  cancel-in-progress: true
jobs:
  do-the-thing:
    runs-on: [gates]
    steps:
      - run: echo hi
"@
            Set-Content -LiteralPath (Join-Path $workflowsDir "on-lane-workflow.yml") -Value $onLaneYaml -Encoding UTF8 -NoNewline

            $res = Invoke-CheckOnFixtureDir $workflowsDir
            $res.ExitCode | Should -Be 0 -Because $res.Output
            $res.Output | Should -Not -Match "unrelated-heavy-workflow\.yml"
            $res.Output | Should -Match "on-lane-workflow\.yml"
        }
        finally {
            Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
