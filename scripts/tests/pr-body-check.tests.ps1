# Exercise the production entry function and CLI with API transport replaced only.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot 'helpers/invoke-pester-selfrun.ps1')
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'consumer body gates through the production entry point' {
    BeforeAll {
        $script:Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        . "$script:Root/scripts/pr-body-check.ps1" -BodyFile unused
        # Fixture files carry a .txt suffix and store legacy Russian lines as \uXXXX escapes (the
        # tree holds no Cyrillic); drop the suffix and decode the escapes, byte for byte otherwise.
        function Expand-ConsumerFixture([string]$Root) {
            Get-ChildItem -LiteralPath $Root -Recurse -Force -Filter '*.txt' | ForEach-Object {
                $name = $_.BaseName.Replace('legacy-live-check', [regex]::Unescape('\u0073tudio-live-check'))
                $target = Join-Path $_.DirectoryName $name
                $text = [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($_.FullName))
                $decoded = [regex]::Replace($text, '\\u([0-9a-fA-F]{4})', { param($m) [string][char][Convert]::ToInt32($m.Groups[1].Value, 16) })
                if ($decoded -ceq $text) { Rename-Item -LiteralPath $_.FullName -NewName (Split-Path -Leaf $target) }
                else {
                    [System.IO.File]::WriteAllBytes($target, [System.Text.Encoding]::UTF8.GetBytes($decoded))
                    Remove-Item -LiteralPath $_.FullName
                }
            }
        }
        $script:Game = Join-Path $TestDrive 'game'
        Copy-Item -LiteralPath "$script:Root/tests/fixtures/pr-body-consumers/golden" -Destination $script:Game -Recurse -Force
        Expand-ConsumerFixture $script:Game
        & "$script:Root/scripts/migrations/3594-pr-body.ps1" -TargetPath $script:Game
        & "$script:Root/scripts/migrations/3636-pr-body-copies.ps1" -TargetPath $script:Game
        $script:ManifestPath = Join-Path $script:Game '.anwisa/factory.json'
        $script:LegacyManifestJson = Get-Content -LiteralPath $script:ManifestPath -Raw
        & "$script:Root/scripts/migrations/4095-live-check.ps1" -TargetPath $script:Game
        $script:ManifestJson = Get-Content -LiteralPath $script:ManifestPath -Raw
        $script:Readability = Join-Path $TestDrive 'readability'
        Copy-Item -LiteralPath "$script:Root/tests/fixtures/pr-body-consumers/readability" -Destination $script:Readability -Recurse -Force
        Expand-ConsumerFixture $script:Readability
        & "$script:Root/scripts/migrations/3594-pr-body.ps1" -TargetPath $script:Readability
        & "$script:Root/scripts/migrations/3636-pr-body-copies.ps1" -TargetPath $script:Readability
        $script:ReadabilityManifestPath = Join-Path $script:Readability '.anwisa/factory.json'
        & "$script:Root/scripts/migrations/4095-live-check.ps1" -TargetPath $script:Readability
        # Consumer games keep their own language: their legacy Russian words are built
        # from code points. "green", "red", the readability profile readability label "Clear-to-a-child:" with its
        # "nothing to explain" form, the legacy "New tests" heading (refused now), and the legacy "Neighbouring cases" heading.
        $script:RuGreen = [regex]::Unescape('\u0437\u0435\u043b\u0451\u043d\u044b\u0439')
        $script:RuRed = [regex]::Unescape('\u043a\u0440\u0430\u0441\u043d\u044b\u0439')
        $script:RuChild = [regex]::Unescape('\u041f\u043e\u043d\u044f\u0442\u043d\u043e-\u0440\u0435\u0431\u0451\u043d\u043a\u0443: \u043d\u0435\u0447\u0435\u0433\u043e \u043e\u0431\u044a\u044f\u0441\u043d\u044f\u0442\u044c')
        $script:RuNewTests = [regex]::Unescape('\u041d\u043e\u0432\u044b\u0435 \u0442\u0435\u0441\u0442\u044b')
        $script:RuNeighbours = [regex]::Unescape('\u0421\u043e\u0441\u0435\u0434\u043d\u0438\u0435 \u0441\u043b\u0443\u0447\u0430\u0438')
        $script:LiveLine = [regex]::Unescape('\u0053tudio-Live-Check:')
        $script:LegacyTool = [regex]::Unescape('\u0053tudio')
        $script:LegacySource = [regex]::Unescape('lua\u0075')
        # Legacy unavailable receipt
        $script:RuUnavailable = [regex]::Unescape('\u0053tudio MCP \u043d\u0435\u0434\u043e\u0441\u0442\u0443\u043f\u0435\u043d \u0432 \u043f\u0440\u043e\u0433\u043e\u043d\u0435')
        function Run-Game { Invoke-PrBodyCheckMain -PRNumber 42 -Repo 'owner/game' -RepoRoot $script:Game }
        function Run-Readability { Invoke-PrBodyCheckMain -PRNumber 42 -Repo 'owner/game' -RepoRoot $script:Readability }
        function Set-Changed([string[]]$Paths) { $script:Files = @($Paths | ForEach-Object { @{ filename = $_; status = 'modified' } }) }
        # A red case must fail for the named evidence reason, not an earlier body check.
        function Test-Red([scriptblock]$Run, [string]$Tag, [string]$Because) {
            $log = & $Run 6>&1
            $log[-1] | Should -Be 1 -Because $Because
            ($log | Out-String) | Should -Match ([regex]::Escape("pr-body [$Tag]")) -Because $Because
        }
    }
    BeforeEach {
        Set-Content -LiteralPath $script:ManifestPath -Value $script:ManifestJson
        $script:Body = "Closes #1`ngolden-run: 2026-10-24 green"
        $script:Files = @(@{ filename = 'src/core/combat/domain.js'; status = 'modified' })
        $script:Comments = @()
        $script:Head = 'a' * 40
        $script:Issues = @{ '1' = @{ labels = @(); state = 'open'; created_at = '2026-11-03T23:59:59Z' } }
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            $path = $GhArgs[1]
            $data = if ($path -like '*/files') { @($script:Files) }
                elseif ($path -like '*/comments') { @($script:Comments) }
                elseif ($path -match '/issues/(\d+)$') { $script:Issues[$Matches[1]] }
                else { @{ body = $script:Body; labels = @(); head = @{ sha = $script:Head } } }
            # Use a neutral extension in the source fixture. The old gate saw its legacy suffix.
            $json = (ConvertTo-Json -InputObject $data -Depth 30) -creplace '\.lua\b', ".$script:LegacySource"
            return @{ ExitCode = 0; Output = $json; StdErr = '' }
        }
    }
    It 'accepts only ancestor reads with allowed changes and keeps legacy predicates exact' {
        $file = Join-Path $script:Readability 'kit/tools/readability-check.ps1'
        $original = Get-Content -Raw $file
        $manifest = Get-Content -Raw $script:ReadabilityManifestPath
        try {
            @'
function Test-ReadabilityEvidence {
    param($Pr, $Comments, [scriptblock]$AcceptHead)
    if ($Comments[0].head -eq $Pr.headRefOid -or (& $AcceptHead $Comments[0].head)) { return $null }
    return 'read head rejected'
}
'@ | Set-Content $file
            git -C $script:Readability init -q
            git -C $script:Readability config user.name 'Test User'
            git -C $script:Readability config user.email 'test@example.invalid'
            git -C $script:Readability add .
            git -C $script:Readability commit -qm initial
            $read = (git -C $script:Readability rev-parse HEAD).Trim()
            New-Item -ItemType Directory -Force (Join-Path $script:Readability 'tests') | Out-Null
            Set-Content (Join-Path $script:Readability 'tests/example.txt') 'test'
            git -C $script:Readability add tests
            git -C $script:Readability commit -qm tests
            $script:Head = (git -C $script:Readability rev-parse HEAD).Trim()
            $script:Comments = @(@{ body = 'receipt'; head = $read })
            Set-Changed @('src/probe/client/ProbeHUD.lua')
            $script:Body = @('Closes #1', "$script:LiveLine checked the visible result", '![view](https://x/y.png)') -join [char]10
            Run-Readability | Should -Be 0
            $policy = Get-Content -Raw $script:ReadabilityManifestPath | ConvertFrom-Json
            $policy.gateSets.prBody.liveCheck.PSObject.Properties.Remove('carryOver')
            $policy | ConvertTo-Json -Depth 40 | Set-Content $script:ReadabilityManifestPath
            Test-Red { Run-Readability } 'readability' 'an omitted policy list authorizes no changed paths'
            $policy.gateSets.prBody.liveCheck | Add-Member -NotePropertyName carryOver -NotePropertyValue @()
            $policy | ConvertTo-Json -Depth 40 | Set-Content $script:ReadabilityManifestPath
            Test-Red { Run-Readability } 'readability' 'an empty policy list authorizes no changed paths'
            Set-Content $script:ReadabilityManifestPath $manifest
            Set-Content (Join-Path $script:Readability 'source.js') 'source'
            git -C $script:Readability add source.js
            git -C $script:Readability commit -qm source
            $script:Head = (git -C $script:Readability rev-parse HEAD).Trim()
            Test-Red { Run-Readability } 'readability' 'source changes cannot carry over'
            $tree = (git -C $script:Readability rev-parse 'HEAD^{tree}').Trim()
            $script:Comments[0].head = ('unrelated' | git -C $script:Readability commit-tree $tree).Trim()
            Test-Red { Run-Readability } 'readability' 'a non-ancestor cannot carry over'
            @'
function Test-ReadabilityEvidence {
    param($Pr, $Comments)
    if ($Comments[0].head -eq $Pr.headRefOid) { return $null }
    return 'read head rejected'
}
'@ | Set-Content $file
            $script:Comments[0].head = $read
            Test-Red { Run-Readability } 'readability' 'legacy predicates keep exact-head behaviour'
            $script:Comments[0].head = $script:Head
            Run-Readability | Should -Be 0
        } finally {
            Set-Content $file $original
            Set-Content $script:ReadabilityManifestPath $manifest
        }
    }
    It 'migration 3636 rewrites the legacy Russian lines decoded from the fixture escapes' {
        # Migration 3636 skips a line it cannot find, so an undecoded fixture would pass silently.
        $plan = Get-Content -LiteralPath "$script:Root/scripts/migrations/3636-pr-body-copies.json" -Raw | ConvertFrom-Json
        $russian = @($plan.edits | Where-Object { $_.old -match '[\u0400-\u04FF]' })
        $applied = 0
        foreach ($root in @($script:Game, $script:Readability)) {
            foreach ($edit in $russian) {
                $path = Join-Path $root $edit.file
                if (-not (Test-Path -LiteralPath $path)) { continue }
                $text = [IO.File]::ReadAllText($path)
                $text.Contains($edit.old) | Should -BeFalse -Because "$root/$($edit.file) still holds the superseded line"
                $text.Contains($edit.new) | Should -BeTrue -Because "$root/$($edit.file) lacks the migrated line"
                $applied++
            }
        }
        # golden: AGENTS.md, golden-run.md and three verify.md lines; readability: AGENTS.md.
        $applied | Should -Be 6
    }
    It 'reads edited body through API instead of stale event/environment text' {
        $saved = $env:PR_BODY
        try {
            $env:PR_BODY = 'Closes #1'
            Run-Game | Should -Be 0
            $script:Body = "Closes #1`n- golden-run: 2026-10-24 green"
            $env:PR_BODY = "Closes #1`ngolden-run: 2026-10-24 green"
            Run-Game | Should -Be 1
            $script:Body = $env:PR_BODY
            Run-Game | Should -Be 0
        }
        finally { $env:PR_BODY = $saved }
        Should -Invoke Invoke-Gh -ParameterFilter { $GhArgs[1] -eq 'repos/owner/game/pulls/42' } -Times 3
    }
    It 'requires full evidence over room evidence and rejects bullets, comments and fenced examples' {
        foreach ($line in @('- golden-run: 2026-10-24 green', '> golden-run: 2026-10-24 green',
            '<!-- golden-run: 2026-10-24 green -->')) {
            $script:Body = "Closes #1`n$line"
            Run-Game | Should -Be 1
        }
        $script:Body = 'Closes #1' + "`n" + '```text' + "`ngolden-run: 2026-10-24 green`n" + '```'
        Run-Game | Should -Be 1
        $script:Body = "Closes #1`ngolden-run-room: 2026-10-24 red room=sample_room difficulty=2"
        Run-Game | Should -Be 0
        $script:Files = @(@{ filename = 'src/core/bot/domain.lua'; status = 'modified' })
        Run-Game | Should -Be 1
        $script:Body = "Closes #1`ngolden-run: 2026-10-24 red"
        Run-Game | Should -Be 0
    }
    It 'classifies deletions and rename source paths as evidence changes' {
        $script:Body = 'Closes #1'
        $script:Files = @(@{ filename = 'src/core/combat/domain.lua'; status = 'removed' })
        Run-Game | Should -Be 1
        $script:Files = @(@{ filename = 'src/config/moved.lua'; previous_filename = 'src/core/bot/domain.lua'; status = 'renamed' })
        Run-Game | Should -Be 1
        $script:Files = @(@{ filename = 'docs/note.md'; status = 'modified' })
        Run-Game | Should -Be 0
    }
    It 'includes later API pages instead of truncating the evidence class' {
        $script:Body = 'Closes #1'
        Mock Invoke-Gh {
            @{ ExitCode = 0; Output = '[[{"filename":"docs/note.md","status":"modified"}],[{"filename":"src/core/combat/domain.lua","status":"modified"}]]'; StdErr = '' }
        } -ParameterFilter { $GhArgs[1] -like '*/files' -and $GhArgs -contains '--slurp' }
        Run-Game | Should -Be 1
        $script:Body += "`ngolden-run: 2026-10-24 green"
        Run-Game | Should -Be 0
    }
    It 'disables handwritten verify lines after CI publication' {
        $script:Body += "`nverify: slow 1/1 1s $('b' * 40)"
        Run-Game | Should -Be 0
        $manifest = $script:ManifestJson | ConvertFrom-Json
        $manifest.gateSets.prBody.verifyLine = $true
        $manifest | ConvertTo-Json -Depth 30 | Set-Content $script:ManifestPath
        Run-Game | Should -Be 1
        $script:Body = $script:Body.Replace(('b' * 40), ('a' * 40))
        Run-Game | Should -Be 0
    }
    It 'never asks a linked task for a milestone, even under a legacy roadmap policy' {
        $script:Issues['1'].labels = @()
        $script:Issues['1'].created_at = '2026-11-12T00:00:00Z'
        Run-Game | Should -Be 0
        $manifest = $script:ManifestJson | ConvertFrom-Json
        $manifest.gateSets.prBody.roadmap = $true
        $manifest | ConvertTo-Json -Depth 30 | Set-Content $script:ManifestPath
        Run-Game | Should -Be 0
        $manifest.gateSets.prBody.PSObject.Properties.Remove('roadmap')
        $manifest | ConvertTo-Json -Depth 30 | Set-Content $script:ManifestPath
        Run-Game | Should -Be 0
        Set-Changed @('docs/note.md')
        Run-Readability | Should -Be 0
    }
    It 'accepts the real linked-issue partial task form' {
        $script:Body = "Fixes-partial #1`ngolden-run: 2026-10-24 green"
        $script:Issues['1'].labels = @(@{ name = 'umbrella' })
        Run-Game | Should -Be 0
    }
    It 'preserves live-check classes, comments and skip refusal after the migration' {
        $oldKey = [regex]::Unescape('\u0073tudio')
        $old = $script:LegacyManifestJson | ConvertFrom-Json -AsHashtable
        $old.gateSets.prBody[$oldKey].carryOver = @()
        $old | ConvertTo-Json -Depth 30 | Set-Content $script:ManifestPath
        & "$script:Root/scripts/migrations/4095-live-check.ps1" -TargetPath $script:Game
        $migrated = Get-Content -Raw $script:ManifestPath
        $policy = ($migrated | ConvertFrom-Json -AsHashtable).gateSets.prBody
        $policy.Contains($oldKey) | Should -BeFalse
        $policy.liveCheck.evidenceLine | Should -BeExactly $script:LiveLine
        $policy.liveCheck.carryOver.Count | Should -Be 0
        $policy.liveCheck.include | Should -Be $old.gateSets.prBody[$oldKey].include
        $policy.liveCheck.exclude | Should -Be $old.gateSets.prBody[$oldKey].exclude
        & "$script:Root/scripts/migrations/4095-live-check.ps1" -TargetPath $script:Game
        (Get-Content -Raw $script:ManifestPath) | Should -BeExactly $migrated

        # Replay the same PR inputs and verdicts characterized by the pre-migration suite.
        $script:Files = @(@{ filename = 'src/features/weapon/client.lua'; status = 'modified' })
        $script:Body = "Closes #1`n$script:LiveLine phone check shows the weapon"
        Run-Game | Should -Be 1
        $script:Comments = @(@{ body = '![phone](https://example.invalid/frame.png)' })
        Run-Game | Should -Be 0
        $script:Body = "Closes #1`n$script:LiveLine not checked in $script:LegacyTool"
        Run-Game | Should -Be 1
        $script:Body = "Closes #1`n$script:LiveLine skip - $script:LegacyTool unavailable in this run"
        Run-Game | Should -Be 1
        $script:Body = "Closes #1`n$script:LiveLine skip - pure data refactor without a visible change"
        Run-Game | Should -Be 0
        $script:Body = "Closes #1`n$script:LiveLine phone check shows the weapon"
        $script:Comments = @(@{ body = 'World-Text-Readback: {"guis":[{"ClassName":"BillboardGui","Path":"Workspace.Label","Enabled":true,"Text":"Hit"}]}' })
        Run-Game | Should -Be 1
    }
    It 'uses the configured literal evidence line and requires a frame when no readability script is configured' {
        $manifest = $script:ManifestJson | ConvertFrom-Json -AsHashtable
        $manifest.gateSets.prBody.liveCheck = [ordered]@{
            enabled = $true
            include = @('^src/ui/.*\.js$')
            evidenceLine = 'Preview (phone):'
            alternateEvidenceLine = 'Text sample:'
        }
        $manifest | ConvertTo-Json -Depth 30 | Set-Content $script:ManifestPath
        Set-Changed @('src/ui/label.js')
        $script:Body = "Closes #1`nPreview phone: checked the label`n![view](https://example.invalid/frame.png)"
        Test-Red { Run-Game } 'live-check' 'the label is literal and comes from the policy'
        $script:Body = "Closes #1`nPreview (phone): checked the label`nText sample: {`"text`":`"Ready`"}"
        Test-Red { Run-Game } 'live-check' 'alternate evidence needs a consumer predicate'
        $script:Body += "`n![view](https://example.invalid/frame.png)"
        Run-Game | Should -Be 0
    }
    It 'checks golden-run classes: classes, room form and markers' {
        $skip = "$script:LiveLine skip - golden-run class case, no visible change here"
        $full = 'golden-run: 2026-10-23 green'
        $room = 'golden-run-room: 2026-10-23 green room=boss_den difficulty=3'
        foreach ($path in @('src/content/golden/sample_room/unit.lua', 'src/core/assembly/Assembler.lua',
            'src/features/routing/graphlayout.lua', 'src/features/routing/branchrules.lua',
            'src/features/routing/barrierconfig.lua', 'places/sample/run/golden.lua',
            'places/sample/run/waypoints.lua', 'places/sample/run/config.lua')) {
            foreach ($paths in @(@($path), @('places/lobby/default.project.json', $path))) {
                Set-Changed $paths
                $script:Body = "Closes #1`n$skip`n$room"
                Test-Red { Run-Game } 'golden-run-line' "full class $($paths -join ',') does not take room evidence"
                $script:Body = "Closes #1`n$skip`n$full"
                Run-Game | Should -Be 0 -Because "full class $($paths -join ',') takes golden-run"
            }
        }
        foreach ($path in @('src/core/combat/domain.lua', 'src/core/boss/contract.lua',
            'places/sample/run/livehooks.lua', 'places/lobby/default.project.json')) {
            Set-Changed @($path)
            $script:Body = "Closes #1`n$skip"
            Test-Red { Run-Game } 'golden-run-line' "room class $path needs a line"
            $script:Body = "Closes #1`n$skip`n$room"
            Run-Game | Should -Be 0 -Because "room class $path takes golden-run-room"
        }
        Set-Changed @('places/run/default.project.json')
        foreach ($line in @('golden-run-room: green room=x difficulty=1', 'golden-run-room: 2026-10-23 green',
            'golden-run-room: 2026-10-23 green room=x difficulty=4', 'golden-run: green', 'golden-run: 2026-10-13',
            "* $full", "+ $full", "1. $full")) {
            $script:Body = "Closes #1`n$line"
            Test-Red { Run-Game } 'golden-run-line' $line
        }
        $script:Body = "Closes #1`ngolden-run: 2026-10-13 red"
        Run-Game | Should -Be 0
        Set-Changed @('docs/x.md', 'places/run/default.project.json')
        $script:Body = 'Closes #1'
        Test-Red { Run-Game } 'golden-run-line' 'a class path that is not first still needs the line'
        Set-Changed @('src/core/lobby/domain.lua', 'docs/x.md', 'src/content/items/bull_hammer/unit.lua')
        $script:Body = "Closes #1`n$skip"
        Run-Game | Should -Be 0
    }
    It 'accepts golden-run result words in English and in the legacy Russian form' {
        $skip = "$script:LiveLine skip - golden-run class case, no visible change here"
        Set-Changed @('places/run/default.project.json')
        foreach ($line in @('golden-run: 2026-10-24 green', 'golden-run: 2026-10-24 red',
            "golden-run: 2026-10-24 $script:RuGreen", "golden-run: 2026-10-24 $script:RuRed")) {
            $script:Body = "Closes #1`n$skip`n$line"
            Run-Game | Should -Be 0 -Because "full class takes '$line'"
        }
        foreach ($line in @('golden-run: 2026-10-24 greenish', 'golden-run: 2026-10-24 passed', '- golden-run: 2026-10-24 green')) {
            $script:Body = "Closes #1`n$skip`n$line"
            Test-Red { Run-Game } 'golden-run-line' $line
        }
        Set-Changed @('src/core/combat/domain.lua')
        foreach ($line in @('golden-run-room: 2026-10-24 green room=sample_room difficulty=2',
            'golden-run-room: 2026-10-24 red room=sample_room difficulty=1',
            "golden-run-room: 2026-10-24 $script:RuGreen room=sample_room difficulty=2")) {
            $script:Body = "Closes #1`n$skip`n$line"
            Run-Game | Should -Be 0 -Because "room class takes '$line'"
        }
        $script:Body = "Closes #1`n$skip`ngolden-run-room: 2026-10-24 green room=sample_room difficulty=4"
        Test-Red { Run-Game } 'golden-run-line' 'difficulty out of range stays red in English too'
    }
    It 'refuses English unavailable and not-performed phrases like their Russian twins' {
        $frame = '![f](https://github.com/user-attachments/assets/abc)'
        $golden = "golden-run: 2026-10-24 green`n## New tests`nweapon.spec.lua: class inputs only, no test code."
        Set-Changed @('src/features/weapon/server.lua', 'src/features/weapon/weapon.spec.lua')
        foreach ($line in @("$script:LiveLine skip - ran without $script:LegacyTool this time", "$script:LiveLine skip - no ${script:LegacyTool}s, empty list",
            "$script:LiveLine skip - $script:LegacyTool is held by another worker", "$script:LiveLine not captured in $script:LegacyTool, the owner will check`n$frame")) {
            $script:Body = "Closes #1`n$golden`n$line"
            Test-Red { Run-Game } 'live-check' $line
        }
        $script:Body = "Closes #1`n$golden`n$script:LiveLine skip - only a local variable rename, behaviour unchanged"
        Run-Game | Should -Be 0
    }
    It 'checks live-check classes and refusals' {
        $frame = '![f](https://github.com/user-attachments/assets/abc)'
        $seen = "$script:LiveLine the sabre swings at the dummy"
        $golden = "golden-run: 2026-10-24 green`n## New tests`nweapon.spec.lua, w.spec.lua, a.spec.lua: class inputs only, no test code."
        foreach ($path in @('src/features/weapon/server.lua', 'src/core/combat/hit.lua', 'src/content/room/a/unit.lua',
            'places/sample/run/doors.lua', 'src\features\weapon\client.lua', 'src/features/weapon/clips_sabre.lua')) {
            Set-Changed @($path, 'src/features/weapon/weapon.spec.lua', 'docs/a.md')
            $script:Body = "Closes #1`n$golden"
            Test-Red { Run-Game } 'live-check' "$path is visible behaviour"
            $script:Body = "Closes #1`n$golden`n$seen`n$frame"
            Run-Game | Should -Be 0 -Because "$path with a line and a frame"
        }
        $script:Body = "Closes #1`n$golden"
        Set-Changed @('src/features/w/domain.lua', 'src/features/w/config.lua', 'src/features/w/w.spec.lua',
            'src/content/room/a/a.spec.lua', 'docs/a.md', 'scripts/x.ps1', 'tests/run.lua', 'src/features/w/README.md',
            'places/run/default.project.json', 'AGENTS.md', 'src/content/room/a/assets.json')
        Run-Game | Should -Be 0
        Set-Changed @('src/features/weapon/server.lua')
        $script:Comments = @(@{ body = '<img src="https://x/y.png">' })
        $script:Body = "Closes #1`n$golden`n$seen"
        Run-Game | Should -Be 0
        $script:Body = "Closes #1`n$golden"
        Test-Red { Run-Game } 'live-check' 'a frame without a line is not evidence'
        $script:Comments = @()
        # Legacy Russian refusal phrases are built from code points.
        foreach ($line in @("$script:LiveLine $([regex]::Unescape('\u043d\u0435 \u0432\u044b\u043f\u043e\u043b\u043d\u0435\u043d'))`n$frame", "$script:LiveLine $([regex]::Unescape("\u043d\u0435 \u043f\u0440\u043e\u0432\u0435\u0440\u0435\u043d\u043e \u0432 $script:LegacyTool, \u043f\u0440\u043e\u0432\u0435\u0440\u0438\u0442 \u0432\u043b\u0430\u0434\u0435\u043b\u0435\u0446"))`n$frame",
            "$script:LiveLine not run in $script:LegacyTool yet`n$frame", "$script:LiveLine $script:RuUnavailable`n$frame",
            "$script:LiveLine skip - list_local_${script:LegacyTool}s returned zero", "$script:LiveLine skip - $([regex]::Unescape('\u0441\u0442\u0443\u0434\u0438\u0439 \u043d\u0435\u0442, \u043f\u0443\u0441\u0442\u043e\u0439 \u0441\u043f\u0438\u0441\u043e\u043a'))", "$script:LiveLine skip - $([regex]::Unescape("$script:LegacyTool \u0437\u0430\u043d\u044f\u0442\u0430 \u0434\u0440\u0443\u0433\u0438\u043c \u0440\u0430\u0431\u043e\u0442\u043d\u0438\u043a\u043e\u043c"))",
            "$script:LiveLine skip")) {
            $script:Body = "Closes #1`n$golden`n$line"
            Test-Red { Run-Game } 'live-check' $line
        }
        $script:Body = "Closes #1`n$golden" + "`n$script:LiveLine skip - only a local variable name, behaviour unchanged"
        Run-Game | Should -Be 0
    }
    It 'preserves readability profile classes, release frames and consumer readback' {
        $child = "$script:RuChild - the case checks live evidence only`n## New tests`ngems.spec.lua, A.spec.lua, Returning.spec.lua: class inputs only, no test code."
        $seen = "$script:LiveLine Pip digs at the crystal, +1 above him"
        foreach ($path in @('src/probe/client/ProbeHUD.lua', 'src/probe/server/world/ProbeWorld.lua',
            'src/features/pip-chest/server.lua', 'src/features/hero-gear/client.lua', 'src\features\gems\showcase.lua')) {
            Set-Changed @($path)
            $script:Body = "Closes #1`n$child"
            Test-Red { Run-Readability } 'live-check' "$path is visible behaviour"
            $script:Body = "Closes #1`n$child`n$seen`n![f](https://x/y.png)"
            Run-Readability | Should -Be 0 -Because "$path with a line and a frame"
        }
        $script:Body = "Closes #1`n$child"
        Set-Changed @('src/features/gems/domain.lua', 'src/features/gems/config.lua', 'src/features/gems/gems.spec.lua',
            'src/features/gems/README.md', 'src/features/features-client.project.json', 'scripts/x.ps1', 'docs/a.md',
            'GAME.md', 'tests/probe/A.spec.lua', 'src/probe/domain/Pricing.lua')
        Run-Readability | Should -Be 0
        # The Pip helper PR as merged: visible files, the unavailable claim, no frame.
        Set-Changed @('GAME.md', 'src/probe/server/actions/ProbeActions.lua', 'src/probe/server/world/ProbeWorld.lua',
            'src/probe/shared/EconomyConfig.lua', 'tests/probe/Returning.spec.lua')
        $script:Body = "Part of #2321. Closes #1`n$child`n## Check`n- $script:LegacyTool MCP unavailable in the run: AC-1 not checked by eye."
        Test-Red { Run-Readability } 'live-check' 'see the body above'
        $script:Body = "Closes #1`n$child`n$script:LiveLine $script:RuUnavailable`n![f](https://x/y.png)"
        Test-Red { Run-Readability } 'live-check' 'see the body above'
        # Kit/tools/pr-frames.ps1 links frames from the `frames` release.
        $script:Body = "Closes #1`n$child`n$seen"
        Test-Red { Run-Readability } 'live-check' 'see the body above'
        $script:Body += "`n![view](https://github.com/o/r/releases/download/frames/r-1-20261014T120000000-a.png)"
        Run-Readability | Should -Be 0
        $world = '{"guis":[{"Path":"Workspace.PipChestSign","ClassName":"BillboardGui","Enabled":true,"Text":"Pip gift"}]}'
        $line = "$script:LiveLine Client Play: read the chest sign text"
        foreach ($block in @("World-Text-Readback: $world", "World-Text-Readback:`n``````json`n$world`n``````",
            ('World-Text-Readback: ' + $world.Replace('BillboardGui', 'SurfaceGui').Replace('[{', '[{"Enabled":false},{')))) {
            $script:Body = "Closes #1`n$child`n$line`n$block"
            Run-Readability | Should -Be 0 -Because $block
        }
        foreach ($block in @('', 'World-Text-Readback: not JSON', 'World-Text-Readback: {"guis":[]}',
            ('World-Text-Readback: ' + $world.Replace('true', 'false')), ('World-Text-Readback: ' + $world.Replace('Pip gift', '  ')),
            ('World-Text-Readback: ' + $world.Replace('true', '"true"')), ('World-Text-Readback: ' + $world.Replace('"Pip gift"', '42')),
            ('World-Text-Readback: ' + $world.Replace('BillboardGui', 'ScreenGui')),
            ('World-Text-Readback: ' + $world.Replace('Workspace.PipChestSign', '')),
            ('World-Text-Readback: ' + $world.Replace('[{', '{').Replace('}]', '}')), $world,
            'World-Text-Readback: {"guis":[{"Path":"Workspace.A","ClassName":"BillboardGui","Enabled":true,"Text":""},{"Path":"Workspace.B","ClassName":"SurfaceGui","Enabled":false,"Text":"gift"}]}')) {
            $script:Body = "Closes #1`n$child`n$line`n$block"
            $reason = if ($block -like 'World-Text-Readback:*') { 'readability' } else { 'live-check' }
            Test-Red { Run-Readability } $reason $block
        }
        $script:Body = "Closes #1`n$child`n$line`nWorld-Text-Readback:"
        $script:Comments = @(@{ body = $world })
        Test-Red { Run-Readability } 'readability' 'JSON is never joined across separate comments'
        $script:Body = "Closes #1`n$child`n$line"
        $script:Comments = @(@{ body = "World-Text-Readback: $world" })
        Run-Readability | Should -Be 0
        $script:Comments = @()
        foreach ($text in @("World-Text-Readback: $world", "$script:LiveLine $script:RuUnavailable`nWorld-Text-Readback: $world")) {
            $script:Body = "Closes #1`n$child`n$text"
            Test-Red { Run-Readability } 'live-check' $text
        }
    }
    It 'checks the proposed local body using the same consumer policy' {
        $bodyFile = Join-Path $TestDrive 'proposed.md'
        Set-Content $bodyFile "Closes #1`n- golden-run: 2026-10-24 green"
        Mock Get-GitOutput {
            param($GitArgs)
            $lines = if ($GitArgs -contains 'merge-base') { @('base') }
                elseif ($GitArgs -contains 'rev-parse') { @(('a' * 40)) }
                elseif ($GitArgs -contains 'ls-files') { @() }
                else { @('src/core/combat/domain.js') }
            @{ ExitCode = 0; Lines = $lines }
        }
        Invoke-PrBodyCheckMain -BodyFile $bodyFile -Repo 'owner/game' -RepoRoot $script:Game | Should -Be 1
        Set-Content $bodyFile "Closes #1`ngolden-run: 2026-10-24 green"
        Invoke-PrBodyCheckMain -BodyFile $bodyFile -Repo 'owner/game' -RepoRoot $script:Game | Should -Be 0
    }
    It 'reports a pending independent read before publication and still fails a missing or stale one after it' {
        $file = Join-Path $script:Readability 'kit/tools/readability-check.ps1'
        $original = Get-Content -Raw $file
        try {
            # Synthetic Blind-Read predicate: a receipt comment must name the current head.
            @'
function Test-ReadabilityEvidence {
    param($Pr, $Comments)
    foreach ($c in $Comments) { if ($c.body -ceq "Blind-Read: $($Pr.headRefOid)") { return $null } }
    return 'no Blind-Read comment with current head'
}
'@ | Set-Content $file
            Mock Get-GitOutput {
                param($GitArgs)
                $lines = if ($GitArgs -contains 'merge-base') { @('base') }
                    elseif ($GitArgs -contains 'rev-parse') { @($script:Head) }
                    elseif ($GitArgs -contains 'ls-files') { @() }
                    else { @('src/probe/client/ProbeHUD.lua') }
                @{ ExitCode = 0; Lines = @($lines) }
            }
            Set-Changed @('src/probe/client/ProbeHUD.lua')
            $script:Body = @('Closes #1', "$script:RuChild - a reader line", "$script:LiveLine Pip digs at the crystal, +1 above him",
                '![after](https://github.com/o/r/releases/download/frames/r-1-a.png)') -join [char]10
            $bodyFile = Join-Path $TestDrive 'visible.md'
            Set-Content $bodyFile $script:Body
            $commentsFile = Join-Path $TestDrive 'comments.json'
            # Before publication: no comments, so the read is pending and the check passes.
            $log = Invoke-PrBodyCheckMain -BodyFile $bodyFile -Repo 'owner/game' -RepoRoot $script:Readability 6>&1
            $log[-1] | Should -Be 0
            ($log | Out-String) | Should -Match 'independent read pending; it is done after publication'
            ($log | Out-String) | Should -Not -Match '::error::'
            foreach ($stale in @('', ('b' * 40))) {
                # With proposed comments, and on a published PR, a missing or stale read still fails.
                $comments = if ($stale) { @(@{ body = "Blind-Read: $stale" }) } else { @() }
                ConvertTo-Json -InputObject @($comments) -Depth 5 | Set-Content $commentsFile
                Test-Red { Invoke-PrBodyCheckMain -BodyFile $bodyFile -CommentsFile $commentsFile -Repo 'owner/game' -RepoRoot $script:Readability } 'readability' "proposed comments, stale head '$stale'"
                $script:Comments = @($comments)
                Test-Red { Run-Readability } 'readability' "published PR, stale head '$stale'"
            }
            $receipt = @{ body = "Blind-Read: $script:Head" }
            ConvertTo-Json -InputObject @($receipt) -Depth 5 | Set-Content $commentsFile
            Invoke-PrBodyCheckMain -BodyFile $bodyFile -CommentsFile $commentsFile -Repo 'owner/game' -RepoRoot $script:Readability | Should -Be 0
            $script:Comments = @($receipt)
            Run-Readability | Should -Be 0
        } finally {
            Set-Content $file $original
        }
    }
    It 'returns red and green from the actual consumer CLI using current API responses' {
        $cache = @{}
        $sep = [char]0x1f
        $cache[(@('api', 'repos/owner/game/pulls/42/files', '--paginate', '--slurp') -join $sep)] =
            (ConvertTo-Json -InputObject @($script:Files))
        $cache[(@('api', 'repos/owner/game/issues/42/comments', '--paginate', '--slurp') -join $sep)] = '[]'
        $cache[(@('api', 'repos/owner/game/issues/1') -join $sep)] = ($script:Issues['1'] | ConvertTo-Json -Depth 10)
        $file = Join-Path $TestDrive 'consumer-api.json'
        $saved = $env:ANWISA_GH_PREFETCH
        try {
            $env:ANWISA_GH_PREFETCH = $file
            foreach ($prefix in @('- ', '')) {
                $cache[(@('api', 'repos/owner/game/pulls/42') -join $sep)] =
                    (@{ body = "Closes #1`n${prefix}golden-run: 2026-10-24 green"; labels = @(); head = @{ sha = ('a' * 40) } } | ConvertTo-Json -Depth 10)
                $cache | ConvertTo-Json -Depth 10 | Set-Content $file
                $output = & pwsh -NoProfile -File "$script:Root/scripts/pr-body-check.ps1" -PRNumber 42 -Repo 'owner/game' -RepoRoot $script:Game
                $LASTEXITCODE | Should -Be $(if ($prefix) { 1 } else { 0 }) -Because ($output -join "`n")
            }
        }
        finally { $env:ANWISA_GH_PREFETCH = $saved }
    }

    It 'uses trusted base policy and live comments without a consumer checkout' {
        $script:Base = 'c' * 40
        $script:ReceiptHead = 'b' * 40
        $script:Body = "Closes #1`n$script:LiveLine visible HUD`n![view](https://x/y.png)"
        Set-Changed @('src/probe/client/ProbeHUD.lua')
        $script:Comments = @(@{ body = 'Blind-Read'; head = $script:ReceiptHead })
        $script:Proof = @{
            status = 'ahead'
            base_commit = @{ sha = $script:ReceiptHead }
            merge_base_commit = @{ sha = $script:ReceiptHead }
            files = @(@{ filename = 'docs/fixture.md'; status = 'modified' })
        }
        $policy = Get-Content -LiteralPath $script:ReadabilityManifestPath -Raw | ConvertFrom-Json
        $policy.gateSets.prBody.liveCheck.carryOver = @('docs/**')
        $script:ApiManifest = $policy | ConvertTo-Json -Depth 30
        $script:Predicate = @'
function Test-ReadabilityEvidence {
    param($Pr, $Comments, [scriptblock]$AcceptHead)
    foreach ($receipt in $Comments) {
        if ($receipt.head -ceq $Pr.headRefOid -or (& $AcceptHead $receipt.head)) { return $null }
    }
    return 'no independent read for this head'
}
'@
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            $path = $GhArgs[1]
            $data = switch -Wildcard ($path) {
                "*/pulls/42" {
                    @{ state = 'open'; body = $script:Body; labels = @(); head = @{ sha = $script:Head }
                       changed_files = $script:Files.Count; base = @{ sha = $script:Base; repo = @{ full_name = 'owner/game' } } }
                }
                "*/contents/.anwisa/factory.json?ref=$script:Base" {
                    @{ type = 'file'; encoding = 'base64'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script:ApiManifest)) }
                }
                "*/contents/kit/tools/readability-check.ps1?ref=$script:Base" {
                    @{ type = 'file'; encoding = 'base64'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script:Predicate)) }
                }
                "*/compare/$script:ReceiptHead...$($script:Head)?per_page=1" { $script:Proof }
                '*/files' { ,@($script:Files) }
                '*/comments' { ,@($script:Comments) }
                '*/issues/1' { $script:Issues['1'] }
                default { throw "Unexpected API request $path" }
            }
            $json = (ConvertTo-Json -InputObject $data -Depth 30) -creplace '\.lua\b', ".$script:LegacySource"
            @{ ExitCode = 0; Output = $json; StdErr = '' }
        }
        $run = { Invoke-PrBodyCheckMain -ConsumerCI -PRNumber 42 -Repo 'owner/game' -RepoRoot (Join-Path $TestDrive 'absent') }
        & $run | Should -Be 0
        $script:Proof.files[0].status = 'renamed'
        $script:Proof.files[0].previous_filename = 'src/probe/client/ProbeHUD.lua'
        Test-Red $run 'readability' 'both sides of a rename must be permitted'
        $script:Proof.files = @($script:Proof.files[0]) * 300
        $script:Proof.files[0].previous_filename = 'docs/old.md'
        Test-Red $run 'readability' 'a capped comparison cannot prove all affected paths'
        $script:Proof.files = @()
        $script:Proof.merge_base_commit.sha = $script:Base
        Test-Red $run 'readability' 'the previous read must be an ancestor'
        $script:Proof.merge_base_commit.sha = $script:ReceiptHead
        $script:Comments = @()
        Test-Red $run 'readability' 'a deleted comment no longer supplies a receipt'
    }
    It 'fails closed on missing policy and comments API failure' {
        $manifest = $script:ManifestJson | ConvertFrom-Json
        $manifest.gateSets.prBody = $null
        $manifest | ConvertTo-Json -Depth 30 | Set-Content $script:ManifestPath
        Run-Game | Should -Be 2
        Set-Content $script:ManifestPath $script:ManifestJson
        Mock Invoke-Gh { @{ ExitCode = 1; Output = ''; StdErr = 'offline' } } -ParameterFilter { $GhArgs[1] -like '*/comments' }
        Run-Game | Should -Be 2
    }
    It 'refuses the legacy Russian New tests heading and keeps the legacy Neighbouring cases heading in consumer bodies' {
        Set-Changed @('src/core/combat/domain.lua', 'tests/game/Combat.spec.lua')
        $answers = 'Combat.spec.lua protects the hit contract; dropping the call turns it red; no existing case covers it; no seam.'
        $script:Body = "Closes #1`ngolden-run: 2026-10-24 green`n## $script:RuNewTests`n$answers"
        $log = Run-Game 6>&1
        $log[-1] | Should -Be 1 -Because 'consumer bodies must also use ## New tests'
        ($log | Out-String) | Should -Match 'pr-body \[new-tests\]'
        ($log | Out-String) | Should -Match '## New tests'
        $script:Body = "Closes #1`ngolden-run: 2026-10-24 green`n## New tests`n$answers"
        Run-Game | Should -Be 0
        $script:Issues['1'].labels += @{ name = 'type:defect' }
        Test-Red { Run-Game } 'neighbor-cases' 'a defect still needs the neighbours section'
        $script:Body += "`n## $script:RuNeighbours`n- Empty input: rejected."
        Run-Game | Should -Be 0
    }

}

