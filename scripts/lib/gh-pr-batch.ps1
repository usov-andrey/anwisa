# One batched GraphQL read of every open PR of a repository per loop pass.
#
# Before: the pass read the PR list (1 GraphQL call), then per PR the PR route read the PR
# (`gh pr view`, GraphQL), the review gate read its head (`gh pr view`, GraphQL) and
# review-verdict.ps1 its lastEditedAt (GraphQL), and the pass read the reviews again for the
# rework round (REST). At 16 open PRs every 4 minutes that is ~50 GraphQL calls per pass from one
# user; on 30.09 the whole conveyor stopped on GitHub's secondary limit for about an hour.
#
# Now: ONE query (paginated by 50) returns state, reviews, checks, labels and closing issues of
# every open PR. The loop turns it into
#   - the `gh pr list --json ...` items it used before (ConvertTo-GhPrListItem), and
#   - a prefetch file: for each read the PR route would make, the exact argument list
#     (the builders below - the callers use the SAME builders, so the keys cannot drift) mapped
#     to the stdout `gh` would have printed. Invoke-Gh (scripts/lib/gh.ps1) answers those reads
#     from the file when ANWISA_GH_PREFETCH names it; anything not in it goes to GitHub as before.
#
# Reviews for the PR route stay a live REST call on purpose: REST `commit_id` is what
# Test-ReviewStandsAtHead falls back to for an unstamped review, and GraphQL's
# review commit is not proven to carry the same value. REST was not the limit that stopped us.
#
# Dot-sourced: . "$PSScriptRoot/lib/gh-pr-batch.ps1"  (needs gh.ps1)

# ---------------------------------------------------------------- argument builders (single source)

# The PR route's PR read.
function Get-PrNextActionViewArgs {
    param([Parameter(Mandatory = $true)][int]$PRNumber, [Parameter(Mandatory = $true)][string]$Repo)
    return @('pr', 'view', "$PRNumber", '--repo', $Repo, '--json', 'headRefOid,mergeStateStatus,statusCheckRollup,isDraft,updatedAt,body,closingIssuesReferences')
}

# review-verdict.ps1's Get-PrBodyLastEditedAt read.
function Get-PrBodyLastEditedAtArgs {
    param([Parameter(Mandatory = $true)][int]$PRNumber, [Parameter(Mandatory = $true)][string]$Repo)
    $parts = $Repo.Split('/')
    $query = 'query($owner:String!,$repo:String!,$number:Int!){ repository(owner:$owner,name:$repo){ pullRequest(number:$number){ lastEditedAt } } }'
    return @('api', 'graphql', '-f', "query=$query", '-f', "owner=$($parts[0])", '-f', "repo=$($parts[1])", '-F', "number=$PRNumber")
}

# ---------------------------------------------------------------- the batched query

$script:GhOpenPrBatchQuery = @'
query($owner:String!,$name:String!,$after:String){
  repository(owner:$owner,name:$name){
    pullRequests(states:OPEN,first:50,after:$after,orderBy:{field:CREATED_AT,direction:ASC}){
      pageInfo{ hasNextPage endCursor }
      nodes{
        number headRefOid headRefName createdAt updatedAt lastEditedAt isDraft mergeStateStatus body
        labels(first:50){ nodes{ id name description color } }
        autoMergeRequest{ enabledAt mergeMethod enabledBy{ login } }
        closingIssuesReferences(first:20){ nodes{ id number url repository{ id name owner{ id login } } } }
        reviews(first:100){ totalCount nodes{ databaseId state submittedAt author{ login } } }
        commits(last:1){ nodes{ commit{ oid statusCheckRollup{ contexts(first:100){ totalCount nodes{
          __typename
          ... on CheckRun{ name status conclusion startedAt completedAt detailsUrl checkSuite{ workflowRun{ workflow{ name } } } }
          ... on StatusContext{ context state targetUrl createdAt }
        } } } } } }
      }
    }
  }
}
'@

