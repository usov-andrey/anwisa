#Requires -Version 7
# scripts/issue-search.ps1: one gh search call, at most 10 lines "#N state title".

BeforeAll {
    $script:Script = Join-Path (Split-Path -Parent $PSScriptRoot) 'issue-search.ps1'
    function New-FakeGh {
        param([string]$Dir, [string]$Reply)
        New-Item -ItemType Directory -Force -Path $Dir | Out-Null
        $log = Join-Path $Dir 'args.log'
        $fake = Join-Path $Dir 'gh.ps1'
        Set-Content -LiteralPath $fake -Value "Add-Content -LiteralPath '$log' -Value (`$args -join ' ')`n'$Reply'`nexit 0" -Encoding ascii
        return $fake
    }
}

Describe "issue-search.ps1" {
    It "prints '#N state title' lines and nothing else, from one gh search call" {
        $fake = New-FakeGh -Dir (Join-Path $TestDrive 'a') -Reply '[{"number":7,"state":"CLOSED","title":"old fix"},{"number":9,"state":"OPEN","title":"new work"}]'
        $out = @(& pwsh -NoProfile -File $script:Script -Repo 'o/r' -Query 'old fix' -State closed -GhPath $fake)
        $out | Should -Be @('#7 closed old fix', '#9 open new work')
        $calls = @(Get-Content -LiteralPath (Join-Path $TestDrive 'a/args.log'))
        $calls.Count | Should -Be 1
        $calls[0] | Should -Match '^search issues --repo o/r --limit 10 --json number,state,title --state closed -- old fix$'
    }

    It "prints at most 10 lines" {
        $rows = (1..15 | ForEach-Object { "{`"number`":$_,`"state`":`"open`",`"title`":`"t$_`"}" }) -join ','
        $fake = New-FakeGh -Dir (Join-Path $TestDrive 'b') -Reply "[$rows]"
        @(& pwsh -NoProfile -File $script:Script -Repo 'o/r' -Query 'x' -GhPath $fake).Count | Should -Be 10
    }

    It "-State all passes no --state; no hit prints nothing" {
        $fake = New-FakeGh -Dir (Join-Path $TestDrive 'c') -Reply '[]'
        @(& pwsh -NoProfile -File $script:Script -Repo 'o/r' -Query 'x' -GhPath $fake).Count | Should -Be 0
        (Get-Content -LiteralPath (Join-Path $TestDrive 'c/args.log')) | Should -Not -Match '--state'
    }

    It "the PM brief names it" {
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib/triage.ps1')
        (New-TriageBrief -Repo 'o/r' -Packet 'p') | Should -Match 'issue-search\.ps1'
    }
}
