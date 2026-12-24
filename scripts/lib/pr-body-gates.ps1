# The one helper that runs the PR-body checks before a body reaches GitHub. Caller:
# the PreToolUse hook scripts/hooks/deny-pr-body-gates.ps1 (a worker's own `gh pr create` /
# `gh pr edit`).
# The CI scripts run unchanged with the CI arguments (-PRNumber -Repo); only their `gh` reads of the PR
# (body, title, labels, changed files) and of the task are answered from a local ANWISA_GH_PREFETCH file.

. (Join-Path $PSScriptRoot 'gh.ps1')
. (Join-Path $PSScriptRoot 'issue-references.ps1')
. (Join-Path $PSScriptRoot 'issue-body-requirements.ps1')

# A body closing a type:defect task states each neighbouring case. Returns $null when it
# does, applies, or cannot be decided; else the status ('no-section' / 'empty-section').
function Get-PrBodyNeighborGateDetail {
    param([string]$Repo, [int]$IssueNumber, [string]$GhExe, [string]$Body)
    if (-not $Body -or @(Get-ClosingKeywordIssueNumbers (Remove-MarkdownCodeSpans $Body)) -notcontains $IssueNumber) { return $null }
    $issueView = Invoke-Gh -GhExe $GhExe -GhArgs @('issue', 'view', [string]$IssueNumber, '--repo', $Repo, '--json', 'labels')
    $issueRow = if ($issueView.ExitCode -eq 0) { try { (@($issueView.Output) -join "`n") | ConvertFrom-Json } catch { $null } } else { $null }
    if (-not ($issueRow -and (@(Get-IssueBodyLabelNames -Labels $issueRow.labels) -contains 'type:defect'))) { return $null }
    $neighbors = Get-PrBodyNeighborCasesStatus -Body $Body
    if ($neighbors -ne 'ok') { return $neighbors }
    return $null
}

# Runs new-tests-check and linked-issue-check on the body about to be published.
# Returns $null when green or inconclusive (exit 2: a CI-only read, e.g. other issues' state - CI decides),
# else @{ Check; Detail } with the check's own message.
function Test-PrBodyCiGates {
    param([string]$Repo, [int]$IssueNumber, [string]$Worktree, [string]$GhExe, [string]$Body, [string]$Title, [string[]]$Labels = @(), [int]$PrNumber = 1)
    $nameStatus = & git -C $Worktree diff --name-status 'origin/main...HEAD' 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $files = @(foreach ($line in @($nameStatus)) {
        $cols = ([string]$line) -split "`t"
        if ($cols.Count -lt 2) { continue }
        [ordered]@{ filename = $cols[-1]; status = $(if ($cols[0] -like 'D*') { 'removed' } elseif ($cols[0] -like 'A*') { 'added' } else { 'modified' }) }
    })
    $key = { param($a) (@($a | ForEach-Object { [string]$_ }) -join [char]0x1f) }
    $prefetch = [ordered]@{}
    $prefetch[(& $key @('pr', 'view', "$PrNumber", '--repo', $Repo, '--json', 'body'))] = (@{ body = $Body } | ConvertTo-Json -Compress)
    $prefetch[(& $key @('api', "repos/$Repo/pulls/$PrNumber/files", '--paginate'))] = (ConvertTo-Json -InputObject @($files) -Compress)
    $labelRows = @($Labels | ForEach-Object { @{ name = $_ } })
    $prefetch[(& $key @('pr', 'view', "$PrNumber", '--repo', $Repo, '--json', 'body,labels,title,closingIssuesReferences,commits,createdAt'))] =
        (@{ body = $Body; title = $Title; labels = $labelRows; closingIssuesReferences = @(); commits = @() } | ConvertTo-Json -Compress -Depth 5)
    # The task's own state and labels (linked-issue reads `umbrella`); OPEN by contract if unreadable.
    $issueArgs = @('issue', 'view', [string]$IssueNumber, '--repo', $Repo, '--json', 'state,labels,url')
    $issueJson = (@{ state = 'OPEN'; labels = @(); url = "https://github.com/$Repo/issues/$IssueNumber" } | ConvertTo-Json -Compress -Depth 4)
    $issueView = Invoke-Gh -GhExe $GhExe -GhArgs $issueArgs
    if ($issueView.ExitCode -eq 0) {
        $issueRow = try { (@($issueView.Output) -join "`n") | ConvertFrom-Json } catch { $null }
        if ($issueRow -and $issueRow.PSObject.Properties['state']) { $issueJson = (@($issueView.Output) -join "`n") }
    }
    $prefetch[(& $key $issueArgs)] = $issueJson
    $prefetchFile = [System.IO.Path]::GetTempFileName()
    $saved = $env:ANWISA_GH_PREFETCH
    try {
        Set-Content -LiteralPath $prefetchFile -Value ($prefetch | ConvertTo-Json -Compress) -Encoding utf8
        $env:ANWISA_GH_PREFETCH = $prefetchFile
        $pwsh = (Get-Process -Id $PID).Path
        foreach ($check in @('new-tests-check', 'linked-issue-check')) {
            $script = Join-Path (Split-Path -Parent $PSScriptRoot) "$check.ps1"
            if (-not (Test-Path -LiteralPath $script)) { continue }
            $out = & $pwsh -NoProfile -File $script -PRNumber $PrNumber -Repo $Repo 2>&1
            if ($LASTEXITCODE -eq 1) {
                return @{ Check = $check; Detail = ((@($out) -join "`n") -replace '(?m)^::error::', '').Trim() }
            }
        }
        return $null
    }
    finally {
        if ($null -eq $saved) { Remove-Item -LiteralPath 'Env:ANWISA_GH_PREFETCH' -ErrorAction SilentlyContinue } else { $env:ANWISA_GH_PREFETCH = $saved }
        Remove-Item -LiteralPath $prefetchFile -Force -ErrorAction SilentlyContinue
    }
}

# All body checks in one call: neighbor cases, then the CI scripts. $null = pass.
function Test-PrBodyGates {
    param([string]$Repo, [int]$IssueNumber, [string]$Worktree, [string]$GhExe, [string]$Body, [string]$Title, [string[]]$Labels = @(), [int]$PrNumber = 1)
    $neighbors = Get-PrBodyNeighborGateDetail -Repo $Repo -IssueNumber $IssueNumber -GhExe $GhExe -Body $Body
    if ($neighbors) {
        return @{ Check = 'neighbor-cases'; Detail = "the PR body has no usable neighbor-cases section ($neighbors); list each neighbour with its outcome or state the class is one case, with the reason." }
    }
    return (Test-PrBodyCiGates -Repo $Repo -IssueNumber $IssueNumber -Worktree $Worktree -GhExe $GhExe -Body $Body -Title $Title -Labels $Labels -PrNumber $PrNumber)
}
