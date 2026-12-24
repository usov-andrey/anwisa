# One copy of the "no GitHub-hosted runners" rule. Dot-sourced by
# scripts/hosted-runner-check.ps1 (the gate a consumer enables through gateSets.treeGates), by
# scripts/factory-config-check.ps1 and by scripts/pr-gates-invariants-check.ps1, so they never
# drift apart.

# The public-CI switch. Standard GitHub-hosted runners are allowed for the public
# repository's CI only; every private repository (the earlier one that held this name until the
# cut-over, the rehearsal repository, the games) keeps its self-hosted runners. A job
# may name a hosted runner through this exact expression:
#   ${{ github.repository == 'usov-andrey/anwisa' && github.event.repository.visibility == 'public' && 'ubuntu-latest' || <self-hosted> }}
# It yields the hosted label only in usov-andrey/anwisa while that repository is public (every
# trigger's payload carries `repository.visibility`; a missing one compares unequal and falls
# back). Everywhere else it yields <self-hosted>, so the gates judge that branch as the job's
# runs-on: a hosted label there, or a switch in any other spelling, stays red.
$script:PublicCiSwitch = '^\$\{\{ github\.repository == ''usov-andrey/anwisa'' && github\.event\.repository\.visibility == ''public'' && ''(?<hosted>ubuntu-latest|macos-latest)'' \|\| (?<rest>.+?) \}\}$'

# A public-only job can use a literal standard runner without an unreachable private
# fallback. Recognize only a jobs.<id>.if sibling in the normal two-space job layout;
# a step condition, neighbouring job, duplicate condition or weaker guard proves nothing.
function Test-PublicOnlyJob([string[]]$Lines, [int]$LineIndex) {
    if ($Lines[$LineIndex] -notmatch '^    runs-on:') { return $false }
    $job = $LineIndex - 1
    while ($job -ge 0 -and ($Lines[$job] -match '^\s*(#.*)?$' -or $Lines[$job] -match '^    ')) { $job-- }
    if ($job -lt 0 -or $Lines[$job] -notmatch '^  [A-Za-z_][\w-]*:\s*(#.*)?$') { return $false }
    $parent = $job - 1
    while ($parent -ge 0 -and ($Lines[$parent] -match '^\s*(#.*)?$' -or $Lines[$parent] -match '^  ')) { $parent-- }
    if ($parent -lt 0 -or $Lines[$parent] -notmatch '^jobs:\s*(#.*)?$') { return $false }
    $conditions = @()
    for ($j = $job + 1; $j -lt $Lines.Count; $j++) {
        if ($Lines[$j] -match '^\s*(#.*)?$') { continue }
        if ($Lines[$j] -notmatch '^    ') { break }
        if ($Lines[$j] -match '^    if:\s*(?<condition>.*)$') {
            $conditions += ($Matches.condition -replace '\s+#.*$', '').Trim()
        }
    }
    return $conditions.Count -eq 1 -and $conditions[0] -ceq "github.repository == 'usov-andrey/anwisa' && github.event.repository.visibility == 'public'"
}

# The runs-on value a job gets outside the public repository. A value in the switch form returns
# its fallback branch, written back as an inline list when it is a quoted label (`'gates'` ->
# `[gates]`) or a fromJSON label array, otherwise as an expression; any other value is returned
# unchanged.
function ConvertTo-SelfHostedRunsOn([string]$Value) {
    $m = [regex]::Match($Value.Trim(), $script:PublicCiSwitch)
    if (-not $m.Success) { return $Value }
    $rest = $m.Groups['rest'].Value
    if ($rest -match "^'(?<label>[\w.\-]+)'$") { return "[$($Matches.label)]" }
    if ($rest -match "^fromJSON\('(?<json>\[[^']*\])'\)$") {
        try { return '[' + (@($Matches.json | ConvertFrom-Json) -join ', ') + ']' } catch { return "`${{ $rest }}" }
    }
    return "`${{ $rest }}"
}

