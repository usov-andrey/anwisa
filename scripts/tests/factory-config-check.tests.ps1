# Tests for scripts/factory-config-check.ps1 and contracts/factory-config-v2.schema.json
# (AC-1: the consumer configuration format is checked by code, not by prose).
# Every negative case mutates the valid example in memory and expects a specific finding, so a
# validator that silently stopped checking one rule fails here.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\factory-config-check.ps1")

$schemaPath = Join-Path $script:RepoRoot "contracts\factory-config-v2.schema.json"
$fixtures = Join-Path $script:RepoRoot "contracts\fixtures\factory-config"

Write-Case "AC-1: exactly one schema, no consumer vocabulary"
$schemaFiles = @(Get-TrackedFiles -RepoRoot $script:RepoRoot -ScopeRelative "contracts" -Filter "factory-config-v2.schema.json")
Test-Case "exactly one factory-config-v2.schema.json under contracts/" ($schemaFiles.Count -eq 1) "found $($schemaFiles.Count)"
$schemaText = Get-Content -LiteralPath $schemaPath -Raw
$schema = $schemaText | ConvertFrom-Json
Test-Case "schema forbids undeclared top-level keys" ($schema.additionalProperties -eq $false) "additionalProperties=$($schema.additionalProperties)"
$topLevel = @($schema.properties.PSObject.Properties.Name)
foreach ($key in "requiredChecks", "pathRules", "domainLabels", "machineResources", "evidence", "merge", "shiftRules", "baselines", "productSetup", "runnerLabels") {
    Test-Case "schema declares '$key'" ($topLevel -contains $key) "declared: $($topLevel -join ', ')"
}
Test-Case "merge.executor allows only github-auto today" (
    (@($schema.'$defs'.merge.properties.executor.enum) -join ',') -eq 'github-auto'
) "enum: $($schema.'$defs'.merge.properties.executor.enum -join ',')"

Write-Case "AC-1: shipped fixtures"
foreach ($name in "valid-example.json", "minimal.json") {
    $text = Get-Content -LiteralPath (Join-Path $fixtures $name) -Raw
    $r = Test-FactoryConfig -Json $text
    Test-Case "fixture $name is valid" $r.Valid ($r.Errors -join '; ')
}

$validText = Get-Content -LiteralPath (Join-Path $fixtures "valid-example.json") -Raw
function Get-Mutated([scriptblock]$Edit) {
    $o = $validText | ConvertFrom-Json -AsHashtable
    & $Edit $o
    return ($o | ConvertTo-Json -Depth 10)
}
function Test-Rejected([string]$Name, [scriptblock]$Edit, [string]$Expect) {
    $r = Test-FactoryConfig -Json (Get-Mutated $Edit)
    $hit = @($r.Errors | Where-Object { $_ -match $Expect }).Count -gt 0
    Test-Case "rejected: $Name" ((-not $r.Valid) -and $hit) "valid=$($r.Valid) expected /$Expect/ in: $($r.Errors -join ' | ')"
}

Write-Case "AC-1: structural rejections (schema layer)"
Test-Rejected "wrong schemaVersion" { param($o) $o.schemaVersion = 1 } "schema"
Test-Rejected "pin is a branch name" { param($o) $o.pin = "main" } "schema"
Test-Rejected "merge.executor gitolite (not yet an executor)" { param($o) $o.merge.executor = "gitolite" } "schema"
Test-Rejected "unknown top-level key" { param($o) $o.surprise = 1 } "schema"
Test-Rejected "missing merge" { param($o) $o.Remove("merge") } "schema"
Test-Rejected "absolute glob" { param($o) $o.pathRules[0].paths = @("/etc/**") } "schema"
Test-Rejected "parent-directory glob" { param($o) $o.pathRules[0].paths = @("../x/**") } "schema"
Test-Rejected "wipCap zero" { param($o) $o.shiftRules.wipCap = 0 } "schema"
Test-Rejected "unknown shiftRules key" { param($o) $o.shiftRules.mood = 5 } "schema"
Test-Rejected "evidence boundTo unknown" { param($o) $o.evidence[0].boundTo = "vibes" } "schema"
Test-Rejected "unknown appliesTo" { param($o) $o.pathRules[1].appliesTo = @("moon") } "schema"

