#Requires -Version 7
# Compares the live GitHub settings of a repository with a versioned
# canon, so "the owner applied the checklist" is a command's verdict instead of a memory of the
# settings pages. The owner checklist and the commands are in
# docs/decisions/ADR-014-how-anwisa-opens.md ("Secrets, identity and settings checklist").
#
# The earlier version of this script (branch protection, collaborators and ownership of the private
# repository) was deleted as an orphan; it is in tag anwisa-2.x-final. This one audits
# what an open repository needs: secret scanning and push protection, Dependabot alerts, private
# vulnerability reporting, fork PR approval, the default workflow token, Actions secret NAMES
# (never values), branch protection with an expected publisher App per required context, and a
# tag ruleset (include and exclude patterns). A canon audits only the sections and keys it names, so the archive canon checks
# just that its Actions secrets are gone.
#
# Required contexts: every `required: true` name of scripts/required-checks-manifest.json,
# published by GitHub Actions, plus the canon's additionalContexts. A context without an
# expected publisher App id is red except explicitly preserved legacy game CI sources.
# The additional reviewer context always names its App (O13).
#
# Needs a token with admin read on the repository (security_and_analysis is null otherwise).
# Exit: 0 matches the canon, 1 drift, 2 the audit could not read a setting (not green).
[CmdletBinding()]
param(
    [string]$CanonPath,
    [string]$RepositoryInputs = $env:ANWISA_REPOSITORY_INPUTS,
    [string]$Repo,
    [string]$GhPath,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = 'Stop'
$entryParameters = @{} + $PSBoundParameters
. "$PSScriptRoot/lib/gh.ps1"
. "$PSScriptRoot/lib/gh-encoding.ps1"
. "$PSScriptRoot/lib/target-required-contexts.ps1"
. "$PSScriptRoot/lib/repository-inputs.ps1"

function Test-CanonKey($Section, [string]$Name) {
    return $null -ne $Section -and $null -ne $Section.PSObject.Properties[$Name]
}

function Invoke-RepoProtectionAuditCheckMain {
    param([string]$CanonPath, [string]$RepositoryInputs = $env:ANWISA_REPOSITORY_INPUTS,
        [string]$Repo, [string]$GhPath, [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot))
    try {
        if (-not $CanonPath) {
            if (-not $Repo) { throw 'Supply -Repo for profile selection or pass -CanonPath explicitly.' }
            $profile = Get-AnwisaRepositoryProfile -InputDirectory $RepositoryInputs -Repo $Repo
            $name = if ($profile.canon) { "repo-protection-canon.$($profile.canon).json" } else { 'repo-protection-canon.json' }
            $CanonPath = Join-Path $RepositoryInputs $name
        }
        Set-GhOutputEncoding
        $canon = Get-Content -LiteralPath $CanonPath -Raw | ConvertFrom-Json -NoEnumerate
        if ($canon -isnot [pscustomobject] -or -not @($canon.PSObject.Properties).Count) {
            throw "Expected a nonempty protection canon in $CanonPath."
        }
        if (-not $Repo -and $canon.repositoryFromFactory) {
            $factory = Get-Content -LiteralPath (Join-Path $RepoRoot '.anwisa/factory.json') -Raw | ConvertFrom-Json
            $Repo = [string]$factory.($canon.repositoryFromFactory)
        }
        if (-not $Repo) { $Repo = [string]$canon.repository }
        if (-not $Repo) { throw "no -Repo and no 'repository' in $CanonPath" }
        $gh = Resolve-GhExe -GhPath $GhPath
        $manifestContexts = if ($null -ne $canon.branchProtection -and -not (Test-CanonKey $canon.branchProtection 'requiredContexts')) { @((Get-TargetRequiredContextSources -Root $RepoRoot -Repo $Repo -GhExe $gh).Keys) } else { @() }
    }
    catch {
        Write-Host "::error::repo-protection-audit tooling error: $($_.Exception.Message)"
        return 2
    }

    $drift = [System.Collections.Generic.List[string]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()
    # One failed read is reported and skips only its own section.
    function Read-Api([string]$Path) {
        $r = Invoke-Gh -GhExe $gh -GhArgs @('api', $Path)
        if ($r.ExitCode -ne 0) { return [pscustomobject]@{ Ok = $false; NotFound = "$($r.StdErr) $($r.Output)" -match 'HTTP 404'; Text = "$($r.StdErr) $($r.Output)".Trim(); Body = $null } }
        $body = if ([string]::IsNullOrWhiteSpace($r.Output)) { $null } else { $r.Output | ConvertFrom-Json }
        return [pscustomobject]@{ Ok = $true; NotFound = $false; Text = ''; Body = $body }
    }
    function Compare-Setting([string]$Name, $Expected, $Actual) {
        if ("$Expected" -ne "$Actual") { $drift.Add("$Name is '$Actual', canon '$Expected'") }
    }

    $security = $canon.security
    if ($null -ne $security) {
        $repoInfo = Read-Api "repos/$Repo"
        $sa = if ($repoInfo.Ok) { $repoInfo.Body.security_and_analysis } else { $null }
        if (-not $repoInfo.Ok) { $errors.Add("repos/$Repo`: $($repoInfo.Text)") }
        elseif ($null -eq $sa) { $errors.Add("security_and_analysis is not visible: the token needs admin access to $Repo") }
        else {
            foreach ($key in @(@('secretScanning', 'secret_scanning'), @('secretScanningPushProtection', 'secret_scanning_push_protection'))) {
                if (Test-CanonKey $security $key[0]) {
                    $want = if ($security.($key[0])) { 'enabled' } else { 'disabled' }
                    Compare-Setting $key[1] $want $sa.($key[1]).status
                }
            }
        }
        if (Test-CanonKey $security 'dependabotAlerts') {
            # 204 when enabled, 404 when disabled.
            $alerts = Read-Api "repos/$Repo/vulnerability-alerts"
            if ($alerts.Ok -or $alerts.NotFound) { Compare-Setting 'Dependabot alerts' ([bool]$security.dependabotAlerts) $alerts.Ok }
            else { $errors.Add("vulnerability-alerts: $($alerts.Text)") }
        }
        if (Test-CanonKey $security 'privateVulnerabilityReporting') {
            $pvr = Read-Api "repos/$Repo/private-vulnerability-reporting"
            if ($pvr.Ok) { Compare-Setting 'private vulnerability reporting' ([bool]$security.privateVulnerabilityReporting) ([bool]$pvr.Body.enabled) }
            else { $errors.Add("private-vulnerability-reporting: $($pvr.Text)") }
        }
    }

    $actions = $canon.actions
    if ($null -ne $actions) {
        if (Test-CanonKey $actions 'forkPrApprovalPolicy') {
            $fork = Read-Api "repos/$Repo/actions/permissions/fork-pr-contributor-approval"
            if ($fork.Ok) { Compare-Setting 'fork PR approval_policy' $actions.forkPrApprovalPolicy $fork.Body.approval_policy }
            else { $errors.Add("fork-pr-contributor-approval: $($fork.Text)") }
        }
        if ((Test-CanonKey $actions 'defaultWorkflowPermissions') -or (Test-CanonKey $actions 'canApprovePullRequestReviews')) {
            $wf = Read-Api "repos/$Repo/actions/permissions/workflow"
            if (-not $wf.Ok) { $errors.Add("actions/permissions/workflow: $($wf.Text)") }
            else {
                if (Test-CanonKey $actions 'defaultWorkflowPermissions') { Compare-Setting 'default_workflow_permissions' $actions.defaultWorkflowPermissions $wf.Body.default_workflow_permissions }
                if (Test-CanonKey $actions 'canApprovePullRequestReviews') { Compare-Setting 'can_approve_pull_request_reviews' ([bool]$actions.canApprovePullRequestReviews) ([bool]$wf.Body.can_approve_pull_request_reviews) }
            }
        }
        if (Test-CanonKey $actions 'secrets') {
            $secrets = Read-Api "repos/$Repo/actions/secrets?per_page=100"
            if (-not $secrets.Ok) { $errors.Add("actions/secrets: $($secrets.Text)") }
            else {
                $live = @($secrets.Body.secrets | ForEach-Object { [string]$_.name })
                $extra = @($live | Where-Object { $_ -notin @($actions.secrets) })
                $missing = @(@($actions.secrets) | Where-Object { $_ -notin $live })
                if ($extra.Count) { $drift.Add("Actions secrets not in the canon: $($extra -join ', ')") }
                if ($missing.Count) { $drift.Add("Actions secrets missing: $($missing -join ', ')") }
            }
        }
    }

    $bp = $canon.branchProtection
    if ($null -ne $bp) {
        $expected = [ordered]@{}
        foreach ($name in $manifestContexts) { $expected[$name] = $bp.manifestContextsPublisherAppId }
        # Explicit game contexts preserve pre-migration source bindings, including
        # legacy any-source CI. additionalContexts still requires a named App.
        foreach ($context in @($bp.requiredContexts)) { if ($context) { $expected[[string]$context.context] = $context.publisherAppId } }
        foreach ($extra in @($bp.additionalContexts)) { if ($extra) { $expected[[string]$extra.context] = $extra.publisherAppId } }
        foreach ($name in $expected.Keys) {
            if ($null -eq $expected[$name] -and $name -notin @($bp.requiredContexts | ForEach-Object context)) { $drift.Add("canon gives required context '$name' no publisher App id; any account could satisfy it") }
        }
        $prot = Read-Api "repos/$Repo/branches/$($bp.branch)/protection"
        if ($prot.NotFound) { $drift.Add("branch '$($bp.branch)' is not protected") }
        elseif (-not $prot.Ok) { $errors.Add("branch protection: $($prot.Text)") }
        else {
            $live = [ordered]@{}
            foreach ($c in @($prot.Body.required_status_checks.checks)) {
                if ($c) {
                    if ($live.Contains([string]$c.context)) { $drift.Add("required context '$($c.context)' has multiple source entries") }
                    $live[[string]$c.context] = $c.app_id
                }
            }
            foreach ($name in $expected.Keys) {
                if (-not $live.Contains($name)) { $drift.Add("required context '$name' is missing") }
                elseif ("$($live[$name])" -ne "$($expected[$name])") { $drift.Add("required context '$name' accepts app_id '$($live[$name])', canon $($expected[$name])") }
            }
            foreach ($name in $live.Keys) { if (-not $expected.Contains($name)) { $drift.Add("required context '$name' is not in the canon") } }
            if (Test-CanonKey $bp 'strict') { Compare-Setting 'strict' ([bool]$bp.strict) ([bool]$prot.Body.required_status_checks.strict) }
            Compare-Setting 'enforce_admins' ([bool]$bp.enforceAdmins) ([bool]$prot.Body.enforce_admins.enabled)
            Compare-Setting 'allow_force_pushes' ([bool]$bp.allowForcePushes) ([bool]$prot.Body.allow_force_pushes.enabled)
            Compare-Setting 'allow_deletions' ([bool]$bp.allowDeletions) ([bool]$prot.Body.allow_deletions.enabled)
            # The merge gate is the reviewer App's check (O13): a code-owner approval it cannot supply
            # would block every merge. An absent review rule is no code-owner review.
            if (Test-CanonKey $bp 'requireLastPushApproval') { Compare-Setting 'require_last_push_approval' ([bool]$bp.requireLastPushApproval) ([bool]$prot.Body.required_pull_request_reviews.require_last_push_approval) }
            if (Test-CanonKey $bp 'requiredApprovingReviewCount') { Compare-Setting 'required_approving_review_count' ([int]$bp.requiredApprovingReviewCount) ([int]$prot.Body.required_pull_request_reviews.required_approving_review_count) }
            if (Test-CanonKey $bp 'requireCodeOwnerReviews') { Compare-Setting 'require_code_owner_reviews' ([bool]$bp.requireCodeOwnerReviews) ([bool]$prot.Body.required_pull_request_reviews.require_code_owner_reviews) }
        }
    }

    $tag = $canon.tagRuleset
    if ($null -ne $tag) {
        $list = Read-Api "repos/$Repo/rulesets?per_page=100"
        if (-not $list.Ok) { $errors.Add("rulesets: $($list.Text)") }
        else {
            $found = $false
            foreach ($summary in @($list.Body | Where-Object { $_.target -eq 'tag' })) {
                $rs = Read-Api "repos/$Repo/rulesets/$($summary.id)"
                if (-not $rs.Ok) { $errors.Add("ruleset $($summary.id): $($rs.Text)"); continue }
                $r = $rs.Body
                $types = @($r.rules | ForEach-Object type)
                $covers = @($tag.include | Where-Object { $_ -notin @($r.conditions.ref_name.include) }).Count -eq 0
                # A matching exclude unprotects that tag, so the live exclusions must be exactly the canon's.
                $liveExclude = @($r.conditions.ref_name.exclude | Where-Object { $_ })
                $excludes = @($liveExclude | Where-Object { $_ -notin @($tag.exclude) }).Count -eq 0 -and @(@($tag.exclude) | Where-Object { $_ -and $_ -notin $liveExclude }).Count -eq 0
                $rules = @($tag.rules | Where-Object { $_ -notin $types }).Count -eq 0
                $bypass = -not $tag.noBypass -or @($r.bypass_actors).Count -eq 0
                if ($r.enforcement -eq 'active' -and $covers -and $excludes -and $rules -and $bypass) { $found = $true }
            }
            if (-not $found) { $drift.Add("no active tag ruleset includes $(@($tag.include) -join ', ') excluding $(if (@($tag.exclude).Count) { @($tag.exclude) -join ', ' } else { 'nothing' }) with rules $(@($tag.rules) -join ', ')$(if ($tag.noBypass) { ' and no bypass actors' })") }
        }
    }

    foreach ($line in $drift) { Write-Host "::error::repo-protection-audit [$Repo] drift: $line" }
    foreach ($line in $errors) { Write-Host "::error::repo-protection-audit [$Repo] could not read: $line" }
    if ($errors.Count) { return 2 }
    if ($drift.Count) { return 1 }
    Write-Host "repo-protection-audit [$Repo]: live settings match $CanonPath"
    return 0
}

if ($MyInvocation.InvocationName -ne '.') { exit (Invoke-RepoProtectionAuditCheckMain @entryParameters) }
