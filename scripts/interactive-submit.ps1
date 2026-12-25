#Requires -Version 7
# Import a finished document through the existing Sortie implement/review cycle.
# Commit first. Supply an English task contract and an English PR body outside the checkout;
# this command supplies Closes/tests-head. State in .sortie/interactive-submit.json resumes
# recorded steps on the same head. No approval, merge, protection or live-install writes here.
# The supplier repository that this source's manifest names accepts no automatically filed
# issues (ADR-014, amendment of 2026-12-25): there the command refuses before the test run and
# any GitHub write, and the document goes up as an ordinary pull request.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Title,
    [Parameter(Mandatory)][string]$PRTitle,
    [Parameter(Mandatory)][string]$IssueBodyFile,
    [Parameter(Mandatory)][string]$PRBodyFile
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/gh.ps1')
. (Join-Path $PSScriptRoot 'lib/supplier-repo.ps1')
. (Join-Path $PSScriptRoot 'lib/issue-intake.ps1')
. (Join-Path $PSScriptRoot 'lib/git-diff-paths.ps1')
. (Join-Path $PSScriptRoot 'lib/label-names.ps1')

function Invoke-SubmitCommand {
    param([string]$Program, [string[]]$Arguments)
    $output = @(& $Program @Arguments)
    if ($LASTEXITCODE -ne 0) { throw "$Program $($Arguments[0]) failed (exit $LASTEXITCODE)" }
    return ($output -join "`n").Trim()
}

