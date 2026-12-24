#Requires -Version 7
# The reviewer's body contract, before publication and in pr-gates.
# Deterministic checks only: a linked task, usable test rationale and defect neighbours.
# Numbering, layout and the truth of the four answers remain the reviewer's judgment.
# The new-tests rule is lib/new-tests-rule.ps1, shared with new-tests-check.ps1.
# BodyFile uses the local diff (including uncommitted/untracked paths); PRNumber reads live API
# data, never the event body. BodyFile without PRNumber or CommentsFile reports the consumer
# readability predicate without failing: its independent read exists only after publication. Closed tasks are valid links for historical merged-PR replay.
# Exit: 0 pass, 1 body refusal (named check), 2 tooling/configuration failure.
# With -PublishStatus, the commit status carries the policy verdict.
[CmdletBinding(DefaultParameterSetName = 'File')]
param(
    [Parameter(Mandatory, ParameterSetName = 'File')]
    [Parameter(ParameterSetName = 'Published')][string]$BodyFile,
    [Parameter(Mandatory, ParameterSetName = 'Published')][int]$PRNumber,
    [string]$Repo,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$Ref = 'origin/main',
    [string[]]$Labels = @(),
    [string]$CommentsFile,
    [string]$GhPath,
    [Parameter(ParameterSetName = 'Published')][switch]$ConsumerCI,
    [Parameter(ParameterSetName = 'Published')][switch]$PublishStatus
)

$ErrorActionPreference = 'Stop'
$entryParameters = @{} + $PSBoundParameters
. "$PSScriptRoot/lib/gh.ps1"
. "$PSScriptRoot/lib/gh-encoding.ps1"
. "$PSScriptRoot/lib/git-output.ps1"
. "$PSScriptRoot/lib/github-revisions.ps1"
. "$PSScriptRoot/lib/issue-references.ps1"
. "$PSScriptRoot/lib/issue-body-requirements.ps1"
. "$PSScriptRoot/lib/consumer-pr-body.ps1"
. "$PSScriptRoot/linked-issue-check.ps1" -PRNumber 0
. "$PSScriptRoot/lib/new-tests-rule.ps1"

function Save-PrBodyPolicyFile {
    param([string]$GhExe, [string]$Repo, [string]$Sha, [string]$Root, [string]$Path, [switch]$AllowMissing)

    # Paths are declared by the base policy and must stay inside this run's scratch directory.
    if ($Path -notmatch '^[a-z0-9_.-]+(/[a-z0-9_.-]+)*$' -or ($Path -split '/') -match '^\.{1,2}$') {
        throw "Invalid policy path '$Path'."
    }
    $content = Get-GhRevisionFileBytes -GhExe $GhExe -Repo $Repo -Sha $Sha -Path $Path -AllowMissing:$AllowMissing
    if ($null -eq $content) { return }
    $destination = Join-Path $Root $Path
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
    [IO.File]::WriteAllBytes($destination, $content)
}

function Get-PrBodyPolicyFromBase {
    param([string]$GhExe, [string]$Repo, [string]$Sha, [string]$Root)
    $revision = @{ GhExe = $GhExe; Repo = $Repo; Sha = $Sha; Root = $Root }
    Save-PrBodyPolicyFile @revision -Path '.anwisa/factory.json'
    $manifest = Get-Content -LiteralPath (Join-Path $Root '.anwisa/factory.json') -Raw | ConvertFrom-Json -AsHashtable
    # The first pin PR adds the workflow and policy together. Replay the same
    # migration against the original base inputs in scratch.
    if ($manifest.targetRepo -eq $Repo -and $manifest.gateSets.prGates -is [array] -and
        $manifest.gateSets.prGates -notcontains 'pr-body' -and -not $manifest.gateSets.Contains('prBody')) {
        foreach ($path in @('review-policy.json', 'kit/tools/readability-check.ps1', '.github/workflows/verify.yml')) {
            Save-PrBodyPolicyFile @revision -Path $path -AllowMissing
        }
        if (Test-Path -LiteralPath (Join-Path $Root '.github/workflows/verify.yml')) {
            & "$PSScriptRoot/migrations/3594-pr-body.ps1" -TargetPath $Root
        }
    }
    & "$PSScriptRoot/migrations/4095-live-check.ps1" -TargetPath $Root
    $policy = Get-ConsumerPrBodyPolicy -RepoRoot $Root
    if (-not $policy) { throw 'The trusted base has no enabled PR-body policy.' }
    return $policy
}