# Every open PR node of $Repo, one GraphQL call per 50 PRs. Throws on a failed call (the caller
# turns that into a step failure, or into a rate-limit pause when the invoker logged it limited).
# -Invoker defaults to shared gh.ps1's Invoke-Gh; the old loop passed its own watchdog-wrapped
# invoker so this, its single largest GraphQL read, kept its call watchdog
# too - this file has no dependency on that watchdog itself.
function Invoke-GhOpenPrBatch {
    param([Parameter(Mandatory = $true)][string]$GhExe, [Parameter(Mandatory = $true)][string]$Repo, [scriptblock]$Invoker = ${function:Invoke-Gh})
    $parts = $Repo.Split('/')
    $nodes = New-Object System.Collections.Generic.List[object]
    $after = $null
    for ($page = 0; $page -lt 20; $page++) {
        $a = @('api', 'graphql', '-f', "query=$script:GhOpenPrBatchQuery", '-f', "owner=$($parts[0])", '-f', "name=$($parts[1])")
        if ($after) { $a += @('-f', "after=$after") }
        $r = & $Invoker $GhExe $a
        if ($r.ExitCode -ne 0) { throw "gh api graphql (open PR batch, $Repo) failed: $($r.StdErr) $($r.Output)" }
        $data = $r.Output | ConvertFrom-Json
        if ($data.errors) { throw "gh api graphql (open PR batch, $Repo) returned errors: $(@($data.errors | ForEach-Object { $_.message }) -join '; ')" }
        $conn = $data.data.repository.pullRequests
        foreach ($n in @($conn.nodes)) { if ($n) { $nodes.Add($n) } }
        if (-not $conn.pageInfo.hasNextPage) { break }
        $after = [string]$conn.pageInfo.endCursor
    }
    return $nodes.ToArray()
}

# ---------------------------------------------------------------- pure conversions

# gh prints a GraphQL null time as Go's zero time and a null enum as "".
function ConvertTo-GhCliTime {
    param($Value)
    if ($null -eq $Value -or [string]::IsNullOrEmpty([string]$Value)) { return '0001-01-01T00:00:00Z' }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) }
    return [string]$Value
}

function ConvertTo-GhRollupEntry {
    param([Parameter(Mandatory = $true)]$Node)
    if ([string]$Node.__typename -eq 'StatusContext') {
        return [ordered]@{
            __typename = 'StatusContext'
            context    = [string]$Node.context
            startedAt  = ConvertTo-GhCliTime $Node.createdAt
            state      = [string]$Node.state
            targetUrl  = [string]$Node.targetUrl
        }
    }
    $wf = ''
    if ($Node.checkSuite -and $Node.checkSuite.workflowRun -and $Node.checkSuite.workflowRun.workflow) { $wf = [string]$Node.checkSuite.workflowRun.workflow.name }
    return [ordered]@{
        __typename   = 'CheckRun'
        completedAt  = ConvertTo-GhCliTime $Node.completedAt
        conclusion   = $(if ($null -eq $Node.conclusion) { '' } else { [string]$Node.conclusion })
        detailsUrl   = [string]$Node.detailsUrl
        name         = [string]$Node.name
        startedAt    = ConvertTo-GhCliTime $Node.startedAt
        status       = [string]$Node.status
        workflowName = $wf
    }
}

function Get-GhBatchRollup {
    param([Parameter(Mandatory = $true)]$Node)
    $commit = @($Node.commits.nodes) | Select-Object -Last 1
    if (-not $commit -or -not $commit.commit.statusCheckRollup) { return [pscustomobject]@{ Complete = $true; Entries = @() } }
    $ctx = $commit.commit.statusCheckRollup.contexts
    $entries = @(@($ctx.nodes) | Where-Object { $_ } | ForEach-Object { ConvertTo-GhRollupEntry -Node $_ })
    return [pscustomobject]@{ Complete = ([int]$ctx.totalCount -le $entries.Count); Entries = $entries }
}