Test-Rejected "unknown schedule value" { param($o) $o.productChecks[0].schedule = @("hourly") } "schema"
Test-Rejected "empty runnerLabels" { param($o) $o.runnerLabels = @() } "schema"
Test-Rejected "mainCheck is not a workflow file" { param($o) $o.mainCheck = "verify" } "schema"
$withMainCheck = Test-FactoryConfig -Json (Get-Mutated { param($o) $o.mainCheck = "verify-main.yml" })
Test-Case "a config carrying mainCheck is valid" $withMainCheck.Valid ($withMainCheck.Errors -join '; ')

Write-Case "AC-1: cross-field rejections (validator layer)"
Test-Rejected "requiredChecks names a check anwisa does not have" { param($o) $o.requiredChecks += "no-such-check" } "not an anwisa check id"
Test-Rejected "rule names an undeclared check" { param($o) $o.pathRules[0].checks = @("ghost-check") } "neither in requiredChecks"
Test-Rejected "productChecks id shadows an anwisa check" { param($o) $o.productChecks[0].id = "link-check" } "collides with an anwisa check id"
Test-Rejected "duplicate pathRules id" { param($o) $o.pathRules[1].id = $o.pathRules[0].id } "duplicate id"
Test-Rejected "domain label redefines an anwisa label" { param($o) $o.domainLabels[0].name = "status:next" } "redefines an anwisa label"
Test-Rejected "label requires undeclared resource" { param($o) $o.domainLabels[0].requiresResource = "nowhere" } "not a declared machineResources id"
Test-Rejected "evidence requires undeclared label" { param($o) $o.evidence[0].requiredForLabels = @("needs:nothing") } "not a declared domainLabels name"
Test-Rejected "baseline for a check that is not required" { param($o) $o.baselines = @{ "context-size" = ".anwisa/b.json" } } "not in requiredChecks"
Test-Rejected "baseline for a check without a baseline mechanism" { param($o) $o.baselines = @{ "comment-language" = ".anwisa/baselines/c.json" } } "no baseline mechanism"
Test-Rejected "checkClasses key that is not required" { param($o) $o.checkClasses = @{ "no-such" = "code" } } "not in requiredChecks"
Test-Rejected "required check missing from checkClasses (drift)" { param($o) $o.requiredChecks = @("link-check", "context-size"); $o.pathRules = @(); $o.checkClasses = @{ "link-check" = "code" } } "has no class"
Test-Rejected "glob with ** inside a segment" { param($o) $o.pathRules[0].paths = @("docs**x") } "inside a segment"

Write-Case "ownedWorkflows names generated workflows only"
$owned = Test-FactoryConfig -Json (Get-Mutated { param($o) $o.ownedWorkflows = @(".github/workflows/pr-body.yml") })
Test-Case "a config owning pr-body.yml is valid" $owned.Valid ($owned.Errors -join '; ')
Test-Rejected "ownedWorkflows names a workflow the generator does not write" { param($o) $o.ownedWorkflows = @(".github/workflows/verify.yml") } "ownedWorkflows: '\.github/workflows/verify\.yml' is not a generated workflow"
Test-Rejected "ownedWorkflows entry is not a string" { param($o) $o.ownedWorkflows = @(5) } "schema"

