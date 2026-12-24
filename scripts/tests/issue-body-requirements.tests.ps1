# Pester tests for the one list of what the PR gates read from a task: the pure
# predicates of scripts/lib/issue-body-requirements.ps1, the PM pass built on them
# (Select-TriageNotReady, the `not-ready` decision), and the divergence test - each gate script
# takes its pattern/predicate from the shared file instead of a copy of its own.
param([string]$OnlyCase = "")
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) { Write-Host "::error::pwsh (PowerShell 7) was not found on PATH." -ForegroundColor Red; exit 1 }
    $relaunchArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath)
    if ($OnlyCase) { $relaunchArgs += @("-OnlyCase", $OnlyCase) }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList $relaunchArgs -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath -OnlyCase $OnlyCase
}

Describe "task requirements of the PR gates" {
    BeforeAll {
        $script:Scripts = Split-Path -Parent $PSScriptRoot
        . (Join-Path $script:Scripts 'lib\issue-intake.ps1')
        . (Join-Path $script:Scripts 'lib\triage.ps1')
        function script:New-Task([string[]]$Labels, $Milestone = $null, [string]$Body = '', [string]$Created = '2026-10-03T08:00:00Z', [int]$N = 7) {
            return [pscustomobject]@{ number = $N; title = "t$N"; labels = @($Labels | ForEach-Object { [pscustomobject]@{ name = $_ } }); milestone = $Milestone; body = $Body; createdAt = $Created }
        }
        $script:Ms = [pscustomobject]@{ title = 'v2.0.0-alpha' }
    }

    Context "PR body section" {
        It "<Name>" -ForEach @(
            @{ Name = 'no section'; Body = "Closes #7"; Want = 'no-section' }
            # English markers only.
            @{ Name = 'empty section'; Body = "## Neighbouring cases`n`n## Verify`n- x"; Want = 'empty-section' }
            @{ Name = 'prose without items'; Body = "## Neighbouring cases`neverything is covered"; Want = 'empty-section' }
            @{ Name = 'per-neighbour list'; Body = "## Neighbouring cases`n- a: covered`n- b: #5"; Want = 'ok' }
            @{ Name = 'US spelling heading'; Body = "### Neighbor cases`n- a: covered"; Want = 'ok' }
            @{ Name = 'class = one case'; Body = "### Neighbouring cases`nclass = one case, because the only caller"; Want = 'ok' }
            @{ Name = 'bare class = one case, no reason'; Body = "## Neighbouring cases`nclass = one case, because"; Want = 'empty-section' }
            @{ Name = 'list belongs to the next section'; Body = "## Neighbouring cases`n`n## Tests`n- x"; Want = 'empty-section' }
        ) {
            Get-PrBodyNeighborCasesStatus -Body $Body | Should -Be $Want
        }
    }

    Context "gaps" {
        It "a defect without the section and without a milestone misses both" {
            @(Get-IssueBodyGaps -Issue (New-Task @('type:defect', 'status:next'))) | Should -Be @('neighbor-cases', 'milestone')
        }
        It "AC-1/AC-2: section and milestone present - no gap" {
            $t = New-Task @('type:defect', 'status:next') $script:Ms "## Neighbouring cases`n- x"
            @(Get-IssueBodyGaps -Issue $t).Count | Should -Be 0
        }
        It "the form's own label counts as the section" {
            @(Get-IssueBodyGaps -Issue (New-Task @('type:defect') $script:Ms "### Defect class`nx")).Count | Should -Be 0
        }
        It "the English section heading counts: <Body>" -ForEach @(
            @{ Body = "## Neighbouring cases`n- x" }
            @{ Body = "### Defect class / neighbouring cases`nx" }
            @{ Body = "### Class of defect`nx" }
        ) {
            @(Get-IssueBodyGaps -Issue (New-Task @('type:defect') $script:Ms $Body)).Count | Should -Be 0
        }
        It "the stub the repair appends is English and satisfies the section check" {
            $r = Get-IssueBodyGapRepair -Number 7 -Repo 'o/r' -Gaps @('neighbor-cases') -Body 'x'
            $body = $r.Calls[0][$r.Calls[0].IndexOf('--body') + 1]
            $body | Should -Match '(?m)^## Neighbouring cases$'
            Test-IssueBodyNeighborCases -Body $body | Should -BeTrue
            ($r.Calls[1] -join ' ') | Should -Match 'card repaired, stays in `status:next`'
        }
        It "the defect form's class field is English and an issue filed from it has the section" {
            # GitHub renders each form field as "### <label>" in the new issue's body.
            $form = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $script:Scripts) '.github/ISSUE_TEMPLATE/defect.yml') -Raw
            $field = [regex]::Match($form, '(?m)^\s+id: defect-class\s*\r?\n\s+attributes:\s*\r?\n\s+label: (?<label>.+?)\s*$')
            $field.Success | Should -BeTrue
            $label = $field.Groups['label'].Value
            $label | Should -Not -Match '[\u0400-\u04FF]'
            $body = "### Symptom`n`nx`n`n### $label`n`n- scripts/bar-check.ps1:88"
            @(Get-IssueBodyGaps -Issue (New-Task @('type:defect') $script:Ms $body)).Count | Should -Be 0
        }
        It "every issue and PR template under .github is English" {
            $github = Join-Path (Split-Path -Parent $script:Scripts) '.github'
            $templates = @(Get-ChildItem -LiteralPath (Join-Path $github 'ISSUE_TEMPLATE') -File) + @(Get-Item -LiteralPath (Join-Path $github 'pull_request_template.md'))
            $templates.Count | Should -BeGreaterThan 1
            $russian = @($templates | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match '[\u0400-\u04FF]' } | ForEach-Object { $_.Name })
            $russian | Should -BeNullOrEmpty
        }
        It "the Sortie task template asks for the acceptance contract only where acceptance runs" {
            # The acceptance contract format (docs/acceptance.md where acceptance runs), after the criteria it freezes.
            $text = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $script:Scripts) '.github/ISSUE_TEMPLATE/sortie-task.md') -Raw
            $headings = @([regex]::Matches($text, '(?m)^## (.+?)\s*$') | ForEach-Object { $_.Groups[1].Value })
            $at = [array]::IndexOf($headings, 'Acceptance')
            $at | Should -BeGreaterThan 0
            $headings[$at - 1] | Should -Be 'Acceptance criteria'
            $headings | Should -Contain 'Baseline'
            $headings | Should -Contain 'Live checks'
            $pr = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $script:Scripts) '.github/pull_request_template.md') -Raw
            $pr | Should -Match '(?m)^- \[ \] Live checks\b'
            $section = [regex]::Match($text, '(?ms)^## Acceptance\r?\n(.*?)(?=^## )').Groups[1].Value
            $section | Should -Match 'Required in a repository with `acceptance/checks\.json`'
            $section | Should -Match 'delete this whole section otherwise'
            $blocks = [regex]::Matches($section, '(?ms)^```yaml\r?\n(.*?)^```\s*$')
            $blocks.Count | Should -Be 1
            $yaml = $blocks[0].Groups[1].Value
            $yaml | Should -Match '(?m)\Aacceptance:\r?$'
            @([regex]::Matches($yaml, '(?m)^  - id: (\S+)\r?$')).Count | Should -Be 3
            @([regex]::Matches($yaml, '(?m)^    level: (\S+)\r?$') | ForEach-Object { $_.Groups[1].Value }) | Should -Be @('pr', 'test-place', 'release')
            @([regex]::Matches($yaml, '(?m)^    check: (\S+)\r?$') | ForEach-Object { $_.Groups[1].Value }) | Should -Be @('ci', 'anim-perms', 'players:s5')
            @([regex]::Matches($text, '(?m)^- \[ \] Acceptance: .*`acceptance/checks\.json`.*deleted\.$')).Count | Should -Be 1
        }
        It 'accepts all published live check headings in Sortie task bodies' {
            $task = "## Acceptance criteria`n`n- AC-1: the check passes.`n`n## Baseline`n`nNot applicable."
            Get-IssueBodyLoopGaps -Body $task | Should -Be 'live-checks'
            $old = [regex]::Unescape('Live \u0053tudio runs')
            foreach ($heading in @('Live checks', 'Live runs', $old)) {
                Get-IssueBodyLoopGaps -Body "$task`n`n## $heading`n`n0." | Should -BeNullOrEmpty
            }
        }
        It "a defect filed before the rule's cutoff is not asked for the section" {
            @(Get-IssueBodyGaps -Issue (New-Task @('type:defect') $script:Ms '' '2026-08-01T00:00:00Z')).Count | Should -Be 0
        }
        It "a non-defect needs no section, only the milestone" {
            @(Get-IssueBodyGaps -Issue (New-Task @('type:process'))) | Should -Be @('milestone')
        }
        It "legacy no-roadmap stands in for the milestone before the UTC cutoff" {
            @(Get-IssueBodyGaps -Issue (New-Task @('type:process', 'no-roadmap'))).Count | Should -Be 0
        }
        It "no-roadmap does not replace a milestone with creation date '<Created>'" -ForEach @(
            @{ Created = '2026-11-04T00:00:00Z' }
            @{ Created = '2026-11-05T00:00:00Z' }
            @{ Created = '2026-11-04T07:00:00+07:00' }
            @{ Created = '' }
            @{ Created = 'invalid' }
        ) {
            @(Get-IssueBodyGaps -Issue (New-Task @('type:process', 'no-roadmap') $null '' $Created)) | Should -Be @('milestone')
        }
        It "the final second before the cutoff retains its legacy exemption" {
            @(Get-IssueBodyGaps -Issue (New-Task @('no-roadmap') $null '' '2026-11-03T23:59:59Z')).Count | Should -Be 0
        }
        It "a post-cutoff milestone satisfies the shared requirement" {
            @(Get-IssueBodyGaps -Issue (New-Task @('no-roadmap') $script:Ms '' '2026-11-04T00:00:00Z')).Count | Should -Be 0
        }
        It "a label that merely contains no-roadmap does not" {
            @(Get-IssueBodyGaps -Issue (New-Task @('x-no-roadmap'))) | Should -Be @('milestone')
        }
        It "every gap id has a human line" {
            foreach ($id in @('neighbor-cases', 'milestone')) { Format-IssueBodyGaps -Gaps @($id) | Should -Not -BeNullOrEmpty }
        }
    }

    Context "loop-scope requirements" {
        It "AC-1: both ids are entries of the one list, with a human line, and the PM-scope gaps do not include them" {
            foreach ($id in 'open-choice', 'post-merge-unmarked') {
                @($script:IssueBodyRequirements | Where-Object { $_.Id -eq $id -and $_.Scope -eq 'loop' }).Count | Should -Be 1
                Format-IssueBodyGaps -Gaps @($id) | Should -Not -BeNullOrEmpty
            }
            @(Get-IssueBodyGaps -Issue (New-Task @('type:process') $script:Ms "AC-1 or AC-2`n- AC-3 (live, after merge)")).Count | Should -Be 0
        }
        It "AC-2: <Name>" -ForEach @(
            @{ Name = 'open choice (EN)'; Body = "the choice between AC-1 and AC-2 is the owner's"; Want = @('open-choice') }
            @{ Name = 'open choice (AC-1 or AC-2)'; Body = "Do AC-1 or AC-2, one of them."; Want = @('open-choice') }
            @{ Name = 'decision written in the body'; Body = "AC-1 or AC-2.`nDecision: AC-2."; Want = @() }
            @{ Name = 'quoted example is not a choice'; Body = 'refuse "AC-1 or AC-2" and «the choice … is the owner''s»'; Want = @() }
            @{ Name = 'AC-1/AC-2 means both, not a choice'; Body = "- covered by AC-1/AC-2"; Want = @() }
            @{ Name = 'plain body'; Body = "- AC-1: it works"; Want = @() }
        ) {
            @(Get-IssueBodyLoopGaps -Body $Body) | Should -Be $Want
        }
        It "AC-3: <Name>" -ForEach @(
            @{ Name = 'unmarked post-merge item'; Body = "- AC-3 (live, after merge): it runs"; Want = @('post-merge-unmarked') }
            @{ Name = 'unmarked checkbox'; Body = "- [ ] check after merge"; Want = @('post-merge-unmarked') }
            @{ Name = 'marked as observation'; Body = "- AC-3 (observation, after merge): it runs"; Want = @() }
            @{ Name = 'marked with the EN mark'; Body = "- AC-3 (after merge): it runs (observation, does not hold the task)"; Want = @() }
            @{ Name = 'prose outside an AC item'; Body = "Rolled out after merge by the owner."; Want = @() }
        ) {
            @(Get-IssueBodyLoopGaps -Body $Body) | Should -Be $Want
        }
        It "the claim answer moves a status:next task to backlog with the comment; other statuses and ready bodies are left" {
            $bad = New-Task @('status:next') $null "- AC-3 (the choice between AC-1 and AC-2 is the owner's)"
            $r = Get-IssueBodyClaimRefusal -Issue $bad -Number 7 -Repo 'o/r'
            $r.Gaps | Should -Be @('open-choice')
            ($r.Calls[0] -join ' ') | Should -Be 'issue edit 7 --repo o/r --add-label status:backlog --remove-label status:next'
            ($r.Calls[1] -join ' ') | Should -Match 'Body not ready: '
            @((Get-IssueBodyClaimRefusal -Issue (New-Task @('status:in-progress') $null "- AC-3 (after merge)") -Number 7 -Repo 'o/r').FixCalls).Count | Should -Be 0
            @((Get-IssueBodyClaimRefusal -Issue (New-Task @('status:next') $null "- AC-3 (observation, after merge)") -Number 7 -Repo 'o/r').Calls).Count | Should -Be 0
        }
        It "an unmarked post-merge item is marked by the pass, the task stays queued, no second refusal" {
            $fence = '```'
            $body = "- AC-1: works`n- AC-5 (post-merge): live`n$fence`n- AC-9 after merge`n$fence"
            $r = Get-IssueBodyClaimRefusal -Issue (New-Task @('status:next') $null $body) -Number 7 -Repo 'o/r'
            $r.Gaps.Count | Should -Be 0
            @($r.Calls).Count | Should -Be 0
            ($r.FixCalls[0][0..4] -join ' ') | Should -Be 'issue edit 7 --repo o/r'
            $fixed = $r.FixCalls[0][6]
            $fixed | Should -Match 'AC-5 \(post-merge\): live \(observation, does not hold the task\)'
            $fixed | Should -Match '(?m)^- AC-9 after merge$'
            # The repaired body passes the gate on the next pass.
            @((Get-IssueBodyClaimRefusal -Issue (New-Task @('status:next') $null ($fixed -replace '(?m)^- AC-9 after merge$', '')) -Number 7 -Repo 'o/r').FixCalls).Count | Should -Be 0
        }
        It "a body with both gaps is marked and still goes to the PM for the choice" {
            $r = Get-IssueBodyClaimRefusal -Issue (New-Task @('status:next') $null "Do AC-1 or AC-2.`n- AC-3 (after merge)") -Number 7 -Repo 'o/r'
            $r.Gaps | Should -Be @('open-choice')
            @($r.FixCalls).Count | Should -Be 2
            ($r.Calls[1] -join ' ') | Should -Match 'Handed to the PM'
        }
    }

    Context "PM pass" {
        It "selects only status:next tasks with a gap" {
            $rows = @(
                (New-Task @('type:defect', 'status:next') $null '' '2026-10-03T08:00:00Z' 1),
                (New-Task @('type:defect', 'status:next') $script:Ms "Neighbouring cases: none" '2026-10-03T08:00:00Z' 2),
                (New-Task @('type:defect', 'status:backlog') $null '' '2026-10-03T08:00:00Z' 3),
                (New-Task @('type:process') $null '' '2026-10-03T08:00:00Z' 4)
            )
            @(Select-TriageNotReady -Issues $rows | ForEach-Object { $_.Number }) | Should -Be @(1)
        }
        It "AC-1: not-ready moves a queued task to backlog with the reason" {
            $plan = ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 5; decision = 'not-ready'; reason = 'no neighbouring cases' }) -Repo 'o/r' -Labels @('status:next', 'type:defect')
            $plan.Error | Should -BeNullOrEmpty
            ($plan.Calls[0] -join ' ') | Should -Match '--add-label status:backlog --remove-label status:next'
            ($plan.Calls[1] -join ' ') | Should -Match 'Body not ready: no neighbouring cases'
        }
        It "a backlog task with an open-choice body is not put back to next; a ready one is" {
            $d = [pscustomobject]@{ issue = 5; decision = 'next'; wave = 0; reason = 'the queue is empty' }
            $bad = New-Task @('status:backlog') $null "Do AC-1 or AC-2."
            $plan = ConvertTo-TriagePlan -Decision $d -Repo 'o/r' -Labels @('status:backlog') -Issue $bad
            $plan.Error | Should -Match 'body not ready'
            @($plan.Calls).Count | Should -Be 0
            $ok = New-Task @('status:backlog') $null "- AC-1: works"
            (ConvertTo-TriagePlan -Decision $d -Repo 'o/r' -Labels @('status:backlog') -Issue $ok).Error | Should -BeNullOrEmpty
        }
        It "not-ready is refused for a task that is not queued" {
            (ConvertTo-TriagePlan -Decision ([pscustomobject]@{ issue = 5; decision = 'not-ready'; reason = 'x' }) -Repo 'o/r' -Labels @('status:backlog')).Error | Should -Not -BeNullOrEmpty
        }
    }

    Context "divergence (AC-4)" {

        It "the shared file is dot-sourced by the PM pass" {
            (Get-Content -LiteralPath (Join-Path $script:Scripts 'lib\triage.ps1') -Raw) | Should -Match 'issue-body-requirements\.ps1'
        }

    }
}