# The item `gh pr list --json number,headRefOid,headRefName,createdAt,labels,isDraft,
# autoMergeRequest,closingIssuesReferences` printed (Get-FactoryOpenPrs' old call), plus
# `changesRequested` (CHANGES_REQUESTED verdicts, $null when the review list was cut at 100) and
# `mergeStateStatus` (the loop's auto-merge nudge and Test-WorkerTurn read it).
function ConvertTo-GhPrListItem {
    param([Parameter(Mandatory = $true)]$Node)
    $auto = $null
    if ($Node.autoMergeRequest) {
        $auto = [pscustomobject]@{ enabledAt = $Node.autoMergeRequest.enabledAt; mergeMethod = $Node.autoMergeRequest.mergeMethod; enabledBy = $Node.autoMergeRequest.enabledBy }
    }
    $reviews = @($Node.reviews.nodes | Where-Object { $_ })
    $cr = if ([int]$Node.reviews.totalCount -le $reviews.Count) { @($reviews | Where-Object { $_.state -eq 'CHANGES_REQUESTED' }).Count } else { $null }
    return [pscustomobject]@{
        number                  = [int]$Node.number
        headRefOid              = [string]$Node.headRefOid
        headRefName             = [string]$Node.headRefName
        createdAt               = $Node.createdAt
        labels                  = @($Node.labels.nodes | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ id = $_.id; name = $_.name; description = $_.description; color = $_.color } })
        isDraft                 = [bool]$Node.isDraft
        body                    = [string]$Node.body
        autoMergeRequest        = $auto
        closingIssuesReferences = @($Node.closingIssuesReferences.nodes | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ id = $_.id; number = [int]$_.number; repository = $_.repository; url = $_.url } })
        changesRequested        = $cr
        mergeStateStatus        = [string]$Node.mergeStateStatus
    }
}

# {prefetch key -> stdout} for the reads the PR route makes for one PR. A PR whose check
# list was cut at 100 contributes no `pr view` entry (that read stays live and complete).
function Get-GhPrPrefetchEntries {
    param([Parameter(Mandatory = $true)]$Node, [Parameter(Mandatory = $true)][string]$Repo)
    $n = [int]$Node.number
    $out = [ordered]@{}
    $out[(Get-GhPrefetchKey -GhArgs (Get-PrBodyLastEditedAtArgs -PRNumber $n -Repo $Repo))] = (@{ data = @{ repository = @{ pullRequest = @{ lastEditedAt = $(if ($Node.lastEditedAt) { ConvertTo-GhCliTime $Node.lastEditedAt } else { $null }) } } } } | ConvertTo-Json -Depth 6 -Compress)
    $rollup = Get-GhBatchRollup -Node $Node
    if ($rollup.Complete) {
        $view = [ordered]@{
            body              = [string]$Node.body
            closingIssuesReferences = @($Node.closingIssuesReferences.nodes | Where-Object { $_ } | ForEach-Object { [ordered]@{ id = $_.id; number = [int]$_.number; repository = $_.repository; url = $_.url } })
            headRefOid        = [string]$Node.headRefOid
            isDraft           = [bool]$Node.isDraft
            mergeStateStatus  = [string]$Node.mergeStateStatus
            statusCheckRollup = @($rollup.Entries)
            updatedAt         = ConvertTo-GhCliTime $Node.updatedAt
        }
        $out[(Get-GhPrefetchKey -GhArgs (Get-PrNextActionViewArgs -PRNumber $n -Repo $Repo))] = (ConvertTo-Json -InputObject $view -Depth 8 -Compress)
    }
    return $out
}

# Writes the prefetch file for one pass; returns its path.
function Write-GhPrefetchFile {
    param([Parameter(Mandatory = $true)][string]$Path, [AllowEmptyCollection()][object[]]$Nodes = @(), [Parameter(Mandatory = $true)][string]$Repo)
    $all = [ordered]@{}
    foreach ($node in $Nodes) {
        $e = Get-GhPrPrefetchEntries -Node $node -Repo $Repo
        foreach ($k in $e.Keys) { $all[$k] = $e[$k] }
    }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    (ConvertTo-Json -InputObject $all -Depth 4 -Compress) | Set-Content -LiteralPath $Path -Encoding UTF8
    return $Path
}