Write-Case "AC-4: ciHosts section (schema layer)"
Test-Case "schema declares 'ciHosts'" ($topLevel -contains "ciHosts") "declared: $($topLevel -join ', ')"
Test-Rejected "ciHosts without workflowLanes" { param($o) $o.ciHosts.Remove("workflowLanes") } "schema"
Test-Rejected "host without addressFile" { param($o) $o.ciHosts.hosts[0].Remove("addressFile") } "schema"
Test-Rejected "host with an inline address key" { param($o) $o.ciHosts.hosts[0].address = "203.0.113.5" } "schema"
Test-Rejected "runner without labels" { param($o) $o.ciHosts.runners[0].labels = @() } "schema"
Test-Rejected "absolute addressFile" { param($o) $o.ciHosts.hosts[0].addressFile = "/etc/host.json" } "schema"

Write-Case "AC-4: ciHosts cross-field rejections (validator layer)"
Test-Rejected "runner names an undeclared host" { param($o) $o.ciHosts.runners[0].host = "ghost" } "not a declared hosts id"
Test-Rejected "duplicate runner name" { param($o) $o.ciHosts.runners[1].name = $o.ciHosts.runners[0].name } "duplicate name"
Test-Rejected "duplicate host id" { param($o) $o.ciHosts.hosts += $o.ciHosts.hosts[0] } "duplicate id"
Test-Rejected "lane label no runner carries" { param($o) $o.ciHosts.workflowLanes[0].runsOn = @("nowhere") } "no runner carries label"
Test-Rejected "more heavy runners on a host than its heavyCeiling" { param($o) $o.ciHosts.heavyLabels = @("verify"); $o.ciHosts.hosts[0].heavyCeiling = 0 } "heavyCeiling is 0"
Test-Rejected "duplicate lane workflow" { param($o) $o.ciHosts.workflowLanes[1].workflow = $o.ciHosts.workflowLanes[0].workflow } "duplicate workflow"
$r = Test-FactoryConfig -Json (Get-Mutated { param($o) $o.ciHosts.workflowLanes[0].runsOn = @("VERIFY") })
Test-Case "label comparison ignores case" $r.Valid ($r.Errors -join '; ')

Write-Case "a pipeline repository has VPS runners and no GitHub-hosted runs-on"
Test-Rejected "targetRepo has no runner in ciHosts" { param($o) $o.ciHosts.runners = @($o.ciHosts.runners | ForEach-Object { $_.repo = "example-org/other"; $_ }) } "has no runner in ciHosts.runners"
Test-Rejected "ciHosts.repos names a repository without runners" { param($o) $o.ciHosts.repos = @("example-org/example-product", "example-org/new-repo") } "'example-org/new-repo' has no runner"
Test-Rejected "ciHosts section missing" { param($o) $o.Remove("ciHosts") } "ciHosts: missing"
$fakeHosted = Join-Path ([IO.Path]::GetTempPath()) ("factory-config-hosted-{0}" -f [guid]::NewGuid().ToString('N'))
try {
    $wfh = Join-Path $fakeHosted ".github/workflows"
    New-Item -ItemType Directory -Force -Path $wfh, (Join-Path $fakeHosted ".anwisa") | Out-Null
    Set-Content -LiteralPath (Join-Path $fakeHosted ".anwisa/host-address.json") -Value '{}'
    Set-Content -LiteralPath (Join-Path $wfh "verify.yml") -Value "jobs:`n  a:`n    runs-on: [verify]"
    Set-Content -LiteralPath (Join-Path $wfh "pr-gates.yml") -Value "jobs:`n  a:`n    runs-on: [gates]"
    $r = Test-FactoryConfig -Json $validText -RepoRoot $fakeHosted
    Test-Case "self-hosted workflows are accepted" $r.Valid ($r.Errors -join '; ')
    foreach ($form in @("runs-on: ubuntu-latest", "runs-on: [ubuntu-22.04]", "runs-on: `${{ cond && 'macos-14' || 'verify' }}", "runs-on:`n      - self-hosted`n      - windows-2022")) {
        Set-Content -LiteralPath (Join-Path $wfh "extra.yml") -Value "jobs:`n  a:`n    $form"
        $r = Test-FactoryConfig -Json $validText -RepoRoot $fakeHosted
        Test-Case "GitHub-hosted form is rejected: $($form -replace '\s+', ' ')" ((-not $r.Valid) -and @($r.Errors | Where-Object { $_ -match "extra.yml.*GitHub-hosted runner" }).Count -eq 1) ($r.Errors -join ' | ')
    }
}
finally { Remove-Item -LiteralPath $fakeHosted -Recurse -Force -ErrorAction SilentlyContinue }

