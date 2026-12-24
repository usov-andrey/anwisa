# Regression for .github/workflows/pr-gates.yml.
#
# What broke, in one sentence: a step-level `if:` that skips a required-context job's real work
# based on `github.event.action` alone (e.g. `!= 'labeled' && != 'unlabeled'`) is unsafe on this
# file because `opened`/`synchronize` and `labeled`/`unlabeled`/`edited` for the SAME head SHA can
# fire within the same second (routine on `gh pr create --label ...`) and share this file's own
# `concurrency: { group: pr-gates-${{ github.event_name }}-<pr>, cancel-in-progress: true }`. The
# later event's run can cancel the earlier one before either publishes a StatusContext for that
# gate, then itself skip the gate's real steps (per the action-based `if`) and still complete the
# job `success` - minting a CheckRun under the required context's name with NO underlying
# StatusContext ever published for that exact SHA. That is the "always-green
# step-skipped twin under a required context's name" defect this file's header already documents
# and removed once; a later change reintroduced an instance of it and a live independent
# review reproduced it on the PR's own head (runs `36195293781`/`36195293845`, both created for
# the same head within the same second) before the change was reverted. See this file's own
# header, the "Same-head re-triggers" section, for the fuller account and the two directions considered
# safe for a future retry (a separate concurrency lane for label/edit reactions, or keying a skip
# on "this exact head SHA already has a published StatusContext for this gate" instead of on
# `event.action`).
#
# What this test asserts: no STEP-level `if:` anywhere under `jobs:` in pr-gates.yml may reference
# `github.event.action` at all. This is deliberately broader than "only the four jobs that change
# touched" - the mechanism (cancel-in-progress racing a same-SHA event pair) is general to any job
# on this file's shared concurrency group, not particular to today's job names, so the ban applies
# to the whole file rather than an enumerated list that the next such attempt could route around
# by picking a different job.
#
# Not listed in scripts/pester-gates.json for the same reason pr-gates-review-skip.tests.ps1 is
# not: this file never calls `gh` (pure text/regex against a file already on disk), so there is
# nothing here to migrate off the fake-`gh` PATH shim. Auto-discovered and run regardless:
# scripts/tests/run-tests.ps1 globs every `*.tests.ps1` in this directory.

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

Describe "pr-gates.yml - no skip may be keyed on event.action alone" {
    BeforeAll {
        function Get-EventActionIfLines([string]$YamlText) {
            $jobsIdx = $YamlText.IndexOf("`njobs:")
            if ($jobsIdx -lt 0) { throw "no top-level 'jobs:' key found - not a pr-gates.yml-shaped file" }
            $jobsBlock = $YamlText.Substring($jobsIdx)

            $lines = $jobsBlock -split "`r?`n"
            $hits = [System.Collections.Generic.List[string]]::new()
            foreach ($line in $lines) {
                if ($line -match '^\s*if:\s' -and $line -match 'event\.action') {
                    $hits.Add($line.Trim())
                }
            }
            return @($hits)
        }

        $script:RealYamlPath = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) ".github\workflows\pr-gates.yml"
        $script:RealYamlText = Get-Content -Raw -LiteralPath $script:RealYamlPath
    }

    It "flags an 'if:' referencing event.action in a minimal synthetic fixture" {
        $yaml = @"
name: pr-gates
jobs:
  bad-job:
    runs-on: [gates]
    steps:
      - name: skip on label churn
        if: `${{ github.event_name == 'pull_request' && github.event.action != 'labeled' }}
        run: echo hi

  good-job:
    runs-on: [gates]
    steps:
      - name: no action-based skip
        if: `${{ github.event_name == 'pull_request' }}
        run: echo hi
"@
        $hits = @(Get-EventActionIfLines $yaml)
        $hits.Count | Should -Be 1
        ($hits[0] -match "labeled") | Should -BeTrue -Because "only bad-job's step carries an event.action condition"
    }

    It "finds zero event.action-conditioned 'if:' lines in the real, reverted pr-gates.yml" {
        $hits = @(Get-EventActionIfLines $script:RealYamlText)
        $hits | Should -BeNullOrEmpty -Because "a live review reproduced a live always-green-twin regression from exactly this pattern (cancel-in-progress racing a same-second opened+labeled pair); a hit here means it - or an equivalent skip on a different job - came back without the safer redesign (separate concurrency lane, or a StatusContext-keyed skip) this file's header calls for"
    }

    It "is mutation-proof: reintroducing the reverted skip condition on one step is caught" {
        $mutated = $script:RealYamlText -replace `
            [regex]::Escape("if: `${{ github.event_name == 'pull_request' && !cancelled() }}"), `
            "if: `${{ github.event_name == 'pull_request' && github.event.action != 'labeled' && !cancelled() }}"
        $mutated | Should -Not -Be $script:RealYamlText -Because "the replace above must actually match something in the real file, or this test proves nothing"

        $hits = @(Get-EventActionIfLines $mutated)
        $hits | Should -Not -BeNullOrEmpty
    }
}

Describe "pr-gates.yml - trigger types carry no metadata-churn events" {
    BeforeAll {
        function Get-PullRequestTypes([string]$YamlText) {
            $m = [regex]::Match($YamlText, '(?m)^on:\r?\n  pull_request:\r?\n    types:\s*\[([^\]]*)\]')
            if (-not $m.Success) { throw "no 'on: pull_request: types: [...]' found" }
            return @($m.Groups[1].Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        $script:Yaml1269 = Get-Content -Raw -LiteralPath (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) ".github\workflows\pr-gates.yml")
    }

    It "does not trigger on labeled or unlabeled (label churn was the cancelled re-run source)" {
        $types = Get-PullRequestTypes $script:Yaml1269
        foreach ($banned in 'labeled', 'unlabeled') {
            $types | Should -Not -Contain $banned
        }
    }

    It "still triggers on edited: review-required re-evaluates guard 1 (body edit voids approval) only through it" {
        $types = Get-PullRequestTypes $script:Yaml1269
        $types | Should -Contain 'edited'
    }

    It "still triggers on the events that change the head" {
        $types = Get-PullRequestTypes $script:Yaml1269
        foreach ($needed in 'opened', 'reopened', 'synchronize') {
            $types | Should -Contain $needed
        }
    }
}