Describe 'pr-body review contract' {
    BeforeAll {
        $script:Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $script:Check = Join-Path $script:Root 'scripts/pr-body-check.ps1'
        . $script:Check -BodyFile unused
        function Run-Body { Invoke-PrBodyCheckMain -PRNumber 42 -Repo 'owner/repo' }
    }
    BeforeEach {
        $script:Body = 'Closes #1'
        $script:Files = @()
        $script:Issue = @{ number = 1; labels = @(); state = 'open' }
        $script:PrLabels = @()
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            $path = $GhArgs[1]
            $data = if ($path -like '*/files') { @($script:Files) }
                elseif ($path -like '*/issues/*') { $script:Issue }
                else { @{ body = $script:Body; labels = $script:PrLabels } }
            return @{ ExitCode = 0; Output = (ConvertTo-Json -InputObject $data -Depth 12); StdErr = '' }
        }
    }
    It 'rejects an unlinked body with a named check and exit 1' {
        $script:Body = 'A useful change, no task.'
        $log = Run-Body 6>&1
        $log[-1] | Should -Be 1
        ($log | Out-String) | Should -Match 'pr-body \[linked-issue\]'
    }
    It 'does not treat code examples or HTML comments as a link' {
        $script:Body = '<!-- Closes #1 -->' + "`n" + '`Closes #1`'
        Run-Body | Should -Be 1
    }
    It 'rejects a PR used as a task and preserves the no-issue exception' {
        $script:Issue.pull_request = @{ url = 'https://example.invalid' }
        Run-Body | Should -Be 1
        $script:Body = 'An emergency revert.'
        $script:PrLabels = @(@{ name = 'no-issue' })
        Run-Body | Should -Be 0
        $script:Body = 'The earlier probe setup fixes (then cleanup).'
        $script:Issue.labels = @(@{ name = 'type:defect' })
        Run-Body | Should -Be 0
    }

    It 'requires rationale for test code, but not removed tests or fixture data' {
        $script:Files = @(@{ filename = 'scripts/tests/foo.tests.ps1'; status = 'modified' })
        Run-Body | Should -Be 1
        $script:Body += "`n## New tests`nfoo.tests.ps1"
        Run-Body | Should -Be 1
        $script:Files = @(@{ filename = 'scripts/tests/foo.tests.ps1'; status = 'removed' },
                          @{ filename = 'scripts/tests/fixtures/data.json'; status = 'added' })
        Run-Body | Should -Be 0
    }
    It 'needs no answers for sample trees, helpers and runners, but does for test files' {
        $support = @('tests/gates/arch-require-tree/tree/src/features/loot/client.lua',
            'scripts/tests/_architecture-check.ps1', 'tests/lib/testkit.lua',
            'tests/fixtures/game/places/Main.lua', 'tests/kit/probe.lua',
            'scripts/tests/helpers/invoke-pester-selfrun.ps1', 'tests/run.ps1', 'tests/run-tests.sh')
        $script:Files = @($support | ForEach-Object { @{ filename = $_; status = 'modified' } })
        Run-Body | Should -Be 0
        foreach ($test in @('tests/acceptance/RespawnAcceptance.js', 'src/x.spec.lua',
            'scripts/tests/fixtures/anwisa-template/test_template.py', 'tests/harness/Probe.selftest.lua',
            'tests/helpers/probe.test.lua', 'tests/src/client.spec.lua')) {
            $script:Files = @($support + $test | ForEach-Object { @{ filename = $_; status = 'modified' } })
            $script:Body = 'Closes #1'
            $log = Run-Body 6>&1
            $log[-1] | Should -Be 1 -Because "$test is a test file"
            ($log | Out-String) | Should -Match '\[new-tests\]'
            # Only the test file must be named; the support files beside it need no answers.
            $script:Body = "Closes #1`n## New tests`nShared answers for the changed test."
            ($log = Run-Body 6>&1)[-1] | Should -Be 1
            ($log | Out-String) | Should -Match "name '$([regex]::Escape([IO.Path]::GetFileName($test)))'"
        }
    }
    It 'accepts paragraph neighbour labels and bounds their content at the next heading' {
        $script:Issue.labels = @(@{ name = 'type:defect' })
        foreach ($label in @('Neighbouring cases:', '**Neighbouring cases:**', '**Neighbouring cases**:', 'Neighbor cases:')) {
            $script:Body = "Closes #1`n$label empty inputs are rejected."
            Run-Body | Should -Be 0
            $script:Body = "Closes #1`n$label`n- Empty input: rejected."
            Run-Body | Should -Be 0
            $script:Body = "Closes #1`n$label`n<!-- placeholder -->`n## Validation`nOther prose."
            Run-Body | Should -Be 1
        }
    }
    It 'accepts joint prose, tables and subheadings without counting numbered lines' {
        $script:Files = @(@{ filename = 'scripts/tests/a.tests.ps1'; status = 'modified' },
                          @{ filename = 'scripts/tests/fixtures/test_b.py'; status = 'added' })
        $script:Body += @'

## New tests
### Shared answers
| Files | Contract | Regression | Existing gap | Seam |
|---|---|---|---|---|
| a.tests.ps1, test_b.py | CLI refusal | Skipping the call | No CLI coverage | None |
'@
        Run-Body | Should -Be 0
        $script:Body = $script:Body.Replace('test_b.py', 'other.py')
        Run-Body | Should -Be 1
    }
    It 'requires nonempty neighbours only for defects, accepts prose and one-case reasoning' {
        $script:Issue.labels = @(@{ name = 'type:defect' })
        Run-Body | Should -Be 1
        $script:Body += "`n## Neighbouring cases`n<!-- fill here -->"
        Run-Body | Should -Be 1
        $script:Body += "`nClass = one case, because the only input has this contract."
        Run-Body | Should -Be 0
        $script:Body = "Closes #1`n## Neighboring cases`nThe empty body also fails; a populated body passes."
        Run-Body | Should -Be 0
    }
    It 'fails closed on API errors, separately from body refusals' {
        Mock Invoke-Gh { return @{ ExitCode = 1; StdErr = 'offline'; Output = '' } }
        Run-Body | Should -Be 2
    }
    It 'refuses the legacy Russian headings in anwisa bodies' {
        # "New tests" and "Neighbouring cases" in Russian, built from code points.
        $newTests = [regex]::Unescape('\u041d\u043e\u0432\u044b\u0435 \u0442\u0435\u0441\u0442\u044b')
        $neighbours = [regex]::Unescape('\u0421\u043e\u0441\u0435\u0434\u043d\u0438\u0435 \u0441\u043b\u0443\u0447\u0430\u0438')
        $script:Files = @(@{ filename = 'scripts/tests/foo.tests.ps1'; status = 'modified' })
        $answers = 'foo.tests.ps1 protects the CLI; removing the call fails; existing coverage skips it; no seam.'
        $script:Body = "Closes #1`n## $newTests`n$answers"
        Run-Body | Should -Be 1
        $script:Body = "Closes #1`n## New tests`n$answers"
        Run-Body | Should -Be 0
        $script:Issue.labels = @(@{ name = 'type:defect' })
        $script:Body += "`n## $neighbours`n- Empty input: rejected."
        Run-Body | Should -Be 1
        $script:Body = $script:Body.Replace("## $neighbours", '## Neighbouring cases')
        Run-Body | Should -Be 0
    }
    It 'checks the proposed file and the local diff, not the published body' {
        $path = Join-Path $TestDrive 'body.md'
        Set-Content $path "Closes #1`n## New tests`nlocal.tests.ps1: protects the CLI; removing the call fails; existing coverage skips it; no seam."
        Mock Get-GitOutput {
            param($GitArgs)
            $lines = if ($GitArgs -contains 'merge-base') { @('base') }
                     elseif ($GitArgs -contains 'ls-files') { @('scripts/tests/local.tests.ps1') }
                     else { @() }
            return @{ ExitCode = 0; Lines = $lines }
        }
        Invoke-PrBodyCheckMain -BodyFile $path -Repo 'owner/repo' -RepoRoot $script:Root | Should -Be 0
        Should -Invoke Invoke-Gh -Times 0 -ParameterFilter { $GhArgs[1] -like '*/pulls/*' }
    }
    It 'returns exit 1 from the actual CLI before publication when the body has no task' {
        $path = Join-Path $TestDrive 'unlinked.md'
        Set-Content $path 'No linked task.'
        # The CLI compares with origin/main by default. The checkout running this test may have no
        # such ref (a one-commit copy, a CI merge-ref checkout), so the case brings its own.
        $checkout = Join-Path $TestDrive 'unlinked-checkout'
        git init --quiet $checkout
        git -C $checkout -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false `
            commit --quiet --no-verify --allow-empty -m 'made-up base'
        git -C $checkout update-ref refs/remotes/origin/main HEAD
        $LASTEXITCODE | Should -Be 0
        $output = & pwsh -NoProfile -File $script:Check -BodyFile $path -Repo 'owner/repo' -RepoRoot $checkout
        $LASTEXITCODE | Should -Be 1
        ($output -join "`n") | Should -Match '\[linked-issue\]'
    }
    It 'runs the actual published CLI against the ordinary API prefetch transport' {
        $pr = @{ body = 'Closes #1'; files = @(); issue = @{ number = 1; state = 'open'; labels = @() } }
        $cache = @{}
        $cache[(@('api', 'repos/owner/repo/pulls/42') -join [char]0x1f)] =
            (@{ body = $pr.body; labels = @() } | ConvertTo-Json -Depth 8)
        $cache[(@('api', 'repos/owner/repo/pulls/42/files', '--paginate', '--slurp') -join [char]0x1f)] =
            (ConvertTo-Json -InputObject @($pr.files) -Depth 8)
        $cache[(@('api', "repos/owner/repo/issues/$($pr.issue.number)") -join [char]0x1f)] =
            ($pr.issue | ConvertTo-Json -Depth 8)
        $path = Join-Path $TestDrive 'api.json'
        $cache | ConvertTo-Json -Depth 12 | Set-Content $path
        $saved = $env:ANWISA_GH_PREFETCH
        try {
            $env:ANWISA_GH_PREFETCH = $path
            $output = & pwsh -NoProfile -File $script:Check -PRNumber 42 -Repo 'owner/repo'
            $LASTEXITCODE | Should -Be 0
            ($output -join "`n") | Should -Match 'pr-body:.*passed'
        }
        finally { $env:ANWISA_GH_PREFETCH = $saved }
    }
    It 'wires an API-based light pr-body job to all four PR events' {
        $yaml = Get-Content -Raw (Join-Path $script:Root '.github/workflows/pr-gates.yml')
        $yaml | Should -Match 'types: \[opened, edited, reopened, synchronize\]'
        $job = [regex]::Match($yaml, '(?ms)^  pr-body:\r?\n.*?(?=^  [a-z][\w-]*:|\z)').Value
        $job | Should -Match "runs-on: \$\{\{ [^\r\n]* \|\| 'gates' \}\}"
        $job | Should -Match 'timeout-minutes: 10'
        $job | Should -Match 'scripts/pr-body-check.ps1 -PRNumber'
        $job | Should -Not -Match 'event.pull_request.body|continue-on-error|(?m)^    if:'
        $job | Should -Match '(?m)^      - name: pr-body\r?\n        run: pwsh '
    }
}