Write-Case "AC-4: ciHosts against real files (-RepoRoot)"
$fake = Join-Path ([IO.Path]::GetTempPath()) ("factory-config-root-{0}" -f [guid]::NewGuid().ToString('N'))
try {
    $wf = Join-Path $fake ".github/workflows"
    New-Item -ItemType Directory -Force -Path $wf, (Join-Path $fake ".anwisa") | Out-Null
    Set-Content -LiteralPath (Join-Path $fake ".anwisa/host-address.json") -Value '{}'
    Set-Content -LiteralPath (Join-Path $wf "verify.yml") -Value "jobs:`n  a:`n    runs-on: [verify]"
    Set-Content -LiteralPath (Join-Path $wf "pr-gates.yml") -Value "# runs-on: [nothing]`njobs:`n  a:`n    runs-on: [gates]"
    $r = Test-FactoryConfig -Json $validText -RepoRoot $fake
    Test-Case "declared layout matching the files is valid" $r.Valid ($r.Errors -join '; ')
    Set-Content -LiteralPath (Join-Path $wf "verify.yml") -Value "jobs:`n  a:`n    runs-on: [gates]"
    $r = Test-FactoryConfig -Json $validText -RepoRoot $fake
    Test-Case "file that runs on other labels than declared is rejected" ((-not $r.Valid) -and @($r.Errors | Where-Object { $_ -match "file runs on" }).Count -eq 1) ($r.Errors -join ' | ')
    Set-Content -LiteralPath (Join-Path $wf "verify.yml") -Value "jobs:`n  a:`n    runs-on: [verify]"
    Set-Content -LiteralPath (Join-Path $wf "extra.yml") -Value "jobs:`n  a:`n    runs-on: [verify]"
    $r = Test-FactoryConfig -Json $validText -RepoRoot $fake
    Test-Case "workflow with runs-on that is not declared is rejected" ((-not $r.Valid) -and @($r.Errors | Where-Object { $_ -match "extra.yml.*not declared" }).Count -eq 1) ($r.Errors -join ' | ')
    Set-Content -LiteralPath (Join-Path $wf "extra.yml") -Value "jobs:`n  a:`n    runs-on: self-hosted"
    $r = Test-FactoryConfig -Json $validText -RepoRoot $fake
    Test-Case "scalar runs-on in an undeclared workflow is rejected" ((-not $r.Valid) -and @($r.Errors | Where-Object { $_ -match "extra.yml.*unsupported runs-on" }).Count -eq 1) ($r.Errors -join ' | ')
    Set-Content -LiteralPath (Join-Path $wf "extra.yml") -Value "jobs:`n  a:`n    runs-on:`n      - verify"
    $r = Test-FactoryConfig -Json $validText -RepoRoot $fake
    Test-Case "block-list runs-on in an undeclared workflow is rejected" ((-not $r.Valid) -and @($r.Errors | Where-Object { $_ -match "extra.yml.*unsupported runs-on" }).Count -eq 1) ($r.Errors -join ' | ')
    $exprText = Get-Mutated { param($o) $o.ciHosts.workflowLanes[0].expression = $true }
    Set-Content -LiteralPath (Join-Path $wf "verify.yml") -Value "jobs:`n  a:`n    runs-on: `${{ cond && 'verify' || 'x' }}"
    $r = Test-FactoryConfig -Json $exprText -RepoRoot $fake
    Test-Case "expression lane mentioning its labels is accepted" (@($r.Errors | Where-Object { $_ -match "verify.yml" }).Count -eq 0) ($r.Errors -join ' | ')
    Set-Content -LiteralPath (Join-Path $wf "verify.yml") -Value "jobs:`n  a:`n    runs-on: `${{ cond && 'other' || 'x' }}"
    $r = Test-FactoryConfig -Json $exprText -RepoRoot $fake
    Test-Case "expression lane missing a declared label is rejected" (@($r.Errors | Where-Object { $_ -match "does not mention label" }).Count -eq 1) ($r.Errors -join ' | ')
    Set-Content -LiteralPath (Join-Path $wf "verify.yml") -Value "jobs:`n  a:`n    runs-on: [verify]"
    $r = Test-FactoryConfig -Json $exprText -RepoRoot $fake
    Test-Case "expression lane whose file has no expression is rejected" (@($r.Errors | Where-Object { $_ -match "no runs-on expression" }).Count -eq 1) ($r.Errors -join ' | ')
    Remove-Item -LiteralPath (Join-Path $wf "extra.yml") -Force
    Remove-Item -LiteralPath (Join-Path $fake ".anwisa/host-address.json") -Force
    $r = Test-FactoryConfig -Json $validText -RepoRoot $fake
    Test-Case "missing addressFile is rejected" ((-not $r.Valid) -and @($r.Errors | Where-Object { $_ -match "addressFile" }).Count -eq 1) ($r.Errors -join ' | ')
}
finally { Remove-Item -LiteralPath $fake -Recurse -Force -ErrorAction SilentlyContinue }