function Test-RemotePrBodyCarryOver {
    param([string]$GhExe, [string]$Repo, [string]$ReadHead, [string]$HeadSha, [string[]]$Carry)
    try {
        $comparison = Get-GhCommitComparison -GhExe $GhExe -Repo $Repo -BaseSha $ReadHead -HeadSha $HeadSha
        if ($comparison.status -notin @('ahead', 'identical') -or $comparison.merge_base_commit.sha -cne $ReadHead) {
            return $false
        }
        # Compare returns at most 300 changed files, even with pagination.
        if ($comparison.files -isnot [array] -or $comparison.files.Count -ge 300) { return $false }
        foreach ($file in $comparison.files) {
            if (-not $file.filename -or ($file.status -eq 'renamed' -and -not $file.previous_filename)) { return $false }
            foreach ($path in @($file.filename, $file.previous_filename) | Where-Object { $_ }) {
                if (-not (Test-ConsumerPathGlob @($path) $Carry -CaseSensitive)) { return $false }
            }
        }
        return $true
    }
    catch {
        Write-Host "Blind-Read carry-over unavailable: $($_.Exception.Message)"
        return $false
    }
}

function Get-PrBodyComments {
    param([string]$GhExe, [string]$Repo, [int]$PRNumber)
    $result = Invoke-Gh -GhExe $GhExe -GhArgs @('api', "repos/$Repo/issues/$PRNumber/comments", '--paginate', '--slurp')
    if ($result.ExitCode -ne 0) { throw "PR comments API read failed: $($result.StdErr)" }
    $result.Output | ConvertFrom-Json | ForEach-Object { $_ }
}

function Get-PrBodyCommentRevision {
    param([object[]]$Comments)
    # Compare evidence and its source while allowing unrelated reaction changes.
    ConvertTo-Json -Compress -InputObject @($Comments | Select-Object id, body)
}