try {
    $root = Invoke-SubmitCommand git @('rev-parse', '--show-toplevel')
    Set-Location -LiteralPath $root
    $branch = Invoke-SubmitCommand git @('branch', '--show-current')
    if (-not $branch -or $branch -in @('main', 'master')) { throw 'Use a document branch, never main or detached HEAD.' }
    # The resume state below is this command's own file, not uncommitted work.
    $porcelain = @('status', '--porcelain', '--', ':(exclude).sortie/interactive-submit.json')
    if (Invoke-SubmitCommand git $porcelain) { throw 'Commit the document first; keep body files outside the checkout.' }
    $issueText = Get-Content -LiteralPath $IssueBodyFile -Raw -Encoding utf8
    $prText = Get-Content -LiteralPath $PRBodyFile -Raw -Encoding utf8
    if ([string]::IsNullOrWhiteSpace($issueText) -or [string]::IsNullOrWhiteSpace($prText)) { throw 'Both body files must be nonempty.' }
    if ($prText -match '(?im)^\s*(?:Closes|Fixes|Resolves)\s+#|^\s*no-issue\b|^\s*tests-head\s') {
        throw 'The command supplies the closing issue and current tests-head line; remove them from PRBodyFile.'
    }
    $repo = Invoke-SubmitCommand gh @('repo', 'view', '--json', 'nameWithOwner', '--jq', '.nameWithOwner')
    $supplier = Get-AnwisaSupplierRepo -RepoRoot $root
    if ($repo -ne $supplier) { throw "This intake is authorized only for $supplier." }
    if (Test-AnwisaSupplierRepo -Repo $repo) { throw "interactive-submit: refused - $(Get-AnwisaSupplierNoFilingMessage -Repo $repo)" }
    $null = Invoke-SubmitCommand git @('fetch', 'origin', 'main')
    $sha = Invoke-SubmitCommand git @('rev-parse', 'HEAD')
    $diff = (Invoke-SubmitCommand git @('-c', 'core.quotePath=false', 'diff', '--name-status', '-M', 'origin/main...HEAD')) -split "`n"
    $paths = @(Get-RenameAwareChangedPaths -NameStatusLines $diff)
    if (-not $paths -or @($paths | Where-Object { $_ -notmatch '\.(md|txt|rst|adoc)$' }).Count) {
        throw 'Only document changes (.md, .txt, .rst, .adoc) are admitted; use an ordinary task for code.'
    }
    $statePath = Join-Path $root '.sortie/interactive-submit.json'
    $state = if (Test-Path -LiteralPath $statePath) { Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } else {
        [pscustomobject]@{ sha = $sha; issue = 0; pr = 0; queued = $false }
    }
    if ($state.sha -ne $sha) { throw 'This checkout has an unfinished import for another head; resume that import before starting another.' }
    if ($state.queued) { Write-Host "Already handed to Sortie: https://github.com/$repo/pull/$($state.pr)"; exit 0 }
    function Save-SubmitState {
        New-Item -ItemType Directory -Force -Path (Split-Path $statePath) | Out-Null
        $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8
    }
    # Use the worker's production runner, before creating anything dispatchable.
    $testLog = Join-Path ([IO.Path]::GetTempPath()) "interactive-submit-$sha.log"
    & pwsh -NoProfile -File (Join-Path $root 'scripts/test-changed.ps1') > $testLog
    if ($LASTEXITCODE -ne 0) { throw "test-changed failed; see $testLog" }
    $stamp = @(Get-Content -LiteralPath $testLog | Where-Object { $_ -match "^tests-head $sha (passed \d+ failed 0|no-mapped-tests)$" })
    if ($stamp.Count -ne 1) { throw "Missing successful current-head tests stamp in $testLog" }
    if ((Invoke-SubmitCommand git @('rev-parse', 'HEAD')) -ne $sha -or (Invoke-SubmitCommand git $porcelain)) {
        throw 'The checkout changed during verification; nothing was queued.'
    }
    if (-not $state.issue) {
        # No queue label yet: the PR must exist before Sortie can take ownership.
        $intake = New-IntakeIssue -GhExe (Resolve-GhExe) -Repo $repo -Title $Title -Body $issueText -Labels @('type:process')
        if ($intake.ExitCode -ne 0) { throw "Issue intake failed: $($intake.Output) $($intake.StdErr)" }
        $issueUrl = $intake.Output
        if ($issueUrl -notmatch '/issues/(\d+)$') { throw 'Cannot resolve the created issue number.' }
        $state.issue = [int]$Matches[1]
        Save-SubmitState
    }
    $target = "feature/issue-$($state.issue)"
    $null = Invoke-SubmitCommand git @('push', 'origin', "${sha}:refs/heads/$target")
    if (-not $state.pr) {
        # Recover a PR created just before an interrupted invocation; never open a twin.
        $existing = Invoke-SubmitCommand gh @('pr', 'list', '--repo', $repo, '--state', 'all', '--head', $target, '--json', 'number,state,headRefOid')
        $prs = @($existing | ConvertFrom-Json)
        if ($prs.Count -gt 1) { throw 'More than one PR for the import branch; refusing to choose.' }
        if ($prs.Count) {
            if ($prs[0].state -ne 'OPEN' -or $prs[0].headRefOid -ne $sha) { throw 'The import PR is closed or has another head.' }
            $state.pr = [int]$prs[0].number
        }
        else {
            $body = "Closes #$($state.issue)`n`n$prText`n`n$($stamp[0])`n"
            $bodyPath = Join-Path ([IO.Path]::GetTempPath()) "interactive-submit-$($state.issue)-body.md"
            try {
                Set-Content -LiteralPath $bodyPath -Value $body -Encoding utf8
                $url = Invoke-SubmitCommand gh @('pr', 'create', '--repo', $repo, '--base', 'main', '--head', $target,
                    '--title', $PRTitle, '--body-file', $bodyPath)
            }
            finally { Remove-Item -LiteralPath $bodyPath -Force -ErrorAction SilentlyContinue }
            if ($url -notmatch '/pull/(\d+)$') { throw 'Cannot resolve the created PR number.' }
            $state.pr = [int]$Matches[1]
        }
        Save-SubmitState
    }
    # The ordinary implement session adopts the existing PR and writes scm.json, then Sortie
    # dispatches its independent reviewer. Do not inject a review stage without that receipt.
    # The legacy queue name, or its 3.1 counterpart once the repository is renamed.
    $queue = Resolve-AnwisaWriteLabel -GhExe (Resolve-GhExe) -Repo $repo -Name 'anwisa:sortie'
    $null = Invoke-SubmitCommand gh @('issue', 'edit', "$($state.issue)", '--repo', $repo, '--add-label',
        $queue)
    $state.queued = $true
    Save-SubmitState
    Write-Host "Handed to Sortie: https://github.com/$repo/pull/$($state.pr) (issue #$($state.issue), $sha)"
}
catch { Write-Error $_; exit 1 }