Write-Case "privateRunners, a manifest whose runner inventory is not in the repository"
$privateText = Get-Mutated { param($o) $o.Remove("ciHosts"); $o.privateRunners = [ordered]@{ opsRepo = "example-org/ops"; labels = @("gates", "verify") } }
$r = Test-FactoryConfig -Json $privateText
Test-Case "privateRunners instead of ciHosts is valid" $r.Valid ($r.Errors -join '; ')
$privateText = Get-Mutated { param($o) $o.Remove("ciHosts"); $o.privateRunners = [ordered]@{ labels = @("gates", "verify") } }
Test-Rejected "privateRunners together with ciHosts" { param($o) $o.privateRunners = [ordered]@{ opsRepo = "example-org/ops"; labels = @("gates") } } "keep the inventory in one place"
Test-Rejected "privateRunners whose opsRepo is the repository itself" { param($o) $o.Remove("ciHosts"); $o.privateRunners = [ordered]@{ opsRepo = $o.targetRepo; labels = @("gates") } } "is the repository itself"
Test-Rejected "privateRunners with a GitHub-hosted label" { param($o) $o.Remove("ciHosts"); $o.privateRunners = [ordered]@{ opsRepo = "example-org/ops"; labels = @("ubuntu-latest") } } "is a GitHub-hosted label"
Test-Rejected "privateRunners without labels" { param($o) $o.Remove("ciHosts"); $o.privateRunners = [ordered]@{ opsRepo = "example-org/ops"; labels = @() } } "schema"
$fakePrivate = Join-Path ([IO.Path]::GetTempPath()) ("factory-config-private-{0}" -f [guid]::NewGuid().ToString('N'))
try {
    $wfp = Join-Path $fakePrivate ".github/workflows"
    New-Item -ItemType Directory -Force -Path $wfp | Out-Null
    Set-Content -LiteralPath (Join-Path $wfp "verify.yml") -Value "jobs:`n  a:`n    runs-on: [verify]"
    Set-Content -LiteralPath (Join-Path $wfp "pr-gates.yml") -Value "jobs:`n  a:`n    runs-on: [self-hosted, linux]"
    $r = Test-FactoryConfig -Json $privateText -RepoRoot $fakePrivate
    Test-Case "workflows on declared labels or self-hosted are accepted (no address file needed)" $r.Valid ($r.Errors -join '; ')
    foreach ($form in @("runs-on: [probe]", "runs-on: ubuntu-latest")) {
        Set-Content -LiteralPath (Join-Path $wfp "extra.yml") -Value "jobs:`n  a:`n    $form"
        $r = Test-FactoryConfig -Json $privateText -RepoRoot $fakePrivate
        Test-Case "workflow outside the declared labels is rejected: $form" ((-not $r.Valid) -and @($r.Errors | Where-Object { $_ -match "privateRunners: '.github/workflows/extra.yml' may run on a GitHub-hosted runner" }).Count -eq 1) ($r.Errors -join ' | ')
    }
}
finally { Remove-Item -LiteralPath $fakePrivate -Recurse -Force -ErrorAction SilentlyContinue }

