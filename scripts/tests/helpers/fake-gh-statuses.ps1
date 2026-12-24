# Minimal stand-in for the `gh` CLI's Statuses API surface, used by
# scripts/tests/publish-ci-status.tests.ps1 and scripts/tests/local-ci-run.tests.ps1.
#
# Adapted from the structure of fake-gh-checks.ps1 (deleted together with its only
# consumer, publish-independent-approve-check.tests.ps1; readable in git history)
# (same state-file-by-env-var trick, same
# Get-Flag-style argv parsing, same reasoning for why `--input`/stdin is not involved) for the
# different API surface `scripts/publish-ci-status.ps1` actually calls:
#
#   gh api repos/{repo}/statuses/{sha}         --method POST -f state=... -f context=...
#                                                              [-f description=...] [-f target_url=...]
#   gh api repos/{repo}/commits/{sha}/status   --method GET
#
# `-f key=value` (not `--input`/stdin): `gh api`'s own documented shorthand for form fields, and
# unlike that file's POST/PATCH bodies (which arrived as a JSON file via --input), each
# `-f` here is a separate, possibly-repeated argv pair - parsed by scanning $args for repeated
# "-f" flags, the same style Get-Flag already uses for single flags like "--method", just
# collecting every match instead of only the first.
#
# State file shape:
#   { "nextId": 1, "statuses": [ { "id": 1, "repo": "...", "sha": "...", "state": "...",
#                                    "context": "...", "description": "...", "target_url": "...",
#                                    "created_at": "..." }, ... ] }
# `statuses` is a flat, append-only list across every repo/sha a test has touched, oldest first -
# GET filters and dedupes by repo+sha+context itself, the same way the real combined-status
# endpoint scopes to one commit and reports one entry per context (its most recent).

$ErrorActionPreference = "Stop"

$statePath = $env:ANWISA_GH_STATUSES_STATE
if (-not $statePath) { throw "fake-gh-statuses: ANWISA_GH_STATUSES_STATE is not set - nowhere to keep simulated status state" }

function Get-Flag([string[]]$argv, [string]$name) {
    $idx = [array]::IndexOf($argv, $name)
    if ($idx -lt 0 -or $idx + 1 -ge $argv.Count) { return $null }
    return $argv[$idx + 1]
}

# Collects every "-f key=value" pair in argv, in order - `-f` can repeat (state, context,
# description, target_url are each their own `-f`), unlike "--method" which appears once.
function Get-FormFields([string[]]$argv) {
    $fields = @{}
    for ($i = 0; $i -lt $argv.Count - 1; $i++) {
        if ($argv[$i] -eq "-f") {
            $pair = $argv[$i + 1]
            $eq = $pair.IndexOf("=")
            if ($eq -gt 0) {
                $key = $pair.Substring(0, $eq)
                $value = $pair.Substring($eq + 1)
                $fields[$key] = $value
            }
        }
    }
    return $fields
}

function Load-State {
    if (Test-Path $statePath) {
        $text = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8
        if ($text.Trim()) { return $text | ConvertFrom-Json }
    }
    return [pscustomobject]@{ nextId = 1; statuses = @() }
}

function Save-State($state) {
    ($state | ConvertTo-Json -Depth 12) | Set-Content -LiteralPath $statePath -Encoding UTF8
}

$argv = $args
if ($argv.Count -lt 2 -or $argv[0] -ne "api") {
    Write-Error "fake-gh-statuses: unsupported command: $($argv -join ' ')"
    exit 1
}

$path = $argv[1]
$method = Get-Flag $argv "--method"
if (-not $method) { $method = "GET" }

$state = Load-State

if ($method -eq "POST" -and $path -match "^repos/(?<owner>[^/]+)/(?<name>[^/]+)/statuses/(?<sha>[^/]+)$") {
    $repo = "$($Matches.owner)/$($Matches.name)"
    $sha = $Matches.sha
    $fields = Get-FormFields $argv

    if (-not $fields.ContainsKey("state") -or -not $fields.ContainsKey("context")) {
        Write-Error "fake-gh-statuses: POST statuses requires -f state=... and -f context=..., got: $($argv -join ' ')"
        exit 1
    }

    $id = [int]$state.nextId
    $state.nextId = $id + 1
    $record = [pscustomobject]@{
        id          = $id
        repo        = $repo
        sha         = $sha
        state       = $fields["state"]
        context     = $fields["context"]
        description = $(if ($fields.ContainsKey("description")) { $fields["description"] } else { $null })
        target_url  = $(if ($fields.ContainsKey("target_url")) { $fields["target_url"] } else { $null })
        created_at  = [datetime]::UtcNow.ToString("o")
    }
    $state.statuses = @($state.statuses) + $record
    Save-State $state
    $record | ConvertTo-Json -Depth 12
    exit 0
}

if ($method -eq "GET" -and $path -match "^repos/(?<owner>[^/]+)/(?<name>[^/]+)/commits/(?<sha>[^/]+)/status$") {
    $repo = "$($Matches.owner)/$($Matches.name)"
    $sha = $Matches.sha
    $forThisCommit = @($state.statuses | Where-Object { $_.repo -eq $repo -and $_.sha -eq $sha })

    # Real endpoint's `statuses` array is one entry per context - the most recent submission for
    # that context. Group-Object preserves group membership in encounter order; taking the LAST
    # element of each group is "the most recent", since $state.statuses is append-only.
    $latestPerContext = @($forThisCommit | Group-Object -Property context | ForEach-Object { $_.Group[-1] })

    $overall = "success"
    if (@($latestPerContext | Where-Object { $_.state -eq "error" }).Count -gt 0) { $overall = "error" }
    elseif (@($latestPerContext | Where-Object { $_.state -eq "failure" }).Count -gt 0) { $overall = "failure" }
    elseif (@($latestPerContext | Where-Object { $_.state -eq "pending" }).Count -gt 0) { $overall = "pending" }
    elseif ($latestPerContext.Count -eq 0) { $overall = "pending" }

    ([pscustomobject]@{
            state        = $overall
            total_count  = $latestPerContext.Count
            statuses     = $latestPerContext
            sha          = $sha
        }) | ConvertTo-Json -Depth 12
    exit 0
}

Write-Error "fake-gh-statuses: unsupported api call: method=$method path=$path"
exit 1
