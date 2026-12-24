# The open repository's settings audit through its production entry function, with
# only the gh transport replaced by a fixture repository that the owner "applied" the checklist to.
if (-not $env:ANWISA_PESTER_SELFRUN) {
    . (Join-Path $PSScriptRoot 'helpers/invoke-pester-selfrun.ps1')
    Invoke-PesterSelfRunOrExit -ScriptPath $PSCommandPath
}

Describe 'repo-protection-audit-check.ps1' {
    BeforeAll {
        $script:Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        . "$script:Root/scripts/repo-protection-audit-check.ps1"
        # A fixture tree: its own required-checks manifest, so the test does not follow O2's edits.
        $script:Fixture = Join-Path $TestDrive 'tree'
        New-Item -ItemType Directory -Path "$script:Fixture/scripts" -Force | Out-Null
        @{ verify = @{ required = $true; source = 'verify.yml' }; 'pr-body' = @{ required = $false; source = 'pr-gates.yml' }; 'light-gates' = @{ required = $true; source = 'pr-gates.yml' } } |
            ConvertTo-Json | Set-Content -LiteralPath "$script:Fixture/scripts/required-checks-manifest.json"
        $script:Inputs = Join-Path $PSScriptRoot 'fixtures/anwisa-template/repository-inputs'
        # Fill the public baseline with a fixture reviewer App id.
        $applied = Get-Content -Raw "$script:Root/scripts/repo-protection-canon.json" | ConvertFrom-Json
        $applied.branchProtection.additionalContexts[0].publisherAppId = 777
        $script:AppliedCanon = Join-Path $TestDrive 'applied.json'
        $applied | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:AppliedCanon

        function script:Ok($Body) { [pscustomobject]@{ ExitCode = 0; Output = $(if ($null -eq $Body) { '' } else { $Body | ConvertTo-Json -Depth 10 -Compress }); StdErr = '' } }
        function script:Fail([string]$Text) { [pscustomobject]@{ ExitCode = 1; Output = ''; StdErr = $Text } }
        function script:Run([string]$Canon = $script:AppliedCanon) {
            $log = Invoke-RepoProtectionAuditCheckMain -CanonPath $Canon -Repo 'org/open' -GhPath (Get-Command pwsh).Source -RepoRoot $script:Fixture 6>&1
            return [pscustomobject]@{ Code = $log[-1]; Text = ($log | Select-Object -SkipLast 1 | Out-String) }
        }
    }

    BeforeEach {
        # The repository after the owner applied every checklist item.
        $script:Api = @{
            'repos/org/open'                                                  = Ok @{ security_and_analysis = @{ secret_scanning = @{ status = 'enabled' }; secret_scanning_push_protection = @{ status = 'enabled' } } }
            'repos/org/open/vulnerability-alerts'                             = Ok $null
            'repos/org/open/private-vulnerability-reporting'                  = Ok @{ enabled = $true }
            'repos/org/open/actions/permissions/fork-pr-contributor-approval' = Ok @{ approval_policy = 'all_external_contributors' }
            'repos/org/open/actions/permissions/workflow'                     = Ok @{ default_workflow_permissions = 'read'; can_approve_pull_request_reviews = $false }
            'repos/org/open/actions/secrets?per_page=100'                     = Ok @{ total_count = 0; secrets = @() }
            'repos/org/open/branches/main/protection'                         = Ok @{
                required_status_checks = @{ checks = @(@{ context = 'verify'; app_id = 15368 }, @{ context = 'light-gates'; app_id = 15368 }, @{ context = 'anwisa/review-required'; app_id = 777 }) }
                enforce_admins = @{ enabled = $true }; allow_force_pushes = @{ enabled = $false }; allow_deletions = @{ enabled = $false }
            }
            'repos/org/open/rulesets?per_page=100'                            = Ok @(@{ id = 5; target = 'branch' }, @{ id = 9; target = 'tag' })
            'repos/org/open/rulesets/9'                                       = Ok @{ enforcement = 'active'; conditions = @{ ref_name = @{ include = @('~ALL'); exclude = @() } }; rules = @(@{ type = 'deletion' }, @{ type = 'update' }, @{ type = 'non_fast_forward' }); bypass_actors = @() }
        }
        $script:Calls = [System.Collections.Generic.List[string]]::new()
        function Read-AuditFixtureApi {
            param([string]$GhExe, [string[]]$GhArgs)
            $script:Calls.Add($GhArgs[1])
            if ($script:Api.ContainsKey($GhArgs[1])) { return $script:Api[$GhArgs[1]] }
            return Fail "gh: unexpected call $($GhArgs -join ' ')"
        }
        Mock Invoke-Gh -MockWith ${function:Read-AuditFixtureApi}
    }

    It 'is green on a repository that matches the canon' {
        $r = Run
        $r.Text | Should -Not -Match 'drift|could not read'
        $r.Code | Should -Be 0
    }

    It 'requires a publisher for the public baseline reviewer context' {
        $r = Run "$script:Root/scripts/repo-protection-canon.json"
        $r.Code | Should -Be 1
        $r.Text | Should -Match "canon gives required context 'anwisa/review-required' no publisher App id"
    }

    It 'fails before calling GitHub when the repository list or selected canon is missing' {
        $inputDir = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'missing-input')
        foreach ($missing in @('reviewer-repositories.json', 'repo-protection-canon.supplier.json')) {
            $log = Invoke-RepoProtectionAuditCheckMain -RepositoryInputs $inputDir.FullName -Repo 'example-org/supplier' -GhPath (Get-Command pwsh).Source -RepoRoot $script:Fixture 6>&1
            $log[-1] | Should -Be 2
            ($log | Out-String) | Should -Match ([regex]::Escape($missing))
            $script:Calls.Count | Should -Be 0
            Copy-Item "$script:Inputs/$missing" -Destination $inputDir.FullName
        }
    }

    It 'selects the supplier fixture canon and rejects another publisher or legacy review rules' {
        $live = $script:Api['repos/org/open/branches/main/protection'].Output | ConvertFrom-Json
        $live.required_status_checks.checks[-1].app_id = 777
        $live | Add-Member required_pull_request_reviews ([pscustomobject]@{
            require_code_owner_reviews = $false; require_last_push_approval = $false; required_approving_review_count = 0
        })
        function SupplierAudit {
            $script:Api['repos/example-org/supplier/branches/main/protection'] = Ok $live
            $log = Invoke-RepoProtectionAuditCheckMain -RepositoryInputs $script:Inputs -Repo 'Example-Org/Supplier' -GhPath (Get-Command pwsh).Source -RepoRoot $script:Fixture 6>&1
            return $log[-1]
        }
        (SupplierAudit) | Should -Be 0
        $live.required_status_checks.checks[-1].app_id = 15368
        (SupplierAudit) | Should -Be 1
        $live.required_status_checks.checks[-1].app_id = 777
        $live.required_pull_request_reviews.require_last_push_approval = $true
        (SupplierAudit) | Should -Be 1
        $live.required_pull_request_reviews.require_last_push_approval = $false
        $live.required_pull_request_reviews.required_approving_review_count = 1
        (SupplierAudit) | Should -Be 1
        $live.required_pull_request_reviews.required_approving_review_count = 0
        $live.required_pull_request_reviews.require_code_owner_reviews = $true
        (SupplierAudit) | Should -Be 1
    }

    It 'selects the game canon, preserves legacy CI sources and rejects review or strict drift' -ForEach @(
        @{ Game = 'game-a' }, @{ Game = 'game-b' }
    ) {
        $repo = "example-org/$Game"
        $canon = Get-Content -Raw "$script:Inputs/repo-protection-canon.project.json" | ConvertFrom-Json
        $checks = @($canon.branchProtection.requiredContexts | ForEach-Object { @{ context = $_.context; app_id = $_.publisherAppId } })
        $checks += @{ context = 'anwisa/review-required'; app_id = 777 }
        $live = @{
            required_status_checks = @{ strict = $false; checks = $checks }
            required_pull_request_reviews = @{ require_code_owner_reviews = $false; require_last_push_approval = $false; required_approving_review_count = 0 }
            enforce_admins = @{ enabled = $true }; allow_force_pushes = @{ enabled = $false }; allow_deletions = @{ enabled = $false }
        }
        function GameAudit {
            $script:Api["repos/$repo/branches/main/protection"] = Ok $live
            $log = Invoke-RepoProtectionAuditCheckMain -RepositoryInputs $script:Inputs -Repo $repo -GhPath (Get-Command pwsh).Source -RepoRoot $script:Fixture 6>&1
            return [pscustomobject]@{ Code = $log[-1]; Text = ($log | Select-Object -SkipLast 1 | Out-String) }
        }
        $result = GameAudit
        $result.Code | Should -Be 0 -Because $result.Text
        # The task repository's fixture manifest must not substitute for the game canon.
        $checks[-1].app_id = $null
        (GameAudit).Code | Should -Be 1
        $checks[-1].app_id = 15368
        (GameAudit).Code | Should -Be 1
        $checks[-1].app_id = 777
        $live.required_status_checks.checks = @($checks) + @{ context = 'anwisa/review-required'; app_id = 777 }
        (GameAudit).Code | Should -Be 1
        $live.required_status_checks.checks = $checks
        $live.required_status_checks.strict = $true
        (GameAudit).Code | Should -Be 1
        $live.required_status_checks.strict = $false
        foreach ($key in @('require_code_owner_reviews', 'require_last_push_approval')) {
            $live.required_pull_request_reviews[$key] = $true
            (GameAudit).Code | Should -Be 1
            $live.required_pull_request_reviews[$key] = $false
        }
        $checks[0].app_id = 999
        (GameAudit).Code | Should -Be 1
    }

    It 'reports drift: <Name>' -ForEach @(
        @{ Name = 'secret scanning off'; Path = 'repos/org/open'; Body = @{ security_and_analysis = @{ secret_scanning = @{ status = 'disabled' }; secret_scanning_push_protection = @{ status = 'enabled' } } }; Expect = "secret_scanning is 'disabled'" }
        @{ Name = 'push protection off'; Path = 'repos/org/open'; Body = @{ security_and_analysis = @{ secret_scanning = @{ status = 'enabled' }; secret_scanning_push_protection = @{ status = 'disabled' } } }; Expect = "secret_scanning_push_protection is 'disabled'" }
        @{ Name = 'Dependabot alerts off'; Path = 'repos/org/open/vulnerability-alerts'; Failure = 'gh: Not Found (HTTP 404)'; Expect = "Dependabot alerts is 'False'" }
        @{ Name = 'private vulnerability reporting off'; Path = 'repos/org/open/private-vulnerability-reporting'; Body = @{ enabled = $false }; Expect = "private vulnerability reporting is 'False'" }
        @{ Name = 'first-time contributors only'; Path = 'repos/org/open/actions/permissions/fork-pr-contributor-approval'; Body = @{ approval_policy = 'first_time_contributors' }; Expect = "approval_policy is 'first_time_contributors'" }
        @{ Name = 'write token'; Path = 'repos/org/open/actions/permissions/workflow'; Body = @{ default_workflow_permissions = 'write'; can_approve_pull_request_reviews = $false }; Expect = "default_workflow_permissions is 'write'" }
        @{ Name = 'token can approve PRs'; Path = 'repos/org/open/actions/permissions/workflow'; Body = @{ default_workflow_permissions = 'read'; can_approve_pull_request_reviews = $true }; Expect = "can_approve_pull_request_reviews is 'True'" }
        @{ Name = 'a leftover secret'; Path = 'repos/org/open/actions/secrets?per_page=100'; Body = @{ total_count = 1; secrets = @(@{ name = 'CODEX_AUTH_JSON' }) }; Expect = 'Actions secrets not in the canon: CODEX_AUTH_JSON' }
        @{ Name = 'main unprotected'; Path = 'repos/org/open/branches/main/protection'; Failure = 'gh: Branch not protected (HTTP 404)'; Expect = "branch 'main' is not protected" }
        @{ Name = 'reviewer check from any source'; Path = 'repos/org/open/branches/main/protection'; Body = @{ required_status_checks = @{ checks = @(@{ context = 'verify'; app_id = 15368 }, @{ context = 'light-gates'; app_id = 15368 }, @{ context = 'anwisa/review-required'; app_id = $null }) }; enforce_admins = @{ enabled = $true }; allow_force_pushes = @{ enabled = $false }; allow_deletions = @{ enabled = $false } }; Expect = "'anwisa/review-required' accepts app_id ''" }
        @{ Name = 'manifest context not required'; Path = 'repos/org/open/branches/main/protection'; Body = @{ required_status_checks = @{ checks = @(@{ context = 'verify'; app_id = 15368 }, @{ context = 'anwisa/review-required'; app_id = 777 }) }; enforce_admins = @{ enabled = $true }; allow_force_pushes = @{ enabled = $false }; allow_deletions = @{ enabled = $false } }; Expect = "'light-gates' is missing" }
        @{ Name = 'force pushes allowed'; Path = 'repos/org/open/branches/main/protection'; Body = @{ required_status_checks = @{ checks = @(@{ context = 'verify'; app_id = 15368 }, @{ context = 'light-gates'; app_id = 15368 }, @{ context = 'anwisa/review-required'; app_id = 777 }) }; enforce_admins = @{ enabled = $false }; allow_force_pushes = @{ enabled = $true }; allow_deletions = @{ enabled = $false } }; Expect = "allow_force_pushes is 'True'" }
        @{ Name = 'code-owner review required'; Path = 'repos/org/open/branches/main/protection'; Body = @{ required_status_checks = @{ checks = @(@{ context = 'verify'; app_id = 15368 }, @{ context = 'light-gates'; app_id = 15368 }, @{ context = 'anwisa/review-required'; app_id = 777 }) }; required_pull_request_reviews = @{ require_code_owner_reviews = $true; required_approving_review_count = 1 }; enforce_admins = @{ enabled = $true }; allow_force_pushes = @{ enabled = $false }; allow_deletions = @{ enabled = $false } }; Expect = "require_code_owner_reviews is 'True'" }
        @{ Name = 'no tag ruleset'; Path = 'repos/org/open/rulesets?per_page=100'; Body = @(@{ id = 5; target = 'branch' }); Expect = 'no active tag ruleset' }
        @{ Name = 'tag ruleset only evaluated'; Path = 'repos/org/open/rulesets/9'; Body = @{ enforcement = 'evaluate'; conditions = @{ ref_name = @{ include = @('~ALL') } }; rules = @(@{ type = 'deletion' }, @{ type = 'update' }, @{ type = 'non_fast_forward' }); bypass_actors = @() }; Expect = 'no active tag ruleset' }
        @{ Name = 'tag ruleset with a bypass'; Path = 'repos/org/open/rulesets/9'; Body = @{ enforcement = 'active'; conditions = @{ ref_name = @{ include = @('~ALL') } }; rules = @(@{ type = 'deletion' }, @{ type = 'update' }, @{ type = 'non_fast_forward' }); bypass_actors = @(@{ actor_type = 'RepositoryRole'; actor_id = 5 }) }; Expect = 'no bypass actors' }
        @{ Name = 'tag ruleset excludes every tag'; Path = 'repos/org/open/rulesets/9'; Body = @{ enforcement = 'active'; conditions = @{ ref_name = @{ include = @('~ALL'); exclude = @('refs/tags/*') } }; rules = @(@{ type = 'deletion' }, @{ type = 'update' }, @{ type = 'non_fast_forward' }); bypass_actors = @() }; Expect = 'excluding nothing' }
    ) {
        $script:Api[$Path] = if ($Failure) { Fail $Failure } else { Ok $Body }
        $r = Run
        $r.Text | Should -Match ([regex]::Escape($Expect))
        $r.Code | Should -Be 1
    }

    It 'is not green when a setting cannot be read' {
        $script:Api['repos/org/open'] = Ok @{ security_and_analysis = $null }
        $script:Api['repos/org/open/actions/permissions/fork-pr-contributor-approval'] = Fail 'gh: Must have admin rights to Repository. (HTTP 403)'
        $r = Run
        $r.Text | Should -Match 'needs admin access'
        $r.Text | Should -Match 'fork-pr-contributor-approval: gh: Must have admin rights'
        $r.Code | Should -Be 2
    }

    It 'audits only the secret names of the archive' {
        $script:Api['repos/org/open/actions/secrets?per_page=100'] = Ok @{ total_count = 6; secrets = @('CLAUDE_CODE_OAUTH_TOKEN', 'ROUTINE_FIRE_URL', 'ROUTINE_FIRE_TOKEN', 'REVIEWER_GH_TOKEN', 'CODEX_AUTH_JSON', 'SORTIE_GH_TOKEN' | ForEach-Object { @{ name = $_ } }) }
        $r = Run "$script:Inputs/repo-protection-canon.archive.json"
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'not in the canon: CLAUDE_CODE_OAUTH_TOKEN, ROUTINE_FIRE_URL, ROUTINE_FIRE_TOKEN, REVIEWER_GH_TOKEN, CODEX_AUTH_JSON, SORTIE_GH_TOKEN'
        @($script:Calls) | Should -Be @('repos/org/open/actions/secrets?per_page=100')
        $script:Api['repos/org/open/actions/secrets?per_page=100'] = Ok @{ total_count = 0; secrets = @() }
        (Run "$script:Inputs/repo-protection-canon.archive.json").Code | Should -Be 0
    }
}