Write-Case "anwisa's own .anwisa/factory.json keeps no ops data"
$ownPath = Join-Path $script:RepoRoot ".anwisa/factory.json"
Test-Case "anwisa's own config exists" (Test-Path -LiteralPath $ownPath) $ownPath
$r = Test-FactoryConfig -Json (Get-Content -LiteralPath $ownPath -Raw) -RepoRoot $script:RepoRoot
Test-Case "anwisa's own config is valid against its real workflows" $r.Valid ($r.Errors -join '; ')
$own = Get-Content -LiteralPath $ownPath -Raw | ConvertFrom-Json
Test-Case "anwisa's own config has no ciHosts section (ADR-014: the inventory is private)" (-not $own.PSObject.Properties['ciHosts']) "ciHosts is back in $ownPath"
Test-Case "anwisa's own runner config lists only labels" (($own.privateRunners.PSObject.Properties.Name -join ",") -eq "labels") $ownPath

Write-Case "host addresses stay out of the tree (ADR-014: hosts are named only by SSH alias)"
foreach ($rel in "scripts/ci-host.json", "scripts/ci-host-2.json") {
    Test-Case "address file '$rel' is not in the tree (addresses live in each device's SSH configuration)" (-not (Test-Path -LiteralPath (Join-Path $script:RepoRoot $rel))) "$rel exists"
}
# The publish scan (scripts/publish-scan.ps1, run over every tracked file on each PR) is the check
# that fails when a tree file carries an IPv4 address. It is only as strict as its allowed
# networks: a private range added back there would let a host address reached over a VPN or a
# provider's private network into the tree unnoticed. Pinned here: loopback and the three
# documentation ranges only, and every ipv4 exception names one literal in the scanner's own tests.
$publishScan = Get-Content -LiteralPath (Join-Path $script:RepoRoot "scripts/publish-scan.json") -Raw | ConvertFrom-Json
$expectedNetworks = @("127.0.0.0/8", "192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24")
$actualNetworks = @($publishScan.allowedNetworks | Sort-Object)
Test-Case "publish scan allows only loopback and the documentation ranges" (($actualNetworks -join ',') -eq (($expectedNetworks | Sort-Object) -join ',')) "allowedNetworks: $($actualNetworks -join ', ')"
$ipv4Exceptions = @($publishScan.markerExceptions | Where-Object { $_.pattern -eq 'ipv4' })
$looseIpv4 = @($ipv4Exceptions | Where-Object { [string]::IsNullOrWhiteSpace($_.value) -or $_.path -ne 'scripts/tests/publish-scan.tests.ps1' })
Test-Case "every ipv4 exception is value-scoped to the scanner's own test file" ($ipv4Exceptions.Count -gt 0 -and $looseIpv4.Count -eq 0) "loose: $(($looseIpv4 | ForEach-Object { "$($_.path)=$($_.value)" }) -join ', ')"
$scannedIpv4 = @($ipv4Exceptions | ForEach-Object { $_.value })
$outsideTestNets = @($scannedIpv4 | Where-Object { $_ -notmatch '^198\.1[89]\.' -and $_ -notmatch '^10\.' -and $_ -notmatch '^192\.168\.' })
Test-Case "ipv4 exceptions are benchmarking or private-network fixtures only, never a routable host" ($outsideTestNets.Count -eq 0) "unexpected: $($outsideTestNets -join ', ')"

