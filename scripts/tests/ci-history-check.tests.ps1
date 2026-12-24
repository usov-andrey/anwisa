if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot 'helpers/invoke-pester-selfrun.ps1')
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'CI Git history policy' {
    BeforeAll {
        $repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
        $checker = Join-Path $repo 'scripts/ci-history-check.py'

        function Write-FixtureFile($Root, $Path, $Text) {
            $file = Join-Path $Root $Path
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $file))
            [IO.File]::WriteAllText($file, $Text)
        }

        function Invoke-HistoryPolicy($Root, [switch]$Templates, $Revision) {
            $arguments = @('-IB', $checker)
            if ($Templates) { $arguments += '--templates' }
            if ($Revision) { $arguments += @('--revision', $Revision) }
            $output = & python3 @arguments $Root 2>&1 | Out-String
            return @{ Code = $LASTEXITCODE; Output = $output }
        }

        function Get-JobRun($Workflow, $Job, $Step) {
            $extract = @'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from workflow_yaml import compose
def fields(node):
    return {key.value: value for key, value in node.value}
job = fields(fields(compose(Path(sys.argv[2]).read_text()))["jobs"])[sys.argv[3]]
step = next(fields(node) for node in fields(job)["steps"].value
            if fields(node).get("name") and fields(node)["name"].value == sys.argv[4])
print(step["run"].value)
'@
            $run = & python3 -IB -c $extract (Join-Path $repo 'scripts/lib') $Workflow $Job $Step
            $LASTEXITCODE | Should -Be 0
            return ($run -join "`n")
        }

        function Invoke-WorkflowRun($Root, $Body, $Sha = '', $LanguageBase = '') {
            $previousWorkspace, $previousTemp, $previousSha = $env:GITHUB_WORKSPACE, $env:RUNNER_TEMP, $env:GITHUB_SHA
            $previousEvent, $previousEventPath = $env:GITHUB_EVENT_NAME, $env:GITHUB_EVENT_PATH
            Push-Location $Root
            try {
                $env:GITHUB_WORKSPACE = $Root
                $env:RUNNER_TEMP = $TestDrive
                $env:GITHUB_SHA = $Sha
                $env:GITHUB_EVENT_NAME = ''
                if ($LanguageBase) {
                    $env:GITHUB_EVENT_NAME = 'pull_request'
                    $env:GITHUB_EVENT_PATH = Join-Path $TestDrive 'pull-request-event.json'
                    $event = @{ pull_request = @{ base = @{ sha = $LanguageBase } } } | ConvertTo-Json -Depth 5
                    [IO.File]::WriteAllText($env:GITHUB_EVENT_PATH, $event)
                }
                $output = & bash -e -o pipefail -c $Body 2>&1 | Out-String
                return @{ Code = $LASTEXITCODE; Output = $output }
            }
            finally {
                $env:GITHUB_WORKSPACE, $env:RUNNER_TEMP, $env:GITHUB_SHA = $previousWorkspace, $previousTemp, $previousSha
                $env:GITHUB_EVENT_NAME, $env:GITHUB_EVENT_PATH = $previousEvent, $previousEventPath
                Pop-Location
            }
        }

        function Install-FixtureGate($Root) {
            foreach ($path in 'hosted-runner-check.ps1', 'lib/hosted-runners.ps1', 'ci-history-check.py', 'consumer-language.py') {
                Write-FixtureFile $Root "anwisa-canon/scripts/$path" ([IO.File]::ReadAllText((Join-Path $repo "scripts/$path")))
            }
            Copy-Item -LiteralPath (Join-Path $repo 'scripts/lib/workflow_yaml') `
                -Destination (Join-Path $Root 'anwisa-canon/scripts/lib') -Recurse
        }

        $cleanWorkflow = @'
name: fixture
on: pull_request
jobs:
  check:
    runs-on: [self-hosted]
    steps:
      # - {uses: actions/checkout@v5, with: {fetch-depth: 0}}
      - name: Bounded checkout
        uses: actions/checkout@v5
        with: {fetch-depth: '3'}
      - uses: actions/checkout@v5
        with: {ref: __FIXTURE_SHA__}
      - run: |
          # git fetch --unshallow
          echo 'git fetch --unshallow'
          git fetch --no-tags --depth 2 origin refs/heads/main
          git fetch --depth=1 --tags origin
          git fetch --no-tags origin __FIXTURE_SHA__
          git clone --depth 1 https://example.invalid/fixture.git
'@
        $cleanWorkflow = $cleanWorkflow.Replace('__FIXTURE_SHA__', ('f00d' * 10))
    }

    It 'allows shallow and explicit-SHA fetches and ignores comments, docs and test fixtures' {
        $root = Join-Path $TestDrive 'clean'
        Write-FixtureFile $root '.github/workflows/check.yml' $cleanWorkflow
        Write-FixtureFile $root 'docs/example.yml' $cleanWorkflow.Replace("'3'", '0')
        Write-FixtureFile $root 'tests/fixtures/.github/workflows/check.yml' $cleanWorkflow.Replace("'3'", '0')
        $result = Invoke-HistoryPolicy $root -Templates
        $result.Code | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match '1 CI YAML files, 0 violation'
    }

    It 'rejects <Depth> in checkout inputs and reports the file and step' -ForEach @(
        @{ Depth = '0' }, @{ Depth = '"0"' }, @{ Depth = "'0'" },
        @{ Depth = '"${{ matrix.depth }}"' }, @{ Depth = '-1' }, @{ Depth = '2147483647' }
    ) {
        $root = Join-Path $TestDrive 'depth'
        Write-FixtureFile $root '.github/workflows/new.yaml' $cleanWorkflow.Replace("{fetch-depth: '3'}", "{'fetch-depth': $Depth}")
        $result = Invoke-HistoryPolicy $root
        $result.Code | Should -Be 1
        $result.Output | Should -Match 'new\.yaml.*step 1.*Bounded checkout.*fetch-depth'
    }

    It 'applies GitHub input key casing and refuses dynamically named checkout inputs' {
        $root = Join-Path $TestDrive 'input-keys'
        foreach ($inputs in @('{FETCH-DEPTH: 0}', '{"${{ inputs.key }}": 0}', '${{ fromJSON(inputs.options) }}')) {
            Write-FixtureFile $root '.github/workflows/input-keys.yml' $cleanWorkflow.Replace("{fetch-depth: '3'}", $inputs)
            $result = Invoke-HistoryPolicy $root
            $result.Code | Should -Be 1
            $result.Output | Should -Match 'input-keys\.yml.*Bounded checkout.*fetch-depth'
        }
    }

    It 'finds a new local action, a referenced action elsewhere and a shipped steps fragment' {
        $root = Join-Path $TestDrive 'actions'
        Write-FixtureFile $root '.github/workflows/check.yml' ($cleanWorkflow + "`n      - uses: ./tools/action")
        Write-FixtureFile $root '.github/actions/nested/one/action.yml' @'
name: fixture
runs:
  using: composite
  steps:
    - &checkout
      name: Alias checkout
      uses: actions/checkout@v5
      with: {fetch-depth: 0}
    - *checkout
'@
        Write-FixtureFile $root 'tools/action/action.yaml' @'
name: fixture
runs:
  using: composite
  steps:
    - name: Fetch all branches
      shell: bash
      run: git -C "$PWD" fetch origin '+refs/heads/*:refs/remotes/origin/*'
    - name: Wrapped fetch
      shell: bash
      run: bash -lc 'git fetch --unshallow'
    - name: Infinite depth
      shell: bash
      run: git fetch --depth=2147483647 origin abcdef
    - name: Full mirror
      shell: bash
      run: git clone --mirror https://example.invalid/fixture.git
    - name: Full pull
      shell: bash
      run: git pull --unshallow
'@
        Write-FixtureFile $root 'scripts/onboard/new.steps.yml' @'
- name: Fetch all tags
  run: >-
    git fetch origin
    '+refs/tags/*:refs/tags/*'
- uses: actions/checkout@v5
  with:
    repository: @@SUPPLIER@@
    fetch-depth: '0'
'@
        $result = Invoke-HistoryPolicy $root -Templates
        $result.Code | Should -Be 1
        $result.Output | Should -Match 'nested/one/action\.yml.*step 1.*Alias checkout.*fetch-depth'
        $result.Output | Should -Match 'nested/one/action\.yml.*step 2.*Alias checkout.*fetch-depth'
        $result.Output | Should -Match 'tools/action/action\.yaml.*Fetch all branches.*git fetch'
        $result.Output | Should -Match 'tools/action/action\.yaml.*Wrapped fetch.*unshallow'
        $result.Output | Should -Match 'tools/action/action\.yaml.*Infinite depth.*git fetch'
        $result.Output | Should -Match 'tools/action/action\.yaml.*Full mirror.*git clone'
        $result.Output | Should -Match 'tools/action/action\.yaml.*Full pull.*unshallow'
        $result.Output | Should -Match 'new\.steps\.yml.*Fetch all tags.*git fetch'
        $result.Output | Should -Match 'new\.steps\.yml.*step 2.*fetch-depth'
    }

    It 'finds new and moved workflow violations in the named commit even if its working tree is clean' {
        $root = Join-Path $TestDrive 'ci'
        [void][IO.Directory]::CreateDirectory($root)
        & git -C $root init --quiet
        $bad = $cleanWorkflow + "`n      - name: Full fetch`n        run: git fetch --unshallow"
        $path = '.github/workflows/new.yml'
        Write-FixtureFile $root $path $bad
        & git -C $root add .
        & git -C $root -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm new
        $LASTEXITCODE | Should -Be 0

        foreach ($candidate in @($path, '.github/workflows/.moved.yaml')) {
            if ($candidate -ne $path) {
                Write-FixtureFile $root $path $bad
                & git -C $root mv $path $candidate
                & git -C $root -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm moved
                $LASTEXITCODE | Should -Be 0
            }
            Write-FixtureFile $root $candidate $cleanWorkflow
            $result = Invoke-HistoryPolicy $root -Revision (& git -C $root rev-parse HEAD)
            $result.Code | Should -Be 1 -Because $result.Output
            $result.Output | Should -Match (([regex]::Escape($candidate)) + '.*Full fetch.*unshallow')
        }
        (Invoke-HistoryPolicy $root).Code | Should -Be 0
    }

    It 'rejects zero depth in the shipped runner-toolchain fragment at the reviewed revision' {
        $root = Join-Path $TestDrive 'supplier-templates'
        $path = 'scripts/onboard/runner-toolchain.steps.yml'
        $clean = [IO.File]::ReadAllText((Join-Path $repo $path))
        $bad = $clean.Replace('          sparse-checkout:', "          fetch-depth: '0'`n          sparse-checkout:")
        Write-FixtureFile $root $path $bad
        & git -C $root init -q
        $LASTEXITCODE | Should -Be 0
        & git -C $root add -- $path
        $LASTEXITCODE | Should -Be 0
        & git -C $root -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm 'candidate template'
        $LASTEXITCODE | Should -Be 0
        $revision = & git -C $root rev-parse HEAD
        Write-FixtureFile $root $path $clean

        $cleanResult = Invoke-HistoryPolicy $root -Templates
        $cleanResult.Code | Should -Be 0 -Because $cleanResult.Output
        $result = Invoke-HistoryPolicy $root -Templates -Revision $revision
        $result.Code | Should -Be 1 -Because $result.Output
        $result.Output | Should -Match 'scripts/onboard/runner-toolchain\.steps\.yml.*step 1.*checkout own toolchain action.*fetch-depth'
    }

    It 'checks real offline onboarding output and enforces the same policy in the generated tree job' {
        $root = Join-Path $TestDrive 'consumer'
        $manifest = @{
            targetRepo = 'fixture-org/widget'; anwisaRepo = 'fixture-org/supplier'
            pin = ('a' * 40); secretName = 'FIXTURE_READ_PAT'
            ciHosts = @{ runners = @(@{ repo = 'fixture-org/widget'; labels = @('self-hosted', 'gates') }) }
            gateSets = @{ prGates = @('linked-issue', 'pr-body'); treeGates = @('hosted-runner-check') }
        }
        Write-FixtureFile $root '.anwisa/factory.json' ($manifest | ConvertTo-Json -Depth 10)
        Write-FixtureFile $root '.github/actions/runner-toolchain/action.yml' @'
name: Fixture runner toolchain
runs:
  using: composite
  steps:
    - shell: bash
      run: echo fixture toolchain
'@
        $output = & pwsh -NoProfile -File (Join-Path $repo 'scripts/onboard.ps1') -GenerateOnly `
            -TargetRepo 'fixture-org/widget' -AnwisaRepo 'fixture-org/supplier' -TargetPath $root -Pin ('b' * 40) 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")

        $gatesPath = Join-Path $root '.github/workflows/anwisa-gates.yml'
        $gates = [IO.File]::ReadAllText($gatesPath)
        $gates | Should -Match '(?s)environment-contract:.*?checkout own toolchain action.*?uses: \./\.github/actions/runner-toolchain.*?checkout anwisa@pin'
        $result = Invoke-HistoryPolicy $root
        $result.Code | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match '3 CI YAML files, 0 violation'
        Install-FixtureGate $root

        $gate = 'hosted-runner-check'
        $run = Get-JobRun $gatesPath $gate $gate
        $result = Invoke-WorkflowRun $root $run
        $result.Code | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match 'ci-history-check: 3 CI YAML files, 0 violation'

        $bodyPath = Join-Path $root '.github/workflows/pr-body.yml'
        $body = [IO.File]::ReadAllText($bodyPath).Replace('          ref:', "          fetch-depth: '0'`n          ref:")
        [IO.File]::WriteAllText($bodyPath, $body)
        $result = Invoke-WorkflowRun $root $run
        $result.Code | Should -Be 1
        $result.Output | Should -Match 'pr-body\.yml.*checkout anwisa@pin.*fetch-depth'
    }

    It 'installs the consumer rule and enforces the exact language baseline in the existing tree job' {
        $root = Join-Path $TestDrive 'language-consumer'
        $manifest = @{
            targetRepo = 'fixture-org/widget'; anwisaRepo = 'fixture-org/supplier'
            pin = ('a' * 40); secretName = 'FIXTURE_READ_PAT'
            ciHosts = @{ runners = @(@{ repo = 'fixture-org/widget'; labels = @('self-hosted', 'gates') }) }
            gateSets = @{ prGates = @('linked-issue'); treeGates = @('hosted-runner-check') }
        }
        $note = [string][char]0x0416 + [string][char]0x044F
        $baselinePath = '.anwisa/baselines/comment-language.json'
        $legacy = 'docs/plan/legacy plan.md'
        $legacyText = "# First section`n$note`n`n# Second section`nMore details.`n"
        $research = 'docs/research/nested/notes.md'
        $moved = 'docs/plan/moved.md'
        Write-FixtureFile $root '.anwisa/factory.json' ($manifest | ConvertTo-Json -Depth 10)
        Write-FixtureFile $root 'AGENTS.md' "# Project instructions`n$note`n"
        Write-FixtureFile $root $legacy $legacyText
        Write-FixtureFile $root $research $note
        & git -C $root init -q -b main
        $LASTEXITCODE | Should -Be 0
        function Commit-Fixture($Message) {
            & git -C $root add --all
            $LASTEXITCODE | Should -Be 0
            & git -C $root -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm $Message
            $LASTEXITCODE | Should -Be 0
            & git -C $root rev-parse HEAD
        }
        $original = Commit-Fixture 'Legacy consumer'
        & git -C $root switch -qc rollout
        $LASTEXITCODE | Should -Be 0
        $output = & pwsh -NoProfile -File (Join-Path $repo 'scripts/onboard.ps1') -GenerateOnly `
            -TargetRepo 'fixture-org/widget' -AnwisaRepo 'fixture-org/supplier' -TargetPath $root -Pin ('b' * 40) 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        $instructions = Get-Content -LiteralPath (Join-Path $root 'AGENTS.md') -Raw
        $instructions | Should -Match '^# Project instructions'
        $instructions | Should -Match 'Write tracked files in English, including plans, specs, process docs and code comments'
        $instructions | Should -Match '(?s)Russian only in owner chat and in research documents\. Research documents are\s+`\.md` files under the root `docs/research/`'
        $baseline = Get-Content -LiteralPath (Join-Path $root $baselinePath) -Raw | ConvertFrom-Json -AsHashtable
        @($baseline.Keys | Sort-Object) | Should -BeExactly @('AGENTS.md', $legacy)

        $workflow = Join-Path $root '.github/workflows/anwisa-gates.yml'
        $treeJob = ((Get-Content -LiteralPath $workflow -Raw) -split "`n  hosted-runner-check:", 2)[1]
        ([regex]::Matches($treeJob, 'uses: actions/checkout@')).Count | Should -Be 2
        $treeJob | Should -Match '(?s)checkout this repository.*?fetch-depth: 2.*?checkout anwisa@pin'
        $treeJob | Should -Match '(?s)name: hosted-runner-check.*?steps.gate.outcome'
        $treeJob | Should -Not -Match 'continue-on-error'
        $run = Get-JobRun $workflow 'hosted-runner-check' 'hosted-runner-check'
        $run | Should -Not -Match 'git (fetch|checkout)|https?://|\bgh\s'
        $null = Commit-Fixture 'Onboard language policy'
        & git -C $root switch -q main
        $LASTEXITCODE | Should -Be 0
        & git -C $root -c user.name=Fixture -c user.email=fixture@example.invalid merge -q --no-ff rollout
        $LASTEXITCODE | Should -Be 0
        $installed = & git -C $root rev-parse HEAD

        $shallow = Join-Path $TestDrive 'language-merge-checkout'
        & git clone -q --no-local --depth 2 $root $shallow
        $LASTEXITCODE | Should -Be 0
        Install-FixtureGate $shallow
        $result = Invoke-WorkflowRun $shallow $run -LanguageBase $original
        $result.Code | Should -Be 0 -Because $result.Output
        $result.Output | Should -Match 'comment-language: 2 legacy file'
        # Bootstrap against an old base may not grandfather a new edit to a legacy file.
        Write-FixtureFile $shallow $legacy "$note $note"
        Remove-Item -LiteralPath (Join-Path $shallow $baselinePath)
        & python3 -IB (Join-Path $repo 'scripts/consumer-language.py') init $shallow
        $LASTEXITCODE | Should -Be 0
        $result = Invoke-WorkflowRun $shallow $run -LanguageBase $original
        $result.Code | Should -Be 1
        $result.Output | Should -Match 'legacy plan\.md.*adds or changes a baseline exemption'
        Install-FixtureGate $root
        Write-FixtureFile $root 'scratch/local.txt' $note

        # The root research folder and Markdown extension are both required.
        foreach ($path in @('docs/plan/new.md', 'docs/specs/widget.md', 'docs/process/guide.md', 'src/widget.ps1', 'docs/research/helper.ps1')) {
            Write-FixtureFile $root $path $note
            & git -C $root add -- $path
            $LASTEXITCODE | Should -Be 0
            $result = Invoke-WorkflowRun $root $run -LanguageBase $installed
            $result.Code | Should -Be 1 -Because $result.Output
            $result.Output | Should -Match ([regex]::Escape($path))
        }
        & git -C $root rm -qf -- 'docs/plan/new.md' 'docs/specs/widget.md' 'docs/process/guide.md' 'src/widget.ps1' 'docs/research/helper.ps1'
        $LASTEXITCODE | Should -Be 0
        Write-FixtureFile $root $research "$note $note"
        (Invoke-WorkflowRun $root $run -LanguageBase $installed).Code | Should -Be 0

        Write-FixtureFile $root $legacy "$note $note"
        $result = Invoke-WorkflowRun $root $run -LanguageBase $installed
        $result.Code | Should -Be 1
        $result.Output | Should -Match 'new, changed or moved Cyrillic'
        Write-FixtureFile $root $legacy "# First section`n`n# Second section`n$note`nMore details.`n"
        $result = Invoke-WorkflowRun $root $run -LanguageBase $installed
        $result.Code | Should -Be 1 -Because 'moving unchanged Cyrillic to a different section changes the legacy file'
        $result.Output | Should -Match 'legacy plan\.md.*moved Cyrillic'
        Write-FixtureFile $root $legacy $legacyText
        & git -C $root mv -- $legacy $moved
        $LASTEXITCODE | Should -Be 0
        $result = Invoke-WorkflowRun $root $run -LanguageBase $installed
        $result.Code | Should -Be 1
        $result.Output | Should -Match 'moved\.md.*moved Cyrillic'
        Write-FixtureFile $root $baselinePath (@{ $moved = $baseline[$legacy] } | ConvertTo-Json)
        $result = Invoke-WorkflowRun $root $run -LanguageBase $installed
        $result.Code | Should -Be 1
        $result.Output | Should -Match 'moved\.md.*adds or changes a baseline exemption'
        & git -C $root mv -- $moved $legacy
        $LASTEXITCODE | Should -Be 0

        Write-FixtureFile $root $baselinePath ($baseline | ConvertTo-Json)
        Write-FixtureFile $root $legacy 'Legacy plan translated into English.'
        $result = Invoke-WorkflowRun $root $run -LanguageBase $installed
        $result.Code | Should -Be 1
        $result.Output | Should -Match 'legacy plan\.md.*stale baseline entry'
        Write-FixtureFile $root 'AGENTS.md' ($instructions.Replace($note, 'Project notes.'))
        & python3 -IB (Join-Path $repo 'scripts/consumer-language.py') prune $root
        $LASTEXITCODE | Should -Be 0
        (Get-Content -LiteralPath (Join-Path $root $baselinePath) -Raw).Trim() | Should -BeExactly '{}'
        (Invoke-WorkflowRun $root $run -LanguageBase $installed).Code | Should -Be 0
    }
}
