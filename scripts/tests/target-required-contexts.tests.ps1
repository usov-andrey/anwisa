if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot 'helpers/invoke-pester-selfrun.ps1')
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'target required contexts' {
    BeforeAll {
        $script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        . (Join-Path $script:RepoRoot 'scripts/lib/gh-encoding.ps1')
        . (Join-Path $script:RepoRoot 'scripts/lib/gh.ps1')
        . (Join-Path $script:RepoRoot 'scripts/lib/target-required-contexts.ps1')
    }
    BeforeEach {
        $script:TargetRoot = Join-Path $TestDrive 'target-no-manifest'
        New-Item -ItemType Directory -Path $script:TargetRoot -Force | Out-Null
        $script:Edits = 0
        Mock Invoke-Gh {
            param([string[]]$GhArgs)
            $path = $GhArgs -join ' '
            switch ($path) {
                'api repos/example/target' { return [pscustomobject]@{ ExitCode=0; Output='{"default_branch":"main"}'; StdErr='' } }
                'api repos/example/target/branches/main/protection/required_status_checks' { return [pscustomobject]@{ ExitCode=0; Output='{"strict":true,"contexts":["verify"],"checks":[{"context":"review-required","app_id":15368}]}'; StdErr='' } }
                'pr list --repo example/target --state open --json number,headRefOid,statusCheckRollup,body --limit 200' {
                    return [pscustomobject]@{ ExitCode=0; Output='[{"number":1682,"headRefOid":"head","statusCheckRollup":[{"context":"verify","state":"SUCCESS"},{"context":"review-required","state":"SUCCESS"}],"body":""}]'; StdErr='' }
                }
            }
            if ($GhArgs[0] -eq 'pr' -and $GhArgs[1] -eq 'edit') { $script:Edits++; throw 'deleted pr-gates must never be retriggered' }
            throw "unexpected gh: $path"
        }
    }
    It 'uses only live target protection when the target has no manifest' {
        $map = Get-TargetRequiredContextSources -Root $script:TargetRoot -Repo example/target -GhExe 'gh'
        @($map.Keys) | Should -Be @('verify','review-required')
        @($map.Keys) | Should -Not -Contain 'linked-issue'
    }
    It 'uses only required names and their sources from the target manifest without a GitHub API call' {
        $manifestDir = Join-Path $script:TargetRoot 'scripts'
        New-Item -ItemType Directory -Path $manifestDir -Force | Out-Null
        @'
{
  "target-verify": { "required": true, "source": "target-verify.yml" },
  "optional-helper": { "required": false, "source": "helper.yml" },
  "target-review": { "required": true, "source": "target-gates.yml" }
}
'@ | Set-Content -LiteralPath (Join-Path $manifestDir 'required-checks-manifest.json')
        $map = Get-TargetRequiredContextSources -Root $script:TargetRoot -Repo example/target -GhExe 'gh'
        @($map.Keys) | Should -Be @('target-verify', 'target-review')
        $map['target-verify'] | Should -Be 'target-verify.yml'
        $map['target-review'] | Should -Be 'target-gates.yml'
        Should -Invoke Invoke-Gh -Times 0
    }
    It 'uses anwisa own current manifest without a GitHub API call' {
        # Gate membership changes independently of this reader (e.g. roadmap-link was retired).
        $manifest = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'scripts/required-checks-manifest.json') | ConvertFrom-Json
        $required = @($manifest.PSObject.Properties | Where-Object { $_.Value.required })
        $map = Get-TargetRequiredContextSources -Root $script:RepoRoot -Repo example/target -GhExe 'gh'
        @($map.Keys) | Should -Be @($required.Name)
        foreach ($entry in $required) {
            $map[$entry.Name] | Should -Be $entry.Value.source
        }
        Should -Invoke Invoke-Gh -Times 0
    }
}