Write-Case "shipping boundary for repository input values"
Test-Case "factory repository settings describe only the supplier" ($own.targetRepo -eq $own.anwisaRepo -and -not $own.PSObject.Properties['archiveRepo']) $ownPath
$listPath = Join-Path $script:RepoRoot 'scripts/anwisa/mac/reviewer-repositories.json'
Test-Case "template has no bundled repository list" (-not (Test-Path -LiteralPath $listPath)) $listPath
$shippedCanons = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'scripts') -File -Filter 'repo-protection-canon*.json')
Test-Case "scripts ship exactly the public canon" (($shippedCanons.Name -join ',') -eq 'repo-protection-canon.json') ($shippedCanons.Name -join ',')

Write-Case "AC-4: requiredChecks of the own file equal the pr-gates-job tier of gates.json"
$gatesDoc = Get-Content -LiteralPath (Join-Path $script:RepoRoot "scripts/gates.json") -Raw | ConvertFrom-Json
$tierIds = @($gatesDoc.gates | Where-Object { $_.tiers -contains 'pr-gates-job' } | ForEach-Object { $_.id } | Sort-Object)
$ownIds = @($own.requiredChecks | Sort-Object)
Test-Case "requiredChecks == gates.json ids with tier pr-gates-job (no hand-copied drift)" (($tierIds -join ',') -eq ($ownIds -join ',')) ("only in gates.json: " + (@($tierIds | Where-Object { $ownIds -notcontains $_ }) -join ',') + "; only in factory.json: " + (@($ownIds | Where-Object { $tierIds -notcontains $_ }) -join ','))

Write-Case "AC-1: warnings and CLI"
$r = Test-FactoryConfig -Json (Get-Mutated { param($o) $o.requiredChecks = @(); $o.pathRules = @(); $o.baselines = @{} })
Test-Case "empty requiredChecks is a warning, not an error" ($r.Valid -and @($r.Warnings).Count -ge 1) "valid=$($r.Valid) warnings=$($r.Warnings -join '|')"
$r = Test-FactoryConfig -Json (Get-Mutated { param($o) $o.requiredChecks += "context-size" })
Test-Case "required check in no rule is a warning" ($r.Valid -and @($r.Warnings | Where-Object { $_ -match "context-size" }).Count -eq 1) "warnings=$($r.Warnings -join '|')"

$pwsh = (Get-Process -Id $PID).Path
$cli = Join-Path $script:RepoRoot "scripts\factory-config-check.ps1"
& $pwsh -NoProfile -File $cli -ConfigPath (Join-Path $fixtures "valid-example.json") | Out-Null
Test-Case "CLI exits 0 on a valid file" ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
$bad = Join-Path ([IO.Path]::GetTempPath()) ("factory-config-bad-{0}.json" -f [guid]::NewGuid().ToString('N'))
try {
    Set-Content -LiteralPath $bad -Value '{"schemaVersion": 2}'
    & $pwsh -NoProfile -File $cli -ConfigPath $bad | Out-Null
    Test-Case "CLI exits 1 on an invalid file" ($LASTEXITCODE -eq 1) "exit=$LASTEXITCODE"
}
finally { Remove-Item -LiteralPath $bad -Force -ErrorAction SilentlyContinue }
& $pwsh -NoProfile -File $cli -ConfigPath (Join-Path $fixtures "missing.json") | Out-Null
Test-Case "CLI exits 2 on a missing file" ($LASTEXITCODE -eq 2) "exit=$LASTEXITCODE"

Complete-Tests