function Invoke-PrBodyCheckMain {
    param([string]$BodyFile, [int]$PRNumber, [string]$Repo,
          [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
          [string]$Ref = 'origin/main', [string[]]$Labels = @(), [string]$GhPath, [string]$CommentsFile,
          [switch]$ConsumerCI, [ref]$CheckedRevision)
    $scratch = $null
    try {
        Set-GhOutputEncoding
        $gh = Resolve-GhExe -GhPath $GhPath
        $Repo = Resolve-Repo -Repo $Repo -StartDir $RepoRoot
        $policy = if (-not $ConsumerCI) { Get-ConsumerPrBodyPolicy -RepoRoot $RepoRoot }
        $comments = @()
        $headSha = ''
        if ($PRNumber) {
            $result = Invoke-Gh -GhExe $gh -GhArgs @('api', "repos/$Repo/pulls/$PRNumber")
            if ($result.ExitCode -ne 0) { throw "PR API read failed: $($result.StdErr)" }
            $pr = $result.Output | ConvertFrom-Json
            if (-not $pr.PSObject.Properties['body']) { throw 'PR API response has no body' }
            $body = [string]$pr.body
            if ($BodyFile) { $body = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $BodyFile)) }
            $headSha = [string]$pr.head.sha
            if ($ConsumerCI) {
                if ($pr.state -eq 'closed') { return 0 }
                if ($headSha -cnotmatch '^[a-f0-9]{40}$' -or $pr.base.sha -cnotmatch '^[a-f0-9]{40}$' -or
                    $pr.base.repo.full_name -ne $Repo) { throw 'PR API did not return trusted base and head identities.' }
                if ($CheckedRevision) {
                    $CheckedRevision.Value = [pscustomobject]@{ Pr = $pr; CommentRevision = $null }
                }
                $scratch = [IO.Directory]::CreateTempSubdirectory('pr-body-')
                $RepoRoot = $scratch.FullName
                Write-Host "Read PR #$PRNumber policy from $Repo at $($pr.base.sha) for head $headSha"
                $policy = Get-PrBodyPolicyFromBase -GhExe $gh -Repo $Repo -Sha $pr.base.sha -Root $RepoRoot
            }
            $Labels = @(Get-IssueBodyLabelNames $pr.labels)
            $result = Invoke-Gh -GhExe $gh -GhArgs @('api', "repos/$Repo/pulls/$PRNumber/files", '--paginate', '--slurp')
            if ($result.ExitCode -ne 0) { throw "PR files API read failed: $($result.StdErr)" }
            $fileRows = @($result.Output | ConvertFrom-Json | ForEach-Object { $_ })
            if ($ConsumerCI -and ($null -eq $pr.changed_files -or $pr.changed_files -ne $fileRows.Count)) {
                throw 'PR files API did not return every changed file.'
            }
            $evidenceFiles = @($fileRows | ForEach-Object { $_.filename; if ($_.previous_filename) { $_.previous_filename } })
            $files = @($fileRows |
                Where-Object status -ne 'removed' | ForEach-Object filename)
            if ($policy -and $policy.liveCheck.enabled -and
                (-not $ConsumerCI -or @(Get-ConsumerVisiblePaths $evidenceFiles $policy.liveCheck).Count)) {
                $comments = @(Get-PrBodyComments -GhExe $gh -Repo $Repo -PRNumber $PRNumber)
                if ($ConsumerCI -and $CheckedRevision) {
                    $CheckedRevision.Value.CommentRevision = Get-PrBodyCommentRevision -Comments $comments
                }
            }
        }
        else {
            $body = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $BodyFile))
            $base = Get-GitOutput @('merge-base', 'HEAD', $Ref) $RepoRoot
            if ($base.ExitCode -ne 0 -or -not $base.Lines[0]) { throw "Cannot find merge-base with $Ref" }
            $diff = Get-GitOutput @('-c', 'core.quotePath=false', 'diff', '--name-only', '--diff-filter=ACMRT', $base.Lines[0]) $RepoRoot
            $untracked = Get-GitOutput @('ls-files', '--others', '--exclude-standard') $RepoRoot
            if ($diff.ExitCode -ne 0 -or $untracked.ExitCode -ne 0) { throw 'Cannot read local changed paths' }
            $files = @(@($diff.Lines) + @($untracked.Lines) | Where-Object { $_ } | Select-Object -Unique)
            # Evidence classes include deleted paths and both sides of a rename.
            if ($policy) {
                $allDiff = Get-GitOutput @('-c', 'core.quotePath=false', 'diff', '--name-only', '--no-renames', $base.Lines[0]) $RepoRoot
                $head = Get-GitOutput @('rev-parse', 'HEAD') $RepoRoot
                if ($allDiff.ExitCode -ne 0 -or $head.ExitCode -ne 0) { throw 'Cannot read evidence paths/head' }
                $evidenceFiles = @(@($allDiff.Lines) + @($untracked.Lines) | Where-Object { $_ })
                $headSha = [string]$head.Lines[0]
            }
            if ($CommentsFile) {
                $comments = @(Get-Content -LiteralPath $CommentsFile -Raw | ConvertFrom-Json | ForEach-Object { $_ })
            }
        }
        $body = [regex]::Replace($body, '(?s)<!--.*?-->', '')
        $tasks = @(Get-ClosingKeywordIssueNumbers (Remove-MarkdownCodeSpans $body))
        # Consumer linked-issue still owns validity/state/closing-intent checks. Reuse its
        # partial-reference parser so this additional gate accepts the same task form.
        if ($policy) {
            $tasks = @(@($tasks) + @(Get-FixesPartialIssueNumbers (Remove-MarkdownCodeSpans $body)) | Select-Object -Unique)
        }
        if (-not $tasks.Count -and $Labels -notcontains 'no-issue') {
            Write-Host '::error::pr-body [linked-issue]: add Closes #N for the linked task.'
            return 1
        }
        $defect = $false
        foreach ($number in $tasks) {
            $result = Invoke-Gh -GhExe $gh -GhArgs @('api', "repos/$Repo/issues/$number")
            if ($result.ExitCode -ne 0) { throw "Linked issue #$number API read failed: $($result.StdErr)" }
            $issue = $result.Output | ConvertFrom-Json
            if ($issue.pull_request) {
                if ($Labels -contains 'no-issue') { continue }
                Write-Host "::error::pr-body [linked-issue]: #$number is a PR, not a task."
                return 1
            }
            if (@(Get-IssueBodyLabelNames $issue.labels) -contains 'type:defect') { $defect = $true }
        }
        # Consumer game bodies keep their legacy Russian headings; anwisa's own are English only.
        $problem = Get-NewTestsSectionProblem $body @($files | Where-Object { Test-NewTestsFilePath $_ }) -AcceptLegacyHeading:([bool]$policy)
        if ($problem) {
            Write-Host "::error::pr-body [new-tests]: $problem"
            return 1
        }
        if ($defect) {
            # \u0441\u043e\u0441\u0435\u0434\u043d\u0438\u0435 \u0441\u043b\u0443\u0447\u0430\u0438 = "neighbouring cases" (consumer legacy heading).
            $neighbours = '(?i)neighbou?r(?:ing)?\s+cases'
            if ($policy) { $neighbours += '|\u0441\u043e\u0441\u0435\u0434\u043d\u0438\u0435\s+\u0441\u043b\u0443\u0447\u0430\u0438' }
            $section = Get-PrBodyReviewSection $body $neighbours -AllowParagraphLabel
            if ([string]::IsNullOrWhiteSpace($section)) {
                Write-Host '::error::pr-body [neighbor-cases]: fill ## Neighbouring cases for type:defect, or write "class = one case, because ...".'
                return 1
            }
        }
        if ($policy) {
            $reason = Test-ConsumerPrBodyEvidence -Body $body -Files $evidenceFiles -Comments $comments -Policy $policy -HeadSha $headSha
            if ($reason) { Write-Host "::error::pr-body $reason"; return 1 }
            if ($policy.liveCheck.readabilityScript -and @(Get-ConsumerVisiblePaths $evidenceFiles $policy.liveCheck).Count) {
                # The game owns its evidence protocol. Load its pure predicate and pass the
                # proposed body too, so local and published checks judge identical text.
                if ($ConsumerCI) {
                    Save-PrBodyPolicyFile -GhExe $gh -Repo $Repo -Sha $pr.base.sha -Root $RepoRoot -Path $policy.liveCheck.readabilityScript
                }
                . (Join-Path $RepoRoot $policy.liveCheck.readabilityScript)
                $readPr = [pscustomobject]@{ body = $body; headRefOid = $headSha }
                if ((Get-Command Test-ReadabilityEvidence).Parameters.ContainsKey('AcceptHead')) {
                    $carry = @($policy.liveCheck.carryOver)
                    $gitOutput = ${function:Get-GitOutput}
                    $pathGlob = ${function:Test-ConsumerPathGlob}
                    $acceptHead = {
                        param([string]$readHead)
                        if ($readHead -cnotmatch '^[0-9a-f]{40}([0-9a-f]{24})?$' -or $headSha -cnotmatch '^[0-9a-f]{40}([0-9a-f]{24})?$') { return $false }
                        $ancestor = & $gitOutput @('merge-base', '--is-ancestor', $readHead, $headSha) $RepoRoot
                        if ($ancestor.ExitCode -ne 0) { return $false }
                        $diff = & $gitOutput @('-c', 'core.quotePath=false', 'diff', '--no-renames', '--name-only', $readHead, $headSha, '--') $RepoRoot
                        if ($diff.ExitCode -ne 0) { return $false }
                        foreach ($path in $diff.Lines) {
                            if (-not (& $pathGlob @([string]$path) $carry -CaseSensitive)) { return $false }
                        }
                        return $true
                    }.GetNewClosure()
                    if ($ConsumerCI) {
                        $acceptHead = {
                            param([string]$readHead)
                            Test-RemotePrBodyCarryOver -GhExe $gh -Repo $Repo -ReadHead $readHead -HeadSha $headSha -Carry $carry
                        }
                    }
                    $reason = Test-ReadabilityEvidence $readPr $comments -AcceptHead $acceptHead
                } else {
                    $reason = Test-ReadabilityEvidence $readPr $comments
                }
                if ($reason -and -not $PRNumber -and -not $CommentsFile) {
                    # Before publication no comment exists, so a Blind-Read cannot either:
                    # blind-read.ps1 reads frames from the published PR. Report, do not fail.
                    Write-Host "pr-body [readability]: independent read pending; it is done after publication (blind-read.ps1 -PRNumber), then rerun this check with -PRNumber. Now: $reason"
                }
                elseif ($reason) { Write-Host "::error::pr-body [readability]: $reason"; return 1 }
            }
            if ($policy.bypassScript) {
                if ($ConsumerCI) {
                    Save-PrBodyPolicyFile -GhExe $gh -Repo $Repo -Sha $pr.base.sha -Root $RepoRoot -Path $policy.bypassScript
                }
                $savedBody = $env:PR_BODY
                Push-Location $RepoRoot
                try {
                    $env:PR_BODY = $body
                    & pwsh -NoProfile -File (Join-Path $RepoRoot $policy.bypassScript) | Out-Host
                    if ($LASTEXITCODE -ne 0) { return $(if ($LASTEXITCODE -eq 1) { 1 } else { 2 }) }
                }
                finally { $env:PR_BODY = $savedBody; Pop-Location }
            }
        }
        Write-Host 'pr-body: linked-issue, new-tests and neighbor-cases passed; answer quality remains subject to review.'
        return 0
    }
    catch {
        Write-Host "::error::pr-body tooling error: $($_.Exception.Message)"
        return 2
    }
    finally {
        if ($scratch) { Remove-Item -LiteralPath $scratch.FullName -Recurse -Force }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $checkedRevision = $null
    [void]$entryParameters.Remove('PublishStatus')
    $code = Invoke-PrBodyCheckMain @entryParameters -CheckedRevision ([ref]$checkedRevision)
    if ($PublishStatus -and $checkedRevision) {
        # A comment recheck updates the status on the PR head. The Actions job
        # reports execution and publication errors.
        $jobCode = if ($code -eq 2) { 2 } else { 0 }
        $checkedPr = $checkedRevision.Pr
        $statusRepo = $checkedPr.base.repo.full_name
        $ghPath = $entryParameters.GhPath
        $gh = Resolve-GhExe -GhPath $ghPath
        $current = Invoke-Gh -GhExe $gh -GhArgs @('api', "repos/$statusRepo/pulls/$($entryParameters.PRNumber)")
        if ($current.ExitCode -ne 0) { throw "Cannot confirm current PR head: $($current.StdErr)" }
        $livePr = $current.Output | ConvertFrom-Json
        if ($livePr.state -eq 'open' -and $livePr.head.sha -ceq $checkedPr.head.sha -and
            $livePr.base.sha -ceq $checkedPr.base.sha -and $livePr.body -ceq $checkedPr.body) {
            if ($null -ne $checkedRevision.CommentRevision) {
                $liveComments = @(Get-PrBodyComments -GhExe $gh -Repo $statusRepo -PRNumber $entryParameters.PRNumber)
                if ((Get-PrBodyCommentRevision -Comments $liveComments) -cne $checkedRevision.CommentRevision) {
                    Write-Host 'PR comments changed during the check. A fresh run will publish its own verdict.'
                    exit $jobCode
                }
            }
            $state = if ($code -eq 0) { 'success' } else { 'failure' }
            & "$PSScriptRoot/publish-ci-status.ps1" -Repo $statusRepo -GhPath $ghPath -Sha $checkedPr.head.sha -Context pr-body -State $state `
                -Description "PR body check $state" -TargetUrl "$env:GITHUB_SERVER_URL/$statusRepo/actions/runs/$env:GITHUB_RUN_ID"
            if ($LASTEXITCODE -ne 0) { exit 2 }
        } else {
            Write-Host 'PR revision, body, or state changed during the check. A fresh run will publish its own verdict.'
        }
        exit $jobCode
    }
    exit $code
}