# Runner labels a consumer declares for itself in <Root>/.anwisa/factory.json: ciHosts.runners[].labels,
# or privateRunners.labels when the inventory is private ops data in another repository (anwisa's
# own manifest). A workflow may name such a label instead of the literal `self-hosted`
# (anwisa's own runners carry `gates`, `verify`, ...). A missing or unreadable manifest yields none.
function Get-DeclaredRunnerLabels([string]$Root) {
    $manifest = Join-Path $Root '.anwisa/factory.json'
    if (-not (Test-Path -LiteralPath $manifest)) { return @() }
    try { $cfg = Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return @() }
    return @(@($cfg.ciHosts.runners | Where-Object { $_ } | ForEach-Object { $_.labels }) + @($cfg.privateRunners.labels) | Where-Object { $_ } |
        ForEach-Object { ([string]$_).ToLowerInvariant() } | Select-Object -Unique)
}

# Findings of one workflow file, each "line N: <what>" - a job that may land on a GitHub-hosted
# (metered) runner. A value in the public-CI switch form is judged by its fallback branch.
# Red forms:
#   - a runs-on value (inline, block list, matrix/expression, mapping group/labels) naming
#     ubuntu-*/macos-*/windows-* outside the switch's hosted branch;
#   - a runs-on value that does not prove a self-hosted runner: no `self-hosted` literal and no
#     declared runner label (an expression such as `${{ vars.RUNNER }}` cannot prove it);
#   - `jobs.<id>.uses: owner/repo/.github/workflows/x.yml@ref` - the foreign workflow picks its own
#     runner. A same-repository `uses: ./.github/workflows/x.yml` is not red by itself (its own
#     runs-on is checked when that file is scanned), nor is a step-level `uses: action@ref`.
function Get-WorkflowHostedRunsOn([string]$Path, [string[]]$DeclaredLabels = @()) {
    $hostedLabel = '(?i)(?<![\w-])(ubuntu|macos|windows)-[\w.\-]+'
    $allowed = @('self-hosted') + @($DeclaredLabels | ForEach-Object { ([string]$_).ToLowerInvariant() })
    $findings = [System.Collections.Generic.List[string]]::new()
    $lines = @(Get-Content -LiteralPath $Path -Encoding UTF8)
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $uses = [regex]::Match($lines[$i], '^\s*(?:-\s+)?uses\s*:\s*[''"]?(?<ref>[^\s''"#]+)')
        if ($uses.Success -and $uses.Groups['ref'].Value -match '^[^./][^/]*/[^/]+/\.github/workflows/') {
            $findings.Add("line $($i + 1): uses '$($uses.Groups['ref'].Value)' is an external reusable workflow that picks its own runner")
            continue
        }
        $m = [regex]::Match($lines[$i], '^(?<indent>\s*)(?:-\s+)?runs-on\s*:(?<rest>.*)$')
        if (-not $m.Success) { continue }
        $indent = $m.Groups['indent'].Value.Length
        $value = ($m.Groups['rest'].Value -replace '\s+#.*$', '').Trim()
        # Block form (list items or a group/labels mapping): every line deeper than the key.
        for ($j = $i + 1; $j -lt $lines.Count; $j++) {
            $next = $lines[$j]
            if ($next -match '^\s*(#.*)?$') { continue }
            if ([regex]::Match($next, '^(\s*)').Groups[1].Value.Length -le $indent) { break }
            $value += ' ' + ($next -replace '\s+#.*$', '').Trim()
        }
        $where = "line $($i + 1): runs-on '$value'"
        if ($value -cin @('ubuntu-latest', 'macos-latest') -and (Test-PublicOnlyJob $lines $i)) { continue }
        # The public-CI switch is judged by the branch every other repository takes.
        $judged = ConvertTo-SelfHostedRunsOn $value
        if ($judged -match $hostedLabel) { $findings.Add("$where names a GitHub-hosted label (ubuntu/macos/windows)"); continue }
        $tokens = @($judged -split '[\s,\[\]{}''"]+' | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() })
        if (@($tokens | Where-Object { $allowed -contains $_ }).Count -eq 0) {
            $findings.Add("$where has no self-hosted literal or declared runner label (a GitHub-hosted runner cannot be ruled out)")
        }
    }
    return @($findings)
}

# Findings of every workflow under <Root>/.github/workflows, each "<file>: line N: ...".
function Get-RepoHostedRunnerFindings([string]$Root) {
    $dir = Join-Path $Root '.github/workflows'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $declared = Get-DeclaredRunnerLabels $Root
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension -in '.yml', '.yaml' } | Sort-Object Name)) {
        foreach ($finding in @(Get-WorkflowHostedRunsOn $f.FullName $declared)) { $out.Add("$($f.Name): $finding") }
    }
    return @($out)
}
