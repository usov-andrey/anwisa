# Pester regression for scripts/onboard.ps1 (ADR-007 Decision item 4 - one-command
# onboarding of a consumer repository into the zero-copy gate execution mechanism).
#
# Built in the framework from the start (gate-canon.md Rule 1 item 2): `Mock Invoke-Gh` stands
# in for `gh`, onboarding scenarios run in-process, no fake-gh PATH shim and no network
# call anywhere in this file. GenerateOnly also runs via the real CLI.

# scripts/onboard.ps1 declares `#Requires -Version 7` - hence this self-relaunch guard (a bare dot-source
# under Windows PowerShell 5.1 fails outright, and 5.1 also refuses to run a test file with its
# own `#Requires -Version 7` at all).
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pwsh7) {
        Write-Host "::error::pwsh (PowerShell 7) was not found on PATH - scripts/onboard.ps1 requires it (#Requires -Version 7, gate-canon.md Rule 1) and this test file cannot prove anything about it without pwsh 7 to run it under (skill dev-process 1.4)." -ForegroundColor Red
        exit 1
    }
    $proc = Start-Process -FilePath $pwsh7.Source -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath) -NoNewWindow -PassThru -Wait
    exit $proc.ExitCode
}

if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot "helpers\invoke-pester-selfrun.ps1")
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe "onboard.ps1" {

    BeforeAll {
        $script:CheckScript = Join-Path (Split-Path -Parent $PSScriptRoot) "onboard.ps1"

        # Dot-sourced, not invoked - the bottom-of-file guard keeps the top-level call from
        # running against real state on dot-source. -TargetRepo is Mandatory but is never bound
        # on a dot-source (no top-level call happens).
        . $script:CheckScript

        # Versions comfortably above the ADR-007 AC-1 floor (pwsh 7.0.0 / git 2.55.0 / gh
        # 2.96.0), for scenarios that are not themselves testing the floor.
        $script:GoodPwsh = "7.4.1"
        $script:GoodGit = "git version 2.55.0.windows.1"
        $script:GoodGh = "gh version 2.96.0 (2025-08-01)`nhttps://github.com/cli/cli/releases/tag/v2.96.0"
    }

    Context "Get-VersionFromString" {
        It "parses a plain semantic version" {
            Get-VersionFromString "7.4.1" | Should -Be ([version]"7.4.1")
        }
        It "parses the first x.y.z out of 'git version 2.55.0.windows.1'" {
            Get-VersionFromString "git version 2.55.0.windows.1" | Should -Be ([version]"2.55.0")
        }
        It "parses the first x.y.z out of a multi-line gh --version banner" {
            Get-VersionFromString $script:GoodGh | Should -Be ([version]"2.96.0")
        }
        It "returns null for empty or unparseable input" {
            Get-VersionFromString "" | Should -BeNullOrEmpty
            Get-VersionFromString "not a version" | Should -BeNullOrEmpty
        }
    }

    Context "Test-OnboardEnvironmentFloor (ADR-007 AC-1)" {
        It "passes when all three tools are at or above the floor" {
            $r = Test-OnboardEnvironmentFloor -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh -GhExe "gh"
            $r.Pass | Should -Be $true
            $r.Findings.Count | Should -Be 0
        }
        It "fails and names pwsh when pwsh is below 7.0.0" {
            $r = Test-OnboardEnvironmentFloor -PwshVersionOverride "5.1.19041" -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh -GhExe "gh"
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "pwsh"
        }
        It "fails and names git when git is below 2.55.0" {
            $r = Test-OnboardEnvironmentFloor -PwshVersionOverride $script:GoodPwsh -GitVersionOverride "git version 2.40.0.windows.1" -GhVersionOverride $script:GoodGh -GhExe "gh"
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "git 2\.55\.0\+ required"
        }
        It "fails and names gh when gh is below 2.96.0" {
            $r = Test-OnboardEnvironmentFloor -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride "gh version 2.50.0 (2025-01-01)" -GhExe "gh"
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "gh 2\.96\.0\+ required"
        }
        It "reports every failing tool, not only the first" {
            $r = Test-OnboardEnvironmentFloor -PwshVersionOverride "5.1.0" -GitVersionOverride "git version 2.10.0" -GhVersionOverride "gh version 2.0.0" -GhExe "gh"
            $r.Findings.Count | Should -Be 3
        }
    }

    Context "Test-OnboardNoForbiddenAutoMerge (AC-2 forbidden-actions half)" {
        It "does not throw on the real generated thin workflow" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "deadbeef" -SecretName "ANWISA_READ_PAT" -PrGateSet @("linked-issue", "pr-overlap")
            { Test-OnboardNoForbiddenAutoMerge -Content $content -Label "thin workflow" } | Should -Not -Throw
        }
        It "does not trip on the prohibition explained inside a YAML comment" {
            $content = "# do not add `gh pr merge --auto` here`nname: safe`n"
            { Test-OnboardNoForbiddenAutoMerge -Content $content -Label "test" } | Should -Not -Throw
        }
        It "throws when a real run step arms gh pr merge --auto" {
            $content = "jobs:`n  bump:`n    steps:`n      - run: gh pr merge 1 --auto`n"
            { Test-OnboardNoForbiddenAutoMerge -Content $content -Label "test" } | Should -Throw -ExpectedMessage "*forbidden auto-merge marker*"
        }
        It "throws when a real step sets allow_auto_merge" {
            $content = "jobs:`n  x:`n    steps:`n      - run: gh api -X PATCH repos/o/r -f allow_auto_merge=true`n"
            { Test-OnboardNoForbiddenAutoMerge -Content $content -Label "test" } | Should -Throw
        }
    }

    Context "GenerateOnly consumer artifacts" {
        BeforeAll {
            $consumer = Join-Path $TestDrive 'consumer'
            $manifestPath = Join-Path $consumer '.anwisa/factory.json'
            [IO.Directory]::CreateDirectory((Split-Path -Parent $manifestPath)) | Out-Null
            # A made-up pin, built at run time so it is no SHA literal; it names no commit.
            $pin = '0123456789' * 4
            $prGates = @('pr-body', 'linked-issue', 'pr-overlap', 'rule-answer-check', 'new-tests-check', 'verify-evidence')
            $manifest = [ordered]@{
                targetRepo = 'acme/widgets'
                anwisaRepo = 'usov-andrey/anwisa'
                pin = ('a' * 40)
                secretName = 'CONSUMER_ANWISA_PAT'
                ciHosts = [ordered]@{ runners = @([ordered]@{ repo = 'acme/widgets'; labels = @('self-hosted', 'linux', 'x64') }) }
                gateSets = [ordered]@{ prGates = $prGates; treeGates = @('hosted-runner-check') }
                maxPinAgeDays = 14
            }
            [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 30) + "`n")
            $pwsh = (Get-Process -Id $PID).Path

            # Exercise the public command with only production arguments, not the dot-sourced helper.
            $output = & $pwsh -NoProfile -File $script:CheckScript -GenerateOnly -TargetRepo acme/widgets -TargetPath $consumer -Pin $pin 2>&1
            $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
            $workflowPath = Join-Path $consumer '.github/workflows/anwisa-gates.yml'
            $bodyWorkflowPath = Join-Path $consumer '.github/workflows/pr-body.yml'
            $workflow = [IO.File]::ReadAllText($workflowPath)
            $bodyWorkflow = [IO.File]::ReadAllText($bodyWorkflowPath)
            $jobs = $workflow -split '(?=\r?\n  \S[^\r\n]*:\r?\n)'
        }
        It "selects the canonical new-tests-check from the manifest and regenerates deterministically" {
            $workflow | Should -Match 'types: \[opened, edited, reopened, synchronize\]'
            $job = @($jobs | Where-Object { $_ -match '^\s*new-tests-check:' })
            $job.Count | Should -Be 1
            $job[0] | Should -Match 'repository: usov-andrey/anwisa'
            $job[0] | Should -Match "ref: $pin"
            $job[0] | Should -Match 'path: anwisa-canon'
            $job[0].Contains('pwsh ./anwisa-canon/scripts/new-tests-check.ps1 -PRNumber "${{ github.event.pull_request.number }}" -Repo "${{ github.repository }}"') | Should -Be $true
            $job[0] | Should -Match '-Context new-tests-check -State "\$state"'
            foreach ($gate in @($prGates | Where-Object { $_ -ne 'pr-body' }) + @('hosted-runner-check')) {
                $workflow | Should -Match "(?m)^  ${gate}:$"
            }
            $workflow | Should -Not -Match '(?m)^  pr-body:$'
            $bodyWorkflow | Should -Match 'scripts/pr-body-check\.ps1 -PRNumber \$env:PR_NUMBER -Repo \$env:GITHUB_REPOSITORY -ConsumerCI'
            ([regex]::Matches($bodyWorkflow, 'uses: actions/checkout@')).Count | Should -Be 1
            $bodyWorkflow | Should -Not -Match 'path: consumer|fetch-depth:\s*0'
            $bodyWorkflow | Should -Match '(?m)^  issue_comment:\r?\n    types: \[created, edited, deleted\]'
            $bodyWorkflow | Should -Match 'github\.event\.issue\.pull_request'
            $manifest.pin = $pin
            [IO.File]::ReadAllText($manifestPath) | Should -BeExactly (($manifest | ConvertTo-Json -Depth 30) + "`n")

            $paths = @($manifestPath, $workflowPath, $bodyWorkflowPath)
            $before = @($paths | ForEach-Object { [Convert]::ToBase64String([IO.File]::ReadAllBytes($_)) })
            $output = & $pwsh -NoProfile -File $script:CheckScript -GenerateOnly -TargetRepo acme/widgets -TargetPath $consumer -Pin $pin 2>&1
            $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
            for ($i = 0; $i -lt $paths.Count; $i++) {
                [Convert]::ToBase64String([IO.File]::ReadAllBytes($paths[$i])) | Should -BeExactly $before[$i]
            }
            # No runner carries `gates`: the jobs keep the first runner's own labels.
            $workflow | Should -Match 'runs-on: \[self-hosted, linux, x64\]'
        }

        It "puts every gate job on the gates lane alone when any runner carries gates" {
            # The golden layout: verify runners listed first with the base labels, the gates
            # runner last. A gate job must never match a verify runner and queue behind it.
            $consumer = Join-Path $TestDrive 'lanes'
            $manifestPath = Join-Path $consumer '.anwisa/factory.json'
            [IO.Directory]::CreateDirectory((Split-Path -Parent $manifestPath)) | Out-Null
            $manifest = [ordered]@{
                targetRepo = 'acme/widgets'
                anwisaRepo = 'usov-andrey/anwisa'
                pin = ('a' * 40)
                secretName = 'S'
                ciHosts = [ordered]@{ runners = @(
                    [ordered]@{ name = 'verify-1'; repo = 'acme/widgets'; labels = @('self-hosted', 'Linux', 'X64') },
                    [ordered]@{ name = 'verify-2'; repo = 'acme/widgets'; labels = @('self-hosted', 'Linux', 'X64') },
                    [ordered]@{ name = 'gates-1'; repo = 'acme/widgets'; labels = @('gates') }) }
                gateSets = [ordered]@{ prGates = @('pr-body', 'linked-issue', 'new-tests-check'); treeGates = @('hosted-runner-check') }
                maxPinAgeDays = 14
            }
            [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 30) + "`n")
            $pwsh = (Get-Process -Id $PID).Path
            $output = & $pwsh -NoProfile -File $script:CheckScript -GenerateOnly -TargetRepo acme/widgets -TargetPath $consumer -Pin ('b' * 40) 2>&1
            $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
            foreach ($name in @('anwisa-gates.yml', 'pr-body.yml')) {
                $runsOn = @([regex]::Matches([IO.File]::ReadAllText((Join-Path $consumer ".github/workflows/$name")), '(?m)^\s*runs-on:\s*(.+?)\s*$') | ForEach-Object { $_.Groups[1].Value })
                $runsOn.Count | Should -BeGreaterThan 0 -Because $name
                $runsOn | Sort-Object -Unique | Should -BeExactly '[gates]' -Because $name
            }
        }
        It "serializes body and comment verdicts without canceling push runs or changing tree gates" {
            $group = "  group: `${{ github.workflow }}-`${{ github.event.pull_request.number }}-`${{ github.event.action == 'edited' && !github.event.changes.base && format('edited-{0}', github.event.pull_request.head.sha) || github.run_id }}"
            $bodyGroup = '  group: ${{ github.workflow }}-${{ github.event.pull_request.number || github.event.issue.number }}'
            foreach ($text in @($workflow, $bodyWorkflow)) {
                @([regex]::Matches($text, '(?m)^\s*concurrency:')).Count | Should -Be 1
            }
            $workflow | Should -Match ('(?m)^concurrency:\n' + [regex]::Escape($group) + '\n  cancel-in-progress: true$')
            $bodyWorkflow | Should -Match ('(?m)^concurrency:\n' + [regex]::Escape($bodyGroup) + '\n  cancel-in-progress: false\n  queue: max$')
            # A body edit skips the tree jobs and still runs every gate that reads PR data.
            $treeIf = "    if: `${{ !(github.event.action == 'edited' && !github.event.changes.base) }}"
            $dataIf = '    if: ${{ !failure() && !cancelled() }}'
            foreach ($gate in @('environment-contract', 'hosted-runner-check')) {
                $gateJob = @($jobs | Where-Object { $_ -match "^\s*${gate}:" })
                @($gateJob[0] -split '\n' | Where-Object { $_ -match '^    if:' }) | Should -Be @($treeIf)
            }
            foreach ($gate in @($prGates | Where-Object { $_ -ne 'pr-body' })) {
                $gateJob = @($jobs | Where-Object { $_ -match "^\s*${gate}:" })
                @($gateJob[0] -split '\n' | Where-Object { $_ -match '^    if:' }) | Should -Be @($dataIf)
                $gateJob[0] | Should -Match '(?m)^    needs: environment-contract$'
            }
        }
    }

    Context "GenerateOnly consumer-owned workflows" {
        BeforeAll {
            $script:Pwsh = (Get-Process -Id $PID).Path
            $script:OldPin = 'a' * 40
            $script:NewPin = '0123456789' * 4
            # A game consumer's shape: own trigger, own gate step, a second checkout with its own SHA.
            # One CRLF line proves line endings stay as the consumer wrote them. A pin reference is
            # the manifest pin's exact text, wherever it stands; the inline comment, the other
            # checkout and the script data of a `run: |` block hold different SHAs that stay.
            $script:OwnedLines = @(
                "# Consumer PR-body gates; shared policy lives in .anwisa/factory.json.`r`n",
                "name: pr-body`n", "on:`n", "  pull_request:`n", "    types: [opened, edited, reopened, synchronize]`n",
                "  issue_comment:`n", "    types: [created]`n", "jobs:`n", "  pr-body:`n", "    runs-on: [gates]`n", "    steps:`n",
                "      - name: checkout tools`n", "        uses: actions/checkout@v5`n", "        with:`n",
                "          repository: acme/tools`n", "          ref: $('d' * 40)`n",
                "      - name: checkout anwisa@pin`n", "        uses: actions/checkout@v5`n", "        with:`n",
                "          repository: usov-andrey/anwisa`n", "          # the pin the channel moves`n",
                "          ref: $script:OldPin # previous reviewed commit $('e' * 40)`n", "          path: anwisa-canon`n",
                "      - uses: usov-andrey/anwisa/.github/actions/setup@$script:OldPin`n",
                "      - name: area share`n", "        run: pwsh -NoProfile -File scripts/area-share-check.ps1`n",
                "      - name: own script data`n", "        run: |`n", "          cat <<'EOF'`n",
                "          repository: usov-andrey/anwisa`n", "          ref: $('f' * 40)`n",
                "`n", "          EOF`n", "        shell: bash`n")
            $script:PinLines = @(21, 23)
            function New-OwnedConsumer([string]$Name, [object[]]$Owned, [string[]]$PrGates = @('pr-body', 'linked-issue')) {
                $root = Join-Path $TestDrive $Name
                [IO.Directory]::CreateDirectory((Join-Path $root '.anwisa')) | Out-Null
                [IO.Directory]::CreateDirectory((Join-Path $root '.github/workflows')) | Out-Null
                $manifest = [ordered]@{
                    targetRepo = 'acme/widgets'; anwisaRepo = 'usov-andrey/anwisa'; pin = $script:OldPin; secretName = 'S'
                    ciHosts = [ordered]@{ runners = @([ordered]@{ repo = 'acme/widgets'; labels = @('gates') }) }
                    gateSets = [ordered]@{ prGates = $PrGates; treeGates = @('hosted-runner-check') }
                    maxPinAgeDays = 14
                }
                if ($null -ne $Owned) { $manifest.ownedWorkflows = $Owned }
                [IO.File]::WriteAllText((Join-Path $root '.anwisa/factory.json'), ($manifest | ConvertTo-Json -Depth 30) + "`n")
                [IO.File]::WriteAllText((Join-Path $root '.github/workflows/pr-body.yml'), (-join $script:OwnedLines))
                return $root
            }
            function Invoke-Generate([string]$Root, [string]$Script = $script:CheckScript) {
                $out = & $script:Pwsh -NoProfile -File $Script -GenerateOnly -TargetRepo acme/widgets -AnwisaRepo usov-andrey/anwisa -TargetPath $Root -Pin $script:NewPin 2>&1
                return [pscustomobject]@{ Exit = $LASTEXITCODE; Output = ($out -join "`n") }
            }
        }

        It 'rejects pin delivery without the existing fast tree gate' {
            $root = New-OwnedConsumer 'empty-tree' $null @('linked-issue')
            $path = Join-Path $root '.anwisa/factory.json'
            $manifest = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $manifest.gateSets.treeGates = @()
            $before = $manifest | ConvertTo-Json -Depth 30
            [IO.File]::WriteAllText($path, $before)
            $r = Invoke-Generate $root
            $r.Exit | Should -Not -Be 0
            $r.Output | Should -Match 'requires hosted-runner-check in'
            $r.Output | Should -Match 'gateSets.treeGates'
            [IO.File]::ReadAllText($path) | Should -BeExactly $before
            Test-Path (Join-Path $root 'AGENTS.md') | Should -BeFalse
            Test-Path (Join-Path $root '.anwisa/baselines/comment-language.json') | Should -BeFalse
        }

        It 'blocks a pre-language owned gate until it can enforce policy, then updates only its pin' {
            $root = New-OwnedConsumer 'owned-tree' $null
            $out = & $script:Pwsh -NoProfile -File $script:CheckScript -GenerateOnly -TargetRepo acme/widgets -TargetPath $root -Pin $script:OldPin 2>&1
            $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
            $path = Join-Path $root '.anwisa/factory.json'
            $manifest = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $manifest | Add-Member -NotePropertyName ownedWorkflows -NotePropertyValue @('.github/workflows/anwisa-gates.yml')
            $before = $manifest | ConvertTo-Json -Depth 30
            [IO.File]::WriteAllText($path, $before)
            $workflow = Join-Path $root '.github/workflows/anwisa-gates.yml'
            $compatible = "# Consumer-owned workflow`r`n" + [IO.File]::ReadAllText($workflow)
            $compatible += "      - run: echo consumer-owned step`n"
            $old = $compatible -creplace '(?ms)^        with:\n          # The PR merge tree.*?fetch-depth: 2\n', ''
            [IO.File]::WriteAllText($workflow, $old)
            Remove-Item -LiteralPath (Join-Path $root 'AGENTS.md'), (Join-Path $root '.anwisa/baselines/comment-language.json')
            $r = Invoke-Generate $root
            $r.Exit | Should -Not -Be 0
            $r.Output | Should -Match 'ownedWorkflows: .*anwisa-gates.yml is missing the language gate contract'
            [IO.File]::ReadAllText($workflow) | Should -BeExactly $old
            [IO.File]::ReadAllText($path) | Should -BeExactly $before
            Test-Path (Join-Path $root '.anwisa/baselines/comment-language.json') | Should -BeFalse

            [IO.File]::WriteAllText($workflow, $compatible)
            $r = Invoke-Generate $root
            $r.Exit | Should -Be 0 -Because $r.Output
            [IO.File]::ReadAllText($workflow) | Should -BeExactly $compatible.Replace($script:OldPin, $script:NewPin)
            (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).pin | Should -BeExactly $script:NewPin
            Test-Path (Join-Path $root '.anwisa/baselines/comment-language.json') | Should -BeTrue
        }

        It 'accepts checkout-free owned gates, says where the language check runs, and updates only their pin' {
            $root = New-OwnedConsumer 'checkout-free' @('.github/workflows/anwisa-gates.yml') @('linked-issue')
            # Made-up shape: every job runs one staged gate that downloads its pinned files.
            $template = @'
name: anwisa-gates
# A trusted script stages the PR files and the pinned anwisa files; no job checks out a repository.
on:
  pull_request:
    types: [opened, edited, reopened, synchronize]
permissions:
  contents: read
  statuses: write
# anwisa pin: __PIN__
jobs:
  environment-contract:
    runs-on: [gates]
    steps:
      - &gate
        name: staged gate
        shell: bash
        run: python3 -I trusted-gate.py "$GITHUB_JOB"
  linked-issue:
    needs: environment-contract
    runs-on: [gates]
    steps:
      - *gate
  hosted-runner-check:
    needs: environment-contract
    if: ${{ !(github.event.action == 'edited' && !github.event.changes.base) }}
    runs-on: [gates]
    steps:
      - *gate
'@
            $workflow = Join-Path $root '.github/workflows/anwisa-gates.yml'
            $path = Join-Path $root '.anwisa/factory.json'
            $before = [IO.File]::ReadAllText($path)
            # The hosted-runner-check job is last: its steps end the template.
            $tail = '      - *gate'
            $head = $template.Substring(0, $template.LastIndexOf($tail))
            $gateRun = "        shell: bash`n        run: python3 -I trusted-gate.py `"`$GITHUB_JOB`""
            $toolOnly = 'hosted-runner-check is missing or reorders checkout, gate or verdict steps'
            $broken = @(
                @{ Reason = 'must run for tree changes and fail on violations'
                    Text = $template.Replace("  hosted-runner-check:`n    needs: environment-contract`n", "  hosted-runner-check:`n    needs: environment-contract`n    continue-on-error: true`n") }
                @{ Reason = 'must run for tree changes and fail on violations'
                    Text = $template.Replace("    if: `${{ !(github.event.action == 'edited' && !github.event.changes.base) }}`n", '') }
                @{ Reason = 'pull_request trigger does not match'; Text = $template.Replace('opened, edited, ', 'opened, ') }
                @{ Reason = 'step has continue-on-error or if'
                    Text = $head + "      - name: staged gate`n        continue-on-error: true`n" + $gateRun }
                @{ Reason = 'step has continue-on-error or if'; Text = $head + "      - name: staged gate`n        if: always()`n" + $gateRun }
                @{ Reason = 'no hosted-runner-check step runs the gate'; Text = $head + '      - run: exit 0' }
                @{ Reason = 'discards the exit code'; Text = $head + "      - name: staged gate`n" + $gateRun + ' || true' }
                # A checkout in any case, a local action or a fetch leaves only the generated shape.
                @{ Reason = $toolOnly; Text = $head + "      - uses: Actions/Checkout@v5`n" + $tail }
                @{ Reason = $toolOnly; Text = $head + "      - uses: ./.github/actions/stage`n" + $tail }
                @{ Reason = $toolOnly; Text = $head + "      - run: git -C tree fetch --depth=1 origin `"`$GITHUB_SHA`"`n" + $tail }
            )
            foreach ($case in $broken) {
                $case.Text | Should -Not -BeExactly $template
                [IO.File]::WriteAllText($workflow, $case.Text.Replace('__PIN__', $script:OldPin))
                $r = Invoke-Generate $root
                $r.Exit | Should -Not -Be 0 -Because $case.Reason
                $r.Output | Should -Match 'ownedWorkflows: .*anwisa-gates.yml is missing the language gate contract'
                $r.Output | Should -Match ([regex]::Escape($case.Reason))
                [IO.File]::ReadAllText($path) | Should -BeExactly $before
            }
            $owned = $template.Replace('__PIN__', $script:OldPin)
            [IO.File]::WriteAllText($workflow, $owned)
            $r = Invoke-Generate $root
            $r.Exit | Should -Be 0 -Because $r.Output
            $r.Output | Should -Match 'runs checkout-free gates'
            $r.Output | Should -Match 'consumer-language\.py check'
            $r.Output | Should -Match 'scripts/onboard/checkout-free-files\.json'
            [IO.File]::ReadAllText($workflow) | Should -BeExactly $template.Replace('__PIN__', $script:NewPin)
            (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).pin | Should -BeExactly $script:NewPin
            Test-Path (Join-Path $root '.anwisa/baselines/comment-language.json') | Should -BeTrue
        }

        It 'moves only the pin of a manifest without gateSets and states why' {
            $root = Join-Path $TestDrive 'library'
            [IO.Directory]::CreateDirectory((Join-Path $root '.anwisa')) | Out-Null
            [IO.Directory]::CreateDirectory((Join-Path $root '.github/workflows')) | Out-Null
            $manifest = [ordered]@{
                schemaVersion = 2; targetRepo = 'acme/widgets'; anwisaRepo = 'usov-andrey/anwisa'; pin = $script:OldPin
                ciHosts = [ordered]@{ runners = @([ordered]@{ repo = 'acme/widgets'; labels = @('gates') }) }
                maxPinAgeDays = 14
            }
            $path = Join-Path $root '.anwisa/factory.json'
            # The consumer's own formatting, which ConvertTo-Json would not reproduce, with a BOM.
            $original = ($manifest | ConvertTo-Json -Depth 30 -Compress).Replace(',"', ",`n  `"") + "`n"
            [IO.File]::WriteAllText($path, $original, [Text.UTF8Encoding]::new($true))
            $verify = Join-Path $root '.github/workflows/verify.yml'
            [IO.File]::WriteAllText($verify, "name: verify`non: pull_request`njobs:`n  verify:`n    runs-on: ubuntu-latest`n    steps:`n      - run: pwsh -NoProfile -File scripts/verify.ps1`n")
            $r = Invoke-Generate $root
            $r.Exit | Should -Be 0 -Because $r.Output
            $r.Output | Should -Match 'has no gateSets; no gate workflow is generated and the language baseline is skipped'
            [IO.File]::ReadAllText($path) | Should -BeExactly $original.Replace($script:OldPin, $script:NewPin)
            -join ([IO.File]::ReadAllBytes($path)[0..2] | ForEach-Object { '{0:X2}' -f $_ }) | Should -BeExactly 'EFBBBF'
            $after = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $after.pin | Should -BeExactly $script:NewPin
            $after.PSObject.Properties.Name | Should -Not -Contain 'gateSets'
            @(Get-ChildItem -LiteralPath (Join-Path $root '.github/workflows') -Name) | Should -Be @('verify.yml')
            Test-Path (Join-Path $root '.anwisa/baselines') | Should -BeFalse

            $after | Add-Member -NotePropertyName ownedWorkflows -NotePropertyValue @('.github/workflows/anwisa-gates.yml')
            $owned = ($after | ConvertTo-Json -Depth 30) + "`n"
            [IO.File]::WriteAllText($path, $owned)
            [IO.File]::WriteAllText((Join-Path $root '.github/workflows/anwisa-gates.yml'), "# pin $script:NewPin`n")
            $r = Invoke-Generate $root
            $r.Exit | Should -Not -Be 0
            $r.Output | Should -Match 'ownedWorkflows: no generated workflow'
            [IO.File]::ReadAllText($path) | Should -BeExactly $owned
        }

        It 'refuses to move only the pin of a manifest without gateSets that still has generated gates' {
            # A game whose gateSets were dropped: its generated gates would stay on the old pin.
            $root = Join-Path $TestDrive 'dropped-gates'
            [IO.Directory]::CreateDirectory((Join-Path $root '.anwisa')) | Out-Null
            [IO.Directory]::CreateDirectory((Join-Path $root '.github/workflows')) | Out-Null
            $manifest = [ordered]@{
                schemaVersion = 2; targetRepo = 'acme/widgets'; anwisaRepo = 'usov-andrey/anwisa'; pin = $script:OldPin
                ciHosts = [ordered]@{ runners = @([ordered]@{ repo = 'acme/widgets'; labels = @('gates') }) }
                maxPinAgeDays = 14
            }
            $path = Join-Path $root '.anwisa/factory.json'
            $before = ($manifest | ConvertTo-Json -Depth 30) + "`n"
            [IO.File]::WriteAllText($path, $before)
            $gates = Join-Path $root '.github/workflows/anwisa-gates.yml'
            $generated = "name: anwisa-gates`n# Generated by anwisa's scripts/onboard.ps1 (ADR-007 Decision item 4).`n# ref: $script:OldPin`n"
            [IO.File]::WriteAllText($gates, $generated)
            $r = Invoke-Generate $root
            $r.Exit | Should -Not -Be 0
            $r.Output | Should -Match ([regex]::Escape('pin generation: .github/workflows/anwisa-gates.yml is a generated gate workflow, but .anwisa/factory.json has no gateSets'))
            $r.Output | Should -Match 'a generated gate workflow without gateSets'
            [IO.File]::ReadAllText($path) | Should -BeExactly $before
            [IO.File]::ReadAllText($gates) | Should -BeExactly $generated
        }

        It "AC-1: changes only the anwisa pin references of a declared file" {
            $root = New-OwnedConsumer 'owned' @('.github/workflows/pr-body.yml')
            $r = Invoke-Generate $root
            $r.Exit | Should -Be 0 -Because $r.Output
            $source = [regex]::Split((-join $script:OwnedLines), '(?<=\n)')
            $after = [regex]::Split([IO.File]::ReadAllText((Join-Path $root '.github/workflows/pr-body.yml')), '(?<=\n)')
            $after.Count | Should -Be $source.Count
            for ($i = 0; $i -lt $source.Count; $i++) {
                $expected = if ($script:PinLines -contains $i) { $source[$i].Replace($script:OldPin, $script:NewPin) } else { $source[$i] }
                $after[$i] | Should -BeExactly $expected -Because "line $($i + 1)"
            }
            $after[$script:PinLines] | Should -Not -Match $script:OldPin
            # The undeclared workflow is still generated; the declaration survives with the new pin.
            [IO.File]::ReadAllText((Join-Path $root '.github/workflows/anwisa-gates.yml')) | Should -Match "ref: $script:NewPin"
            $manifest = Get-Content -LiteralPath (Join-Path $root '.anwisa/factory.json') -Raw | ConvertFrom-Json
            $manifest.pin | Should -Be $script:NewPin
            @($manifest.ownedWorkflows) | Should -Be @('.github/workflows/pr-body.yml')
        }

        It "AC-4: a declared file whose pin references match the manifest regenerates without drift" {
            $root = New-OwnedConsumer 'current' @('.github/workflows/pr-body.yml')
            (Invoke-Generate $root).Exit | Should -Be 0
            $paths = @('.anwisa/factory.json', '.github/workflows/pr-body.yml', '.github/workflows/anwisa-gates.yml') | ForEach-Object { Join-Path $root $_ }
            $before = @($paths | ForEach-Object { [Convert]::ToBase64String([IO.File]::ReadAllBytes($_)) })
            $r = Invoke-Generate $root
            $r.Exit | Should -Be 0 -Because $r.Output
            for ($i = 0; $i -lt $paths.Count; $i++) {
                [Convert]::ToBase64String([IO.File]::ReadAllBytes($paths[$i])) | Should -BeExactly $before[$i] -Because $paths[$i]
            }
        }

        It "preserves PAT gate generation from before App access" {
            # The generator from before App access (release 8e45e76762b3), baked as the two files
            # this test runs: scripts/onboard.ps1 and scripts/onboard/pr-body.yml. A repository
            # that starts from one fresh commit holds no older commit to read them from.
            $archive = Join-Path $PSScriptRoot 'fixtures/onboard-before-app-access.tar'
            $before = Join-Path $TestDrive 'before-supplier'
            [IO.Directory]::CreateDirectory($before) | Out-Null
            & tar -x -f $archive -C $before
            $LASTEXITCODE | Should -Be 0
            $supplier = Join-Path $before 'scripts'
            $old = New-OwnedConsumer 'undeclared-before' $null
            $new = New-OwnedConsumer 'undeclared-after' $null
            $baseline = Invoke-Generate $old (Join-Path $supplier 'onboard.ps1')
            $baseline.Exit | Should -Be 0 -Because $baseline.Output
            $r = Invoke-Generate $new
            $r.Exit | Should -Be 0 -Because $r.Output
            $path = '.github/workflows/anwisa-gates.yml'
            # The tree job has its own language-policy rollout coverage. The PAT
            # environment and PR jobs must still render exactly as before App access.
            $treeJob = '(?ms)^  hosted-runner-check:\n.*\z'
            $expected = [IO.File]::ReadAllText((Join-Path $old $path)) -creplace $treeJob, ''
            ([IO.File]::ReadAllText((Join-Path $new $path)) -creplace $treeJob, '') | Should -BeExactly $expected -Because $path
            [IO.File]::ReadAllText((Join-Path $new $path)) | Should -Match '(?s)hosted-runner-check:.*?token: \$\{\{ secrets\.S \}\}'
            [IO.File]::ReadAllText((Join-Path $new '.github/workflows/pr-body.yml')) | Should -Not -Match 'area-share-check'
        }

        It "every App job mints a scoped read token before checkout and local steps" {
            $root = New-OwnedConsumer 'app-generated' $null
            $manifestPath = Join-Path $root '.anwisa/factory.json'
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            $manifest.anwisaRepo = 'tools-owner/supplier'
            $manifest.secretName = 'FIXTURE_READ_PAT'
            $manifest | Add-Member anwisaAccess @{
                mode = 'app'; appIdVariable = 'FIXTURE_APP_ID'; privateKeySecret = 'FIXTURE_APP_KEY'
                readRepositories = @('tools-owner/SUPPLIER', 'tools-owner/private-kit')
            }
            [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 30))
            $actionDir = Join-Path $root '.github/actions/runner-toolchain'
            [IO.Directory]::CreateDirectory($actionDir) | Out-Null
            [IO.File]::WriteAllText((Join-Path $actionDir 'action.yml'), 'name: fixture toolchain')

            $output = & $script:Pwsh -NoProfile -File $script:CheckScript -GenerateOnly -TargetRepo acme/widgets -AnwisaRepo tools-owner/supplier -TargetPath $root -Pin $script:NewPin 2>&1
            $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
            $gates = [IO.File]::ReadAllText((Join-Path $root '.github/workflows/anwisa-gates.yml'))
            $body = [IO.File]::ReadAllText((Join-Path $root '.github/workflows/pr-body.yml'))
            $jobs = @([regex]::Matches("$gates`n$body", '(?ms)^    steps:\n.*?(?=^\S|^  \S|\z)').Value)
            $jobs.Count | Should -Be 4
            $gates | Should -Match 'uses: \./\.github/actions/runner-toolchain'
            foreach ($job in $jobs) {
                $job | Should -Match '\A    steps:\n      - name: mint anwisa read token\n'
                ([regex]::Matches($job, 'uses: actions/create-github-app-token@[a-f0-9]{40}\b')).Count | Should -Be 1
                $job | Should -Match 'app-id: \$\{\{ vars\.FIXTURE_APP_ID \}\}'
                $job | Should -Match 'private-key: \$\{\{ secrets\.FIXTURE_APP_KEY \}\}'
                $job | Should -Match '(?m)^          permission-contents: read$'
                $job | Should -Match "(?m)^          owner: 'tools-owner'$"
                $job | Should -Match "(?m)^          repositories: 'supplier,private-kit'$"
                $job | Should -Match '(?s)checkout anwisa@pin.*?token: \$\{\{ steps\.anwisa-read-token\.outputs\.token \}\}'
                $job | Should -Not -Match 'secrets\.FIXTURE_READ_PAT|__SECRET_NAME__'
            }
        }

        It "AC-3: <Case> fails naming the entry and keeps the manifest pin" -TestCases @(
            @{ Case = 'an unknown file name'; Owned = @('.github/workflows/verify.yml'); Gates = @('pr-body', 'linked-issue'); Name = '.github/workflows/verify.yml'; Remove = $false }
            @{ Case = 'a workflow this manifest does not generate'; Owned = @('.github/workflows/pr-body.yml'); Gates = @('linked-issue'); Name = '.github/workflows/pr-body.yml'; Remove = $false }
            @{ Case = 'a declared file missing from the checkout'; Owned = @('.github/workflows/anwisa-gates.yml'); Gates = @('pr-body', 'linked-issue'); Name = '.github/workflows/anwisa-gates.yml'; Remove = $false }
            @{ Case = 'a declared file without the manifest pin'; Owned = @('.github/workflows/pr-body.yml'); Gates = @('pr-body', 'linked-issue'); Name = '.github/workflows/pr-body.yml'; Remove = $true }
        ) {
            param($Case, $Owned, $Gates, $Name, $Remove)
            $root = New-OwnedConsumer ('bad-' + [guid]::NewGuid().ToString('N')) $Owned $Gates
            $bodyPath = Join-Path $root '.github/workflows/pr-body.yml'
            # A different SHA is not a pin reference.
            if ($Remove) { [IO.File]::WriteAllText($bodyPath, (-join $script:OwnedLines).Replace($script:OldPin, 'c' * 40)) }
            $manifestBefore = [IO.File]::ReadAllText((Join-Path $root '.anwisa/factory.json'))
            $r = Invoke-Generate $root
            $r.Exit | Should -Not -Be 0
            $r.Output | Should -Match ([regex]::Escape("ownedWorkflows: '$Name'"))
            [IO.File]::ReadAllText((Join-Path $root '.anwisa/factory.json')) | Should -BeExactly $manifestBefore
        }
    }

    Context "New-ThinWorkflowContent" {
        It "wires exactly the requested PR gates, plus environment-contract" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "ANWISA_READ_PAT" -PrGateSet @("linked-issue", "pr-overlap")
            $content | Should -Match "environment-contract:"
            $content | Should -Match "linked-issue:"
            $content | Should -Match "pr-overlap:"
            $content | Should -Not -Match "rule-answer-check:"
            $content | Should -Not -Match "review-required:"
        }
        # The consumer's verify-line-sha copy is replaced by verify-evidence-check.
        It "wires verify-evidence with -AllowMissing and no other gate with it" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("linked-issue", "verify-evidence")
            $content | Should -Match "verify-evidence:"
            $content | Should -Match "scripts/verify-evidence-check\.ps1 -PRNumber [^\n]* -AllowMissing"
            ([regex]::Matches($content, "-AllowMissing")).Count | Should -Be 1
        }
        # The runner git floor is the Ubuntu 24.04 apt git, not the onboarding machine's 2.55.0.
        It "gives the runner its own git floor 2.43.0, separate from the onboarding floor" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("linked-issue")
            $content | Should -Match "git floor \(2\.43\.0\)"
            $content | Should -Match "git 2\.43\.0\+ required"
            $content | Should -Match "git 2\.43\.0\+ / gh"
            $content | Should -Not -Match "2\.55\.0"
            $script:OnboardFloor.git | Should -Be ([version]"2.55.0")
        }
        It "bakes the pin and the secret name into the checkout step" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "MY_SECRET" -PrGateSet @("linked-issue")
            $content | Should -Match "ref: cafef00d"
            $content.Contains('${{ secrets.MY_SECRET }}') | Should -Be $true
        }
        It "throws on an unknown gate id instead of silently skipping it" {
            { New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("not-a-real-gate") } | Should -Throw
        }
        It "publishes each gate's verdict under its own context name" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("pr-overlap")
            $content | Should -Match "-Context pr-overlap"
        }
        # publish-ci-status.ps1 defaults -Repo from `git remote get-url
        # origin` under ITS OWN location - which, after the generated checkout step, is the
        # anwisa-canon checkout, not the consumer. Every publish call must pass -Repo explicitly.
        It "passes -Repo to every publish-ci-status.ps1 call" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("linked-issue", "pr-overlap")
            $publishLines = @($content -split "`n" | Where-Object { $_ -match "publish-ci-status\.ps1" })
            $publishLines.Count | Should -BeGreaterThan 0
            foreach ($line in $publishLines) {
                $line | Should -Match ([regex]::Escape('-Repo "${{ github.repository }}"'))
            }
        }
        # environment-contract must run before any gate job, so a red
        # environment-contract is the only required context to read.
        It "gates every PR-gate job on environment-contract via needs: (M1)" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("linked-issue", "pr-overlap")
            # Split on \r?\n, not a bare \n - the generator's own output is
            # now normalized to LF (see the LF-normalization test below), but this assertion stays
            # line-ending agnostic on its own merits too, per the reviewer's "two things to fix,
            # not one" - a future template change should not silently reopen this gap on a
            # Windows checkout even if the normalization step were ever accidentally dropped.
            $jobs = $content -split '(?=\r?\n  \S[^\r\n]*:\r?\n)'
            $linkedIssueJob = $jobs | Where-Object { $_ -match '^\s*linked-issue:' }
            $overlapJob = $jobs | Where-Object { $_ -match '^\s*pr-overlap:' }
            $linkedIssueJob | Should -Not -BeNullOrEmpty
            $overlapJob | Should -Not -BeNullOrEmpty
            ($linkedIssueJob -join "`n") | Should -Match "needs: environment-contract"
            ($overlapJob -join "`n") | Should -Match "needs: environment-contract"
        }
        # On a Windows checkout under core.autocrlf=true,
        # onboard.ps1 itself is not LF-pinned in .gitattributes, so its single-quoted
        # here-string templates carried CR into every generated string - which then landed in
        # a consumer's own .github/workflows/ bash `run:` blocks. The generator must normalize
        # its own output, not rely on the checkout happening to be LF.
        It "never emits a CR, regardless of this file's own checked-out line endings" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("linked-issue", "pr-overlap")
            $content.Contains("`r") | Should -Be $false
        }
        It "generates a tree-gate job that judges the consumer checkout with -RepoRoot" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("linked-issue") -TreeGateSet @("hosted-runner-check")
            $content | Should -Match '(?m)^  hosted-runner-check:'
            $content | Should -Match 'pwsh \./anwisa-canon/scripts/hosted-runner-check\.ps1 -RepoRoot "\$GITHUB_WORKSPACE"'
            $content | Should -Match '-Context hosted-runner-check'
        }
        It "rejects an unknown tree gate id" {
            { New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("linked-issue") -TreeGateSet @("mojibake") } | Should -Throw -ExpectedMessage "*unknown tree gate*"
        }
        # The PAT must not stay in anwisa-canon/.git/config for later steps.
        It "every checkout with the secret token sets persist-credentials: false" {
            $content = New-ThinWorkflowContent -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -SecretName "S" -PrGateSet @("linked-issue") -TreeGateSet @("hosted-runner-check")
            $blocks = [regex]::Matches($content, '(?s)uses: actions/checkout@v5.*?path: anwisa-canon')
            $blocks.Count | Should -BeGreaterThan 2
            foreach ($b in $blocks) { $b.Value | Should -Match 'persist-credentials: false' }
        }
    }

    Context "Pin channel generation" {
        It "rejects unguarded squash merging in a consumer workflow" {
            { Test-OnboardNoForbiddenAutoMerge -Content 'run: gh pr merge 42 --squash' -Label 'test' } | Should -Throw
        }
    }

    Context "Test-OnboardPreventiveAutoMergeGuard (ADR-007 Decision item 3 preventive detector)" {
        BeforeEach {
            $script:GuardTmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-guard-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path (Join-Path $script:GuardTmp ".github") | Out-Null
        }
        AfterEach {
            Remove-Item -LiteralPath $script:GuardTmp -Recurse -Force -ErrorAction SilentlyContinue
        }
        It "reds when there is no CODEOWNERS entry for .anwisa/factory.json, even with allow_auto_merge off" {
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "CODEOWNERS"
        }
        It "allows repository auto-merge settings with CODEOWNERS; channel trust is checked per PR" {
            Set-Content -LiteralPath (Join-Path $script:GuardTmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $true } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $true
        }
        It "passes when a CODEOWNERS entry exists and allow_auto_merge is off" {
            Set-Content -LiteralPath (Join-Path $script:GuardTmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $true
        }
        # A factory.json-only CODEOWNERS leaves PRs in src/** with no required
        # code-owner review, so no reviewer ever runs.
        It "reds on a factory.json-only CODEOWNERS with no catch-all entry" {
            Set-Content -LiteralPath (Join-Path $script:GuardTmp ".github/CODEOWNERS") -Value "/.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "catch-all"
        }
        It "passes on a catch-all entry given as /**" {
            Set-Content -LiteralPath (Join-Path $script:GuardTmp ".github/CODEOWNERS") -Value "/** @acme/reviewers`n/.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $true
        }
        # The detector once matched only the bare
        # literal path in .github/CODEOWNERS and missed every other form GitHub itself treats
        # as covering .anwisa/factory.json, and the other two locations GitHub also reads a
        # CODEOWNERS file from.
        It "passes on a leading-slash entry (/.anwisa/factory.json)" {
            Set-Content -LiteralPath (Join-Path $script:GuardTmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n/.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $true
        }
        It "passes on a directory-form entry (.anwisa/)" {
            Set-Content -LiteralPath (Join-Path $script:GuardTmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/ @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $true
        }
        It "passes on a glob entry (.anwisa/*)" {
            Set-Content -LiteralPath (Join-Path $script:GuardTmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/* @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $true
        }
        It "reads a root-level CODEOWNERS when .github/CODEOWNERS does not exist" {
            Set-Content -LiteralPath (Join-Path $script:GuardTmp "CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $true
        }
        It "reads a docs/CODEOWNERS when neither .github/CODEOWNERS nor root CODEOWNERS exist" {
            New-Item -ItemType Directory -Force -Path (Join-Path $script:GuardTmp "docs") | Out-Null
            Set-Content -LiteralPath (Join-Path $script:GuardTmp "docs/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            $r.Pass | Should -Be $true
        }
        It "prefers .github/CODEOWNERS over a root CODEOWNERS when both exist, per GitHub's own precedence" {
            Set-Content -LiteralPath (Join-Path $script:GuardTmp ".github/CODEOWNERS") -Value "# no entry here`n"
            Set-Content -LiteralPath (Join-Path $script:GuardTmp "CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-OnboardPreventiveAutoMergeGuard -TargetRepo "acme/widgets" -TargetPath $script:GuardTmp
            # .github/CODEOWNERS exists but carries no matching entry, and GitHub does not fall
            # back to the root file once a higher-precedence one is present - correctly still red.
            $r.Pass | Should -Be $false
        }
    }

    Context "Test-OnboardMaxPinAge (ADR-007 Decision item 3: 'No pin may go stale unnoticed')" {
        BeforeEach {
            $script:AgeTmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-age-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path (Join-Path $script:AgeTmp ".anwisa") | Out-Null
        }
        AfterEach {
            Remove-Item -LiteralPath $script:AgeTmp -Recurse -Force -ErrorAction SilentlyContinue
        }
        It "passes when the pin's commit date is within maxPinAgeDays" {
            '{"pin":"cafef00d"}' | Set-Content -LiteralPath (Join-Path $script:AgeTmp ".anwisa/factory.json")
            $now = [datetime]::Parse("2026-08-30T00:00:00Z").ToUniversalTime()
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 0; Output = "2026-08-25T00:00:00Z"; StdErr = "" } }
            $r = Test-OnboardMaxPinAge -TargetPath $script:AgeTmp -AnwisaRepo "usov-andrey/anwisa" -MaxPinAgeDays 14 -NowUtc $now
            $r.Pass | Should -Be $true
        }
        It "reds when the pin's commit date is past maxPinAgeDays (ADR-007: pin held, not silently green)" {
            '{"pin":"cafef00d"}' | Set-Content -LiteralPath (Join-Path $script:AgeTmp ".anwisa/factory.json")
            $now = [datetime]::Parse("2026-08-30T00:00:00Z").ToUniversalTime()
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 0; Output = "2026-08-01T00:00:00Z"; StdErr = "" } }
            $r = Test-OnboardMaxPinAge -TargetPath $script:AgeTmp -AnwisaRepo "usov-andrey/anwisa" -MaxPinAgeDays 14 -NowUtc $now
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "maxPinAgeDays"
        }
        It "reds (not throws) when there is no manifest to check yet" {
            $r = Test-OnboardMaxPinAge -TargetPath $script:AgeTmp -AnwisaRepo "usov-andrey/anwisa" -MaxPinAgeDays 14
            $r.Pass | Should -Be $false
        }
        # The manifest's OWN maxPinAgeDays must win over the
        # -MaxPinAgeDays parameter default whenever the field is present - the reviewer's own
        # reproduction: a manifest with maxPinAgeDays=90 and a 41-day-old pin, called with no
        # override (parameter default 14), must PASS - a false red at 14 (and, symmetrically, a
        # false green for any consumer whose manifest sets a TIGHTER window than 14) is exactly
        # what this test guards against.
        It "uses the manifest's own maxPinAgeDays, not the parameter default, when the field is present" {
            '{"pin":"cafef00d","maxPinAgeDays":90}' | Set-Content -LiteralPath (Join-Path $script:AgeTmp ".anwisa/factory.json")
            $now = [datetime]::Parse("2026-08-30T00:00:00Z").ToUniversalTime()
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 0; Output = "2026-07-20T00:00:00Z"; StdErr = "" } } # 41 days old
            $r = Test-OnboardMaxPinAge -TargetPath $script:AgeTmp -AnwisaRepo "usov-andrey/anwisa" -MaxPinAgeDays 14 -NowUtc $now
            $r.Pass | Should -Be $true
        }
        It "still reds past the manifest's own (wider) maxPinAgeDays, not just past the parameter default" {
            '{"pin":"cafef00d","maxPinAgeDays":90}' | Set-Content -LiteralPath (Join-Path $script:AgeTmp ".anwisa/factory.json")
            $now = [datetime]::Parse("2026-08-30T00:00:00Z").ToUniversalTime()
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 0; Output = "2026-05-01T00:00:00Z"; StdErr = "" } } # ~121 days old
            $r = Test-OnboardMaxPinAge -TargetPath $script:AgeTmp -AnwisaRepo "usov-andrey/anwisa" -MaxPinAgeDays 14 -NowUtc $now
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "maxPinAgeDays \(90\)"
        }
        It "falls back to the -MaxPinAgeDays parameter when the manifest has no maxPinAgeDays field" {
            '{"pin":"cafef00d"}' | Set-Content -LiteralPath (Join-Path $script:AgeTmp ".anwisa/factory.json")
            $now = [datetime]::Parse("2026-08-30T00:00:00Z").ToUniversalTime()
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 0; Output = "2026-08-01T00:00:00Z"; StdErr = "" } } # 29 days old
            $r = Test-OnboardMaxPinAge -TargetPath $script:AgeTmp -AnwisaRepo "usov-andrey/anwisa" -MaxPinAgeDays 60 -NowUtc $now
            $r.Pass | Should -Be $true
        }
    }

    Context "Test-OnboardReviewerAccess (read-only, never grants)" {
        It "passes for write, maintain and admin" {
            foreach ($perm in @("write", "maintain", "admin")) {
                Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 0; Output = $perm; StdErr = "" } }
                (Test-OnboardReviewerAccess -TargetRepo "acme/widgets" -ReviewerLogin "reviewer-login").Pass | Should -Be $true
            }
        }
        It "reds on read-only permission and names the owner step" {
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 0; Output = "read"; StdErr = "" } }
            $r = Test-OnboardReviewerAccess -TargetRepo "acme/widgets" -ReviewerLogin "reviewer-login"
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "permission=push"
            ($r.Findings -join "`n") | Should -Match "accept the invitation"
        }
        It "reds when the account is not a collaborator (invitation not accepted: 404)" {
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "gh: Not Found (HTTP 404)" } }
            (Test-OnboardReviewerAccess -TargetRepo "acme/widgets" -ReviewerLogin "reviewer-login").Pass | Should -Be $false
        }
        It "only reads: no PUT/PATCH/POST is ever sent" {
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "404" } }
            Test-OnboardReviewerAccess -TargetRepo "acme/widgets" -ReviewerLogin "reviewer-login" | Out-Null
            Should -Invoke Invoke-Gh -Times 1 -Exactly -ParameterFilter { $GhArgs[0] -eq "api" -and $GhArgs -notcontains "--method" -and $GhArgs -notcontains "-X" }
        }
    }

    Context "Test-OnDiskAutoMergeGuard" {
        BeforeEach {
            $script:DiskGuardTmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-diskguard-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path (Join-Path $script:DiskGuardTmp ".github/workflows") | Out-Null
        }
        AfterEach {
            Remove-Item -LiteralPath $script:DiskGuardTmp -Recurse -Force -ErrorAction SilentlyContinue
        }
        It "passes when neither generated workflow exists yet" {
            $r = Test-OnDiskAutoMergeGuard -TargetPath $script:DiskGuardTmp
            $r.Pass | Should -Be $true
        }
        # The reviewer's own reproduction: a human (or a compromised token) hand-edits the
        # ALREADY-WRITTEN pin-bump workflow to arm auto-merge - the freshly-regenerated-in-memory
        # self-check (Test-OnboardNoForbiddenAutoMerge) never looks at this file, only this
        # on-disk guard does.
        It "reds when the on-disk pin-bump workflow has been hand-edited to arm auto-merge" {
            $tampered = "name: anwisa-pin-bump`njobs:`n  pin-bump:`n    steps:`n      - run: gh pr merge --auto 42`n"
            Set-Content -LiteralPath (Join-Path $script:DiskGuardTmp ".github/workflows/anwisa-pin-bump.yml") -Value $tampered -NoNewline
            $r = Test-OnDiskAutoMergeGuard -TargetPath $script:DiskGuardTmp
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "anwisa-pin-bump\.yml"
        }
        It "reds when the on-disk thin workflow has been hand-edited to arm auto-merge" {
            $tampered = "name: anwisa-gates`njobs:`n  x:`n    steps:`n      - run: gh api -X PATCH repos/o/r -f allow_auto_merge=true`n"
            Set-Content -LiteralPath (Join-Path $script:DiskGuardTmp ".github/workflows/anwisa-gates.yml") -Value $tampered -NoNewline
            $r = Test-OnDiskAutoMergeGuard -TargetPath $script:DiskGuardTmp
            $r.Pass | Should -Be $false
            ($r.Findings -join "`n") | Should -Match "anwisa-gates\.yml"
        }
        It "does not trip on the generator's own explanatory comments" {
            $tampered = "# do not add ``gh pr merge --auto`` here`nname: safe`n"
            Set-Content -LiteralPath (Join-Path $script:DiskGuardTmp ".github/workflows/anwisa-pin-bump.yml") -Value $tampered -NoNewline
            $r = Test-OnDiskAutoMergeGuard -TargetPath $script:DiskGuardTmp
            $r.Pass | Should -Be $true
        }
    }

    Context "New-FactoryManifestContent (Decision item 1)" {
        It "writes the pin, targetRepo and gate sets" {
            $json = New-FactoryManifestContent -ExistingJson $null -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -MaxPinAgeDays 14 -ProjectId "acme-widgets" -PrGateSet @("linked-issue") -TreeGateSet @() -SecretName "ANWISA_READ_PAT"
            $doc = $json | ConvertFrom-Json
            $doc.pin | Should -Be "cafef00d"
            $doc.targetRepo | Should -Be "acme/widgets"
            $doc.gateSets.prGates | Should -Contain "linked-issue"
        }
        It "converges: a re-run updates the pin without dropping an unrecognized existing key" {
            $existing = '{"pin":"oldpin","customField":"keep-me"}'
            $json = New-FactoryManifestContent -ExistingJson $existing -TargetRepo "acme/widgets" -AnwisaRepo "usov-andrey/anwisa" -Pin "newpin" -MaxPinAgeDays 14 -ProjectId "acme-widgets" -PrGateSet @("linked-issue") -TreeGateSet @() -SecretName "ANWISA_READ_PAT"
            $doc = $json | ConvertFrom-Json
            $doc.pin | Should -Be "newpin"
            $doc.customField | Should -Be "keep-me"
        }
    }

    Context "Get-DefaultProjectId" {
        It "sanitizes owner/repo into a safe project id" {
            Get-DefaultProjectId "Acme-Org/Some.Repo" | Should -Be "acme-org-some.repo"
        }
    }

    Context "Get-RequiredContexts" {
        It "always includes environment-contract plus the given PR and tree gates" {
            $ctx = Get-RequiredContexts -PrGateSet @("linked-issue", "pr-overlap") -TreeGateSet @("mojibake")
            $ctx | Should -Contain "environment-contract"
            $ctx | Should -Contain "linked-issue"
            $ctx | Should -Contain "pr-overlap"
            $ctx | Should -Contain "mojibake"
        }
    }

    Context "Sync-ConsumerLabels" {
        It "calls gh label create --force once per dictionary entry, scoped to -Repo" {
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" } }
            $entries = @(
                [pscustomobject]@{ Name = "status:next"; Color = "fbca04"; Description = "queued" }
                [pscustomobject]@{ Name = "type:task"; Color = "0e8a16"; Description = "" }
            )
            $results = Sync-ConsumerLabels -TargetRepo "acme/widgets" -Entries $entries
            $results.Count | Should -Be 2
            Should -Invoke Invoke-Gh -Times 2 -ParameterFilter { $GhArgs -contains "--force" -and $GhArgs -contains "acme/widgets" }
        }
        It "reports a per-label failure without stopping the sync" {
            $script:calls = 0
            Mock Invoke-Gh {
                $script:calls++
                if ($script:calls -eq 1) { return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "boom" } }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $entries = @(
                [pscustomobject]@{ Name = "a"; Color = "fff"; Description = "" }
                [pscustomobject]@{ Name = "b"; Color = "fff"; Description = "" }
            )
            $results = Sync-ConsumerLabels -TargetRepo "acme/widgets" -Entries $entries
            $results.Count | Should -Be 2
            ($results | Where-Object { $_.ExitCode -ne 0 }).Count | Should -Be 1
        }
    }

    Context "Get-LabelDictionaryEntries" {
        It "reads anwisa's own canonical label dictionary and assigns a color per prefix" {
            $entries = Get-LabelDictionaryEntries -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent)
            ($entries | Where-Object { $_.Name -eq "status:next" }).Color | Should -Be "fbca04"
            ($entries | Where-Object { $_.Name -eq "type:task" }).Color | Should -Be "0e8a16"
            $entries.Count | Should -BeGreaterThan 0
        }
    }

    Context "Sync-BranchProtection (Decision item 4: union, never a wipe)" {
        It "adds this mechanism's contexts to whatever the consumer already requires" {
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains "PATCH") {
                    $idx = [array]::IndexOf($GhArgs, "--input")
                    $script:PatchedPayload = Get-Content -LiteralPath $GhArgs[$idx + 1] -Raw | ConvertFrom-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
                }
                $body = @{ required_status_checks = @{ contexts = @("consumers-own-check"); strict = $true } } | ConvertTo-Json -Depth 5
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Sync-BranchProtection -TargetRepo "acme/widgets" -RequiredContexts @("environment-contract", "linked-issue")
            $r.Ok | Should -Be $true
            $script:PatchedPayload.contexts | Should -Contain "consumers-own-check"
            $script:PatchedPayload.contexts | Should -Contain "environment-contract"
            $script:PatchedPayload.contexts | Should -Contain "linked-issue"
        }
        It "does not duplicate a context the consumer already required" {
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains "PATCH") {
                    $idx = [array]::IndexOf($GhArgs, "--input")
                    $script:PatchedPayload = Get-Content -LiteralPath $GhArgs[$idx + 1] -Raw | ConvertFrom-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
                }
                $body = @{ required_status_checks = @{ contexts = @("environment-contract"); strict = $true } } | ConvertTo-Json -Depth 5
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Sync-BranchProtection -TargetRepo "acme/widgets" -RequiredContexts @("environment-contract")
            $r.Ok | Should -Be $true
            ($script:PatchedPayload.contexts | Where-Object { $_ -eq "environment-contract" }).Count | Should -Be 1
        }
        It "reports, not throws, when the read call fails" {
            Mock Invoke-Gh { return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "gh: could not authenticate" } }
            $r = Sync-BranchProtection -TargetRepo "acme/widgets" -RequiredContexts @("environment-contract")
            $r.Ok | Should -Be $false
        }
    }

    Context "Test-ConsumerSecret (Decision item 4: report, never mint or handle the token)" {
        It "reports present when the secret name is already listed" {
            Mock Invoke-Gh {
                $body = @{ secrets = @(@{ name = "ANWISA_READ_PAT" }) } | ConvertTo-Json -Depth 5
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-ConsumerSecret -TargetRepo "acme/widgets" -SecretName "ANWISA_READ_PAT"
            $r.Checked | Should -Be $true
            $r.Present | Should -Be $true
        }
        It "reports missing (never fabricating one) when the secret is absent" {
            Mock Invoke-Gh {
                $body = @{ secrets = @() } | ConvertTo-Json -Depth 5
                return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
            }
            $r = Test-ConsumerSecret -TargetRepo "acme/widgets" -SecretName "ANWISA_READ_PAT"
            $r.Present | Should -Be $false
        }
    }

    Context "Invoke-OnboardMain - guardrails" {
        It "refuses to onboard anwisa onto itself" {
            { Invoke-OnboardMain -TargetRepo "usov-andrey/anwisa" -TargetPath "." -AnwisaRepo "usov-andrey/anwisa" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -TreeGateSet @() -MaxPinAgeDays 14 -SecretName "S" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh } | Should -Throw
        }
        It "refuses a <Case> -ReviewerLogin before any gh call or write: there is no built-in reviewer" -ForEach @(
            @{ Case = 'missing'; Login = $null }, @{ Case = 'whitespace-only'; Login = '   ' }
        ) {
            $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-noreviewer-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path $tmp | Out-Null
            try {
                Mock Invoke-Gh { throw "gh must not run" }
                { Invoke-OnboardMain -ReviewerLogin $Login -TargetRepo "acme/widgets" -TargetPath $tmp -AnwisaRepo "usov-andrey/anwisa" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -TreeGateSet @() -MaxPinAgeDays 14 -SecretName "S" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh } |
                    Should -Throw "*-ReviewerLogin is required*"
                Should -Invoke Invoke-Gh -Times 0
                (Test-Path (Join-Path $tmp ".anwisa")) | Should -Be $false
            }
            finally {
                Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        It "blocks before writing anything when the environment floor fails" {
            $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-block-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path $tmp | Out-Null
            try {
                $code = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $tmp -AnwisaRepo "usov-andrey/anwisa" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -TreeGateSet @() -MaxPinAgeDays 14 -SecretName "S" -PwshVersionOverride "5.1.0" -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh
                $code | Should -Be 1
                (Test-Path (Join-Path $tmp ".anwisa")) | Should -Be $false
            }
            finally {
                Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        It "-ConformanceOnly writes no file, and reports NOT YET CONFORMANT for a target with no manifest yet" {
            $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-conformanceonly-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path $tmp | Out-Null
            try {
                Mock Invoke-Gh {
                    $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                $code = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $tmp -AnwisaRepo "usov-andrey/anwisa" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -TreeGateSet @() -MaxPinAgeDays 14 -SecretName "S" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh -ConformanceOnly
                # no CODEOWNERS entry and no .anwisa/factory.json exist under $tmp yet - correctly not conformant.
                $code | Should -Be 1
                (Test-Path (Join-Path $tmp ".anwisa")) | Should -Be $false
            }
            finally {
                Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        It "-ConformanceOnly reports fully conformant (exit 0) once every ADR-007 check is satisfied" {
            $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-conformanceonly-ok-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path (Join-Path $tmp ".anwisa") | Out-Null
            New-Item -ItemType Directory -Force -Path (Join-Path $tmp ".github") | Out-Null
            try {
                '{"pin":"cafef00d"}' | Set-Content -LiteralPath (Join-Path $tmp ".anwisa/factory.json")
                Set-Content -LiteralPath (Join-Path $tmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
                Mock Invoke-Gh {
                    param($GhArgs)
                    if ($GhArgs -contains ".permission") { return [pscustomobject]@{ ExitCode = 0; Output = "write"; StdErr = "" } }
                    if ($GhArgs -contains ".commit.committer.date") {
                        return [pscustomobject]@{ ExitCode = 0; Output = (Get-Date).ToUniversalTime().ToString("o"); StdErr = "" }
                    }
                    $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                $code = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $tmp -AnwisaRepo "usov-andrey/anwisa" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -TreeGateSet @() -MaxPinAgeDays 14 -SecretName "S" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh -ConformanceOnly
                $code | Should -Be 0
                # -ConformanceOnly must not have touched the fixture files it read.
                (Get-Content -LiteralPath (Join-Path $tmp ".anwisa/factory.json") -Raw | ConvertFrom-Json).pin | Should -Be "cafef00d"
            }
            finally {
                Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        # Everything else conformant, only the reviewer account lacks write -> exit 1.
        It "-ConformanceOnly exits 1 when only the reviewer account has no write access" {
            $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-conformanceonly-norev-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path (Join-Path $tmp ".anwisa") | Out-Null
            New-Item -ItemType Directory -Force -Path (Join-Path $tmp ".github") | Out-Null
            try {
                '{"pin":"cafef00d"}' | Set-Content -LiteralPath (Join-Path $tmp ".anwisa/factory.json")
                Set-Content -LiteralPath (Join-Path $tmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
                Mock Invoke-Gh {
                    param($GhArgs)
                    if ($GhArgs -contains ".permission") { return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "gh: Not Found (HTTP 404)" } }
                    if ($GhArgs -contains ".commit.committer.date") {
                        return [pscustomobject]@{ ExitCode = 0; Output = (Get-Date).ToUniversalTime().ToString("o"); StdErr = "" }
                    }
                    $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                $code = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $tmp -AnwisaRepo "usov-andrey/anwisa" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -TreeGateSet @() -MaxPinAgeDays 14 -SecretName "S" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh -ConformanceOnly
                $code | Should -Be 1
            }
            finally {
                Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        # The on-disk auto-merge guard, reproduced end-to-end through -ConformanceOnly
        # (not only the unit-level Test-OnDiskAutoMergeGuard tests above): an otherwise fully
        # conformant target whose on-disk pin-bump workflow was hand-edited to arm auto-merge
        # must NOT report exit 0 - that hand-edit is exactly the thing ADR-007 Decision item
        # 3's preventive detector exists to catch.
        It "-ConformanceOnly catches a hand-edited on-disk pin-bump workflow that arms auto-merge" {
            $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-conformanceonly-tampered-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path (Join-Path $tmp ".anwisa") | Out-Null
            New-Item -ItemType Directory -Force -Path (Join-Path $tmp ".github/workflows") | Out-Null
            try {
                '{"pin":"cafef00d"}' | Set-Content -LiteralPath (Join-Path $tmp ".anwisa/factory.json")
                Set-Content -LiteralPath (Join-Path $tmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
                Set-Content -LiteralPath (Join-Path $tmp ".github/workflows/anwisa-pin-bump.yml") -Value "name: anwisa-pin-bump`njobs:`n  pin-bump:`n    steps:`n      - run: gh pr merge --auto 42`n" -NoNewline
                Mock Invoke-Gh {
                    param($GhArgs)
                    if ($GhArgs -contains ".commit.committer.date") {
                        return [pscustomobject]@{ ExitCode = 0; Output = (Get-Date).ToUniversalTime().ToString("o"); StdErr = "" }
                    }
                    $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                $code = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $tmp -AnwisaRepo "usov-andrey/anwisa" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -TreeGateSet @() -MaxPinAgeDays 14 -SecretName "S" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh -ConformanceOnly
                $code | Should -Be 1
            }
            finally {
                Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Invoke-OnboardMain - full write path (mocked gh, no network)" {
        BeforeEach {
            $script:Tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("onboard-e2e-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Force -Path $script:Tmp | Out-Null
            # Onboarding needs the target's VPS runners recorded first.
            New-Item -ItemType Directory -Force -Path (Join-Path $script:Tmp ".anwisa") | Out-Null
            Set-Content -LiteralPath (Join-Path $script:Tmp ".anwisa/factory.json") -Value '{"ciHosts":{"runners":[{"name":"vps-linux-01","host":"vps1","repo":"acme/widgets","labels":["self-hosted","Linux","X64","gates"]}]}}'
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains "PATCH") { return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" } }
                if (($GhArgs -join " ") -match "branches/main/protection$") {
                    $body = @{ required_status_checks = @{ contexts = @(); strict = $true } } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if (($GhArgs -join " ") -match "actions/secrets$") {
                    $body = @{ secrets = @() } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if ($GhArgs -contains ".commit.committer.date") {
                    # A deliberately old date - these fixtures intentionally leave the pin-age
                    # and preventive-guard checks red (no CODEOWNERS entry either), the same
                    # "still manual on a fresh onboarding" shape the PAT-secret check already
                    # exercises, so a full run's exit code below is asserted as 1, not 0.
                    return [pscustomobject]@{ ExitCode = 0; Output = "2000-01-01T00:00:00Z"; StdErr = "" }
                }
                if (($GhArgs -join " ") -match "^api repos/[^/]+/[^/]+$") {
                    $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                # label create
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
        }
        AfterEach {
            Remove-Item -LiteralPath $script:Tmp -Recurse -Force -ErrorAction SilentlyContinue
        }

        It "writes the manifest and both workflow files under -TargetPath, never under the anwisa checkout" {
            $code = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue", "pr-overlap") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh
            # PAT absent, no CODEOWNERS entry, pin fixture deliberately stale - none of that
            # stops the files from being written (the write happens
            # unconditionally once the floor passes), but the run correctly reports
            # itself not fully conformant yet.
            $code | Should -Be 1
            (Test-Path (Join-Path $script:Tmp ".anwisa/factory.json")) | Should -Be $true
            (Test-Path (Join-Path $script:Tmp ".github/workflows/anwisa-gates.yml")) | Should -Be $true
            (Test-Path (Join-Path $script:Tmp ".github/workflows/anwisa-pin-bump.yml")) | Should -Be $false
        }

        It "the App flag configures access and a later onboarding preserves the bytes" {
            $gh = Join-Path $script:Tmp 'fixture-gh.ps1'
            [IO.File]::WriteAllText($gh, @'
$command = $args -join ' '
switch -Regex ($command) {
    '^api repos/acme/widgets/actions/variables --paginate --jq \.variables\[\]\.name$' { 'ANWISA_APP_ID' }
    '^api repos/acme/widgets/actions/secrets --paginate --jq \.secrets\[\]\.name$' { 'OTHER_KEY' }
    '^api repos/acme/widgets/branches/main/protection$' { '{"required_status_checks":{"contexts":[],"strict":true}}' }
    '^api repos/acme/widgets$' { '{"allow_auto_merge":false,"default_branch":"main"}' }
    'commit.committer.date$' { [DateTime]::UtcNow.ToString('o') }
    'collaborators/.*/permission' { 'write' }
}
exit 0
'@)
            $pwsh = (Get-Process -Id $PID).Path
            $arguments = @('-NoProfile', '-File', $script:CheckScript, '-TargetRepo', 'acme/widgets',
                '-TargetPath', $script:Tmp, '-AnwisaRepo', 'tools-owner/supplier', '-Pin', ('a' * 40),
                '-ReviewerLogin', 'fixture-reviewer', '-GhPath', $gh, '-GitVersionOverride', $script:GoodGit,
                '-GhVersionOverride', $script:GoodGh)
            $output = & $pwsh @arguments -AnwisaAccess app 2>&1
            $LASTEXITCODE | Should -Be 1 -Because ($output -join "`n")
            ($output -join "`n") | Should -Match "DONE: Actions variable 'ANWISA_APP_ID' on acme/widgets is present"
            ($output -join "`n") | Should -Match "STILL MANUAL: check that Actions secret 'ANWISA_APP_PRIVATE_KEY' on acme/widgets is set by a person"
            ($output -join "`n") | Should -Not -Match 'gh secret set|OTHER_KEY'
            $manifestPath = Join-Path $script:Tmp '.anwisa/factory.json'
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            $manifest.anwisaAccess.mode | Should -BeExactly 'app'
            $manifest.anwisaAccess.appIdVariable | Should -BeExactly 'ANWISA_APP_ID'
            $manifest.anwisaAccess.privateKeySecret | Should -BeExactly 'ANWISA_APP_PRIVATE_KEY'
            @($manifest.anwisaAccess.readRepositories) | Should -Be @('tools-owner/supplier')
            $contracts = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'contracts'
            $configV2 = Get-Content -LiteralPath (Join-Path $contracts 'fixtures/factory-config/minimal.json') -Raw | ConvertFrom-Json
            $configV2.anwisaRepo = $manifest.anwisaRepo
            $configV2 | Add-Member anwisaAccess $manifest.anwisaAccess
            ($configV2 | ConvertTo-Json -Depth 30) | Test-Json -SchemaFile (Join-Path $contracts 'factory-config-v2.schema.json') | Should -BeTrue
            $workflowPath = Join-Path $script:Tmp '.github/workflows/anwisa-gates.yml'
            $workflow = [IO.File]::ReadAllText($workflowPath)
            $workflow | Should -Match 'steps\.anwisa-read-token\.outputs\.token'
            $manifest.anwisaAccess.readRepositories += 'tools-owner/private-kit'
            [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 30))
            $null = & $pwsh @arguments
            [IO.File]::ReadAllText($workflowPath) | Should -Match "repositories: 'supplier,private-kit'"
            $manifestBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($manifestPath))
            $workflowBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($workflowPath))
            $null = & $pwsh @arguments -AnwisaAccess app
            [Convert]::ToBase64String([IO.File]::ReadAllBytes($manifestPath)) | Should -BeExactly $manifestBytes
            [Convert]::ToBase64String([IO.File]::ReadAllBytes($workflowPath)) | Should -BeExactly $workflowBytes
        }

        It "keeps a consumer-owned pr-body.yml except its pin and keeps the declaration" {
            $manifestPath = Join-Path $script:Tmp ".anwisa/factory.json"
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            $manifest | Add-Member -NotePropertyName ownedWorkflows -NotePropertyValue @('.github/workflows/pr-body.yml')
            $manifest | Add-Member -NotePropertyName pin -NotePropertyValue ('a' * 40)
            [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 10))
            $bodyPath = Join-Path $script:Tmp ".github/workflows/pr-body.yml"
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $bodyPath) | Out-Null
            $owned = "name: pr-body`njobs:`n  pr-body:`n    steps:`n      - uses: actions/checkout@v5`n        with:`n          repository: usov-andrey/anwisa`n          ref: $('a' * 40)`n      - run: pwsh -File scripts/area-share-check.ps1`n"
            [IO.File]::WriteAllText($bodyPath, $owned)
            Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin ('b' * 40) -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("pr-body", "linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh | Out-Null
            [IO.File]::ReadAllText($bodyPath) | Should -BeExactly $owned.Replace('a' * 40, 'b' * 40)
            @((Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json).ownedWorkflows) | Should -Be @('.github/workflows/pr-body.yml')
        }

        It "puts the hosted-runner gate into treeGates and the thin workflow by default" {
            Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh | Out-Null
            $manifest = Get-Content (Join-Path $script:Tmp ".anwisa/factory.json") -Raw | ConvertFrom-Json
            @($manifest.gateSets.treeGates) | Should -Contain "hosted-runner-check"
            $yaml = Get-Content (Join-Path $script:Tmp ".github/workflows/anwisa-gates.yml") -Raw
            $yaml | Should -Match '(?m)^  hosted-runner-check:'
            $yaml | Should -Match 'scripts/hosted-runner-check\.ps1 -RepoRoot'
        }

        It "generates workflows on the target's self-hosted runner labels, never a GitHub-hosted runner" {
            Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh | Out-Null
            foreach ($name in @("anwisa-gates.yml")) {
                $yaml = Get-Content (Join-Path $script:Tmp ".github/workflows/$name") -Raw
                $yaml | Should -Not -Match '(?i)\b(ubuntu|macos|windows)-'
                $yaml | Should -Match 'runs-on: \[gates\]'
            }
            $manifest = Get-Content (Join-Path $script:Tmp ".anwisa/factory.json") -Raw | ConvertFrom-Json
            @($manifest.ciHosts.runners).Count | Should -Be 1
        }

        It "is BLOCKED and writes nothing when the target has no runner in ciHosts.runners" {
            Set-Content -LiteralPath (Join-Path $script:Tmp ".anwisa/factory.json") -Value '{"ciHosts":{"runners":[{"name":"x","host":"vps1","repo":"other/repo","labels":["self-hosted","gates"]}]}}'
            $out = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh 6>&1
            @($out)[-1] | Should -Be 1
            ($out | Out-String) | Should -Match "Onboarding BLOCKED"
            (Test-Path (Join-Path $script:Tmp ".github/workflows/anwisa-gates.yml")) | Should -Be $false
        }

        It "is BLOCKED when the target has no manifest at all" {
            Remove-Item -LiteralPath (Join-Path $script:Tmp ".anwisa") -Recurse -Force
            $out = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh 6>&1
            @($out)[-1] | Should -Be 1
            (Test-Path (Join-Path $script:Tmp ".github/workflows")) | Should -Be $false
        }

        It "reports exit 0 once branch protection, the PAT secret, the preventive guard and pin age are all satisfied" {
            New-Item -ItemType Directory -Force -Path (Join-Path $script:Tmp ".github") | Out-Null
            Set-Content -LiteralPath (Join-Path $script:Tmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains "PATCH") { return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" } }
                if ($GhArgs -contains ".permission") { return [pscustomobject]@{ ExitCode = 0; Output = "write"; StdErr = "" } }
                if (($GhArgs -join " ") -match "branches/main/protection$") {
                    $body = @{ required_status_checks = @{ contexts = @(); strict = $true } } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if (($GhArgs -join " ") -match "actions/secrets$") {
                    $body = @{ secrets = @(@{ name = "ANWISA_READ_PAT" }) } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if ($GhArgs -contains ".commit.committer.date") {
                    return [pscustomobject]@{ ExitCode = 0; Output = (Get-Date).ToUniversalTime().ToString("o"); StdErr = "" }
                }
                if (($GhArgs -join " ") -match "^api repos/[^/]+/[^/]+$") {
                    $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $code = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh
            $code | Should -Be 0
        }

        It "exits 1 and prints the owner step when only the reviewer account lacks write" {
            New-Item -ItemType Directory -Force -Path (Join-Path $script:Tmp ".github") | Out-Null
            Set-Content -LiteralPath (Join-Path $script:Tmp ".github/CODEOWNERS") -Value "* @acme/reviewers`n.anwisa/factory.json @acme/reviewers`n"
            Mock Invoke-Gh {
                param($GhArgs)
                if ($GhArgs -contains ".permission") { return [pscustomobject]@{ ExitCode = 1; Output = ""; StdErr = "gh: Not Found (HTTP 404)" } }
                if ($GhArgs -contains "PATCH") { return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" } }
                if (($GhArgs -join " ") -match "branches/main/protection$") {
                    $body = @{ required_status_checks = @{ contexts = @(); strict = $true } } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if (($GhArgs -join " ") -match "actions/secrets$") {
                    $body = @{ secrets = @(@{ name = "ANWISA_READ_PAT" }) } | ConvertTo-Json -Depth 5
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                if ($GhArgs -contains ".commit.committer.date") {
                    return [pscustomobject]@{ ExitCode = 0; Output = (Get-Date).ToUniversalTime().ToString("o"); StdErr = "" }
                }
                if (($GhArgs -join " ") -match "^api repos/[^/]+/[^/]+$") {
                    $body = @{ allow_auto_merge = $false } | ConvertTo-Json
                    return [pscustomobject]@{ ExitCode = 0; Output = $body; StdErr = "" }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = ""; StdErr = "" }
            }
            $out = Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh 6>&1
            @($out)[-1] | Should -Be 1
            ($out | Out-String) | Should -Match "STILL MANUAL: reviewer account 'reviewer-login' has no write access to acme/widgets"
        }

        It "is idempotent: a second run converges instead of duplicating, and updates the pin" {
            Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "oldpin000000000000000000000000000000000" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh | Out-Null
            $first = Get-Content (Join-Path $script:Tmp ".anwisa/factory.json") -Raw | ConvertFrom-Json
            $first.pin | Should -Be "oldpin000000000000000000000000000000000"

            Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "newpin000000000000000000000000000000000" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh | Out-Null
            $second = Get-Content (Join-Path $script:Tmp ".anwisa/factory.json") -Raw | ConvertFrom-Json
            $second.pin | Should -Be "newpin000000000000000000000000000000000"
            # still exactly one manifest file, not a second copy
            (Get-ChildItem (Join-Path $script:Tmp ".anwisa") -Filter "factory.json").Count | Should -Be 1
        }

        It "the generated thin workflow itself passes the forbidden-auto-merge self-check" {
            Invoke-OnboardMain -ReviewerLogin "reviewer-login" -TargetRepo "acme/widgets" -TargetPath $script:Tmp -AnwisaRepo "usov-andrey/anwisa" -Pin "cafef00d" -AnwisaRoot (Split-Path -Parent $PSScriptRoot | Split-Path -Parent) -PrGateSet @("linked-issue") -MaxPinAgeDays 14 -SecretName "ANWISA_READ_PAT" -PwshVersionOverride $script:GoodPwsh -GitVersionOverride $script:GoodGit -GhVersionOverride $script:GoodGh | Out-Null
            $bump = Get-Content (Join-Path $script:Tmp ".github/workflows/anwisa-gates.yml") -Raw
            { Test-OnboardNoForbiddenAutoMerge -Content $bump -Label "written pin-bump workflow" } | Should -Not -Throw
        }
    }
}
