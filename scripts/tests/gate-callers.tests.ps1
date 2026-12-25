# Inventory entries must have an executable caller, a workflow/hook, or an
# explicit owner command. Deterministic CI self-checks run here against the real repository;
# a unit test which only exercises mocks or fixtures is not a production caller.
. "$PSScriptRoot/_harness.ps1"

$manifest = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'scripts/gates.json') -Raw | ConvertFrom-Json
$callers = @{}
foreach ($file in Get-ChildItem (Join-Path $script:RepoRoot 'scripts') -Recurse -Filter '*.ps1' -File) {
    if ($file.FullName -match '[/\\]tests[/\\]') { continue }
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    Test-Case "$($file.Name) parses for caller discovery" ($errors.Count -eq 0) ($errors | Out-String)
    # Comment tokens are excluded; prose mentioning a removed script is not wiring.
    $callers[$file.FullName] = @($ast.FindAll({ param($n)
        $n -is [Management.Automation.Language.StringConstantExpressionAst] -or
        $n -is [Management.Automation.Language.ExpandableStringExpressionAst]
    }, $true) | ForEach-Object { $_.Value }) -join "`n"
}
# The consumer workflow templates (scripts/onboard/*.yml) are rendered into every consumer's
# workflows, so a call there is a production caller in the consumer's own repository.
$workflowFiles = @(Get-ChildItem (Join-Path $script:RepoRoot '.github/workflows') -Filter '*.yml') +
    @(Get-ChildItem (Join-Path $script:RepoRoot 'scripts/onboard') -Filter '*.yml')
$workflowCalls = @($workflowFiles | ForEach-Object {
    Get-Content -LiteralPath $_.FullName | Where-Object { $_ -match '^\s*(?:run:\s*|pwsh\s+)' }
}) -join "`n"
$hookCommands = @()
foreach ($settings in '.claude/settings.json', '.codex/hooks.json') {
    $path = Join-Path $script:RepoRoot $settings
    if (Test-Path -LiteralPath $path) {
        $config = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
        foreach ($groups in $config.hooks.Values) {
            foreach ($group in $groups) {
                foreach ($hook in $group.hooks) {
                    if ($hook.command) { $hookCommands += $hook.command.Replace('\', '/') }
                }
            }
        }
    }
}

foreach ($gate in $manifest.gates) {
    if (-not $gate.path) {
        $verify = $callers[(Join-Path $script:RepoRoot 'scripts/verify.ps1')]
        Test-Case "$($gate.id) has its inline verify stage" ($verify.Contains($gate.verifyStageTitle)) $gate.verifyStageTitle
        continue
    }
    $path = Join-Path $script:RepoRoot $gate.path
    Test-Case "$($gate.id) script exists" (Test-Path -LiteralPath $path -PathType Leaf) $gate.path
    $name = Split-Path $gate.path -Leaf
    $pattern = '(?<![\w.-])' + [regex]::Escape($name) + '(?![\w.-])'
    $found = $workflowCalls -match $pattern -or ($hookCommands -join "`n") -match $pattern
    foreach ($caller in $callers.Keys) {
        if ($caller -ne $path -and $callers[$caller] -match $pattern) { $found = $true }
    }
    if ($gate.ownerCaller) {
        $ownerPath = Join-Path $script:RepoRoot $gate.ownerCaller
        $ownerText = Get-Content -LiteralPath $ownerPath -Raw
        Test-Case "$($gate.id) owner command is documented" ($ownerText -match $pattern) $gate.ownerCaller
        $found = $ownerText -match $pattern
    }
    if ($gate.ciSelfCheck) {
        # This is the actual CI caller. Do not count merely having a matching test filename.
        $output = & pwsh -NoProfile -File $path 2>&1 | Out-String
        Test-Case "$($gate.id) real-tree CI self-check passes" ($LASTEXITCODE -eq 0) $output
        $found = $true
    }
    Test-Case "$($gate.id) has a live caller" $found "$($gate.path): no executable caller, workflow, hook or documented owner command"
}
Complete-Tests
