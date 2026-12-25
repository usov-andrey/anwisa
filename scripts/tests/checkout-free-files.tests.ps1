# scripts/checkout-free-files.py: a consumer whose PR gates run without a checkout downloads
# the pinned files scripts/onboard/checkout-free-files.json lists for each gate. A gate script
# that starts reading another file breaks such a consumer at the next pin with a missing file,
# far from the change that caused it. The check names the file instead.
#
# Fixtures copy the real scripts into a scratch root and change one thing each: a new file
# read through PowerShell or Python (each path form the check follows), a list from before a
# gate read a file, a list without the file its job template runs, a sparse checkout that no
# longer matches its list, a generated gate with neither a list nor a reason, an unknown gate
# id and a listed file that is gone.

. "$PSScriptRoot\_harness.ps1"

$script:Python = (Get-Command python3 -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$script:Check = Join-Path $script:RepoRoot 'scripts/checkout-free-files.py'
$script:Scratch = Join-Path $script:LockRoot 'checkout-free-files'
$script:ListPath = 'scripts/onboard/checkout-free-files.json'

function Invoke-ListCheck([string]$Root) {
    $out = & $script:Python -IB $script:Check $Root 2>&1
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Output = ($out -join "`n") }
}

function New-ScriptsCopy([string]$Name) {
    $root = Join-Path $script:Scratch $Name
    $scripts = Join-Path $root 'scripts'
    New-Item -ItemType Directory -Force -Path $scripts | Out-Null
    Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'scripts') -File | Where-Object { $_.Extension -in '.ps1', '.py' } |
        ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $scripts }
    foreach ($dir in 'lib', 'migrations', 'onboard') {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot "scripts/$dir") -Destination $scripts -Recurse
    }
    return $root
}

function Edit-File([string]$Root, [string]$Relative, [scriptblock]$Change) {
    $path = Join-Path $Root $Relative
    [IO.File]::WriteAllText($path, (& $Change ([IO.File]::ReadAllText($path))), [Text.UTF8Encoding]::new($false))
}

function Edit-List([string]$Root, [scriptblock]$Change) {
    $path = Join-Path $Root $script:ListPath
    $list = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
    & $Change $list.gates $list
    [IO.File]::WriteAllText($path, ($list | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
}

Write-Case 'the shipped lists hold every file their gate scripts read'
$real = Invoke-ListCheck $script:RepoRoot
Test-Case 'exit 0 on this tree' ($real.Exit -eq 0) $real.Output
Test-Case 'reports the gates and files it followed' ($real.Output -match 'ok: checkout-free-files: 5 gate\(s\), \d+ file\(s\)') $real.Output
$copy = Invoke-ListCheck (New-ScriptsCopy 'baseline')
Test-Case 'exit 0 on the unchanged scratch copy the cases below start from' ($copy.Exit -eq 0) $copy.Output

Write-Case 'a PowerShell gate script that dot-sources a new library file'
$root = New-ScriptsCopy 'ps-new-read'
[IO.File]::WriteAllText((Join-Path $root 'scripts/lib/runner-names.ps1'), "function Get-RunnerName { 'gates' }`n")
Edit-File $root 'scripts/lib/hosted-runners.ps1' { param($t) ". (Join-Path `$PSScriptRoot 'runner-names.ps1')`n" + $t }
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
Test-Case 'names the gate, the reader, the unlisted file and the list' ($r.Output -match [regex]::Escape(
        "checkout-free-files: hosted-runner-check: scripts/lib/hosted-runners.ps1 reads scripts/lib/runner-names.ps1, which $script:ListPath does not list for this gate")) $r.Output
Test-Case 'names no other gate: no other list reaches that library' (@($r.Output -split "`n" | Where-Object { $_ -match 'runner-names' }).Count -eq 1) $r.Output

Write-Case 'a Python gate script that imports a new module of its bundled package'
$root = New-ScriptsCopy 'py-new-module'
[IO.File]::WriteAllText((Join-Path $root 'scripts/lib/workflow_yaml/anchors.py'), "def resolve(node):`n    return node`n")
Edit-File $root 'scripts/ci-history-check.py' { param($t) $t -replace '(?m)^(from workflow_yaml import [^\n]*)$', "`$1`nfrom workflow_yaml.anchors import resolve" }
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
Test-Case 'names the importing script and the new module' ($r.Output -match [regex]::Escape(
        'hosted-runner-check: scripts/ci-history-check.py reads scripts/lib/workflow_yaml/anchors.py')) $r.Output

Write-Case 'a Python gate script that opens a new file next to itself'
$root = New-ScriptsCopy 'py-new-data'
[IO.File]::WriteAllText((Join-Path $root 'scripts/language-exemptions.json'), "[]`n")
Edit-File $root 'scripts/consumer-language.py' { param($t) $t -replace '(?m)^(import sys)$', "`$1`nEXEMPTIONS = Path(__file__).resolve().parent / 'language-exemptions.json'" }
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
Test-Case 'names the script and the data file' ($r.Output -match [regex]::Escape(
        'hosted-runner-check: scripts/consumer-language.py reads scripts/language-exemptions.json')) $r.Output

Write-Case 'PowerShell paths through Join-Path parameters, a bare child path and ${PSScriptRoot}'
$root = New-ScriptsCopy 'ps-path-forms'
foreach ($name in 'runner-a', 'runner-b', 'runner-c') {
    [IO.File]::WriteAllText((Join-Path $root "scripts/lib/$name.ps1"), "function Get-$($name -replace '-', '') { 'gates' }`n")
}
Edit-File $root 'scripts/hosted-runner-check.ps1' { param($t)
    $anchor = '. "$PSScriptRoot/lib/hosted-runners.ps1"'
    $t.Replace($anchor, (@($anchor,
                '. (Join-Path -Path $PSScriptRoot -ChildPath ''lib/runner-a.ps1'')',
                '. (Join-Path $PSScriptRoot lib/runner-b.ps1)',
                '. "${PSScriptRoot}/lib/runner-c.ps1"') -join "`n"))
}
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
foreach ($name in 'runner-a', 'runner-b', 'runner-c') {
    Test-Case "names scripts/lib/$name.ps1" ($r.Output -match [regex]::Escape(
            "hosted-runner-check: scripts/hosted-runner-check.ps1 reads scripts/lib/$name.ps1, which $script:ListPath does not list for this gate")) $r.Output
}

Write-Case 'Python paths joined from literal segments and built from __file__ parents'
$root = New-ScriptsCopy 'py-path-forms'
foreach ($name in 'language-rules', 'language-notes', 'language-top') {
    [IO.File]::WriteAllText((Join-Path $root "scripts/lib/$name.json"), "[]`n")
}
Edit-File $root 'scripts/consumer-language.py' { param($t)
    $t -replace '(?m)^(import sys)$', ("`$1`n" +
        "HERE = Path(__file__).resolve().parent`n" +
        "RULES = HERE / 'lib' / 'language-rules.json'`n" +
        "NOTES = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'lib', 'language-notes.json')`n" +
        "TOP = Path(__file__).resolve().parents[1] / 'scripts' / 'lib' / 'language-top.json'")
}
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
foreach ($name in 'language-rules', 'language-notes', 'language-top') {
    Test-Case "names scripts/lib/$name.json" ($r.Output -match [regex]::Escape(
            "hosted-runner-check: scripts/consumer-language.py reads scripts/lib/$name.json")) $r.Output
}

Write-Case 'a list without the file its generated job template runs'
$root = New-ScriptsCopy 'template-call'
Edit-List $root { param($gates) $gates['linked-issue'] = @($gates['linked-issue'] | Where-Object { $_ -ne 'publish-ci-status.ps1' }) }
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
Test-Case 'names the template and the status script it runs' ($r.Output -match [regex]::Escape(
        "linked-issue: scripts/onboard/pr-gate-job.yml runs scripts/publish-ci-status.ps1, which $script:ListPath does not list for this gate")) $r.Output

Write-Case 'every generated gate has a list or a reason it is not checkout-free'
$root = New-ScriptsCopy 'unlisted-gate'
Edit-List $root { param($gates, $list)
    $list.notCheckoutFree.Remove('verify-evidence')
    $list.notCheckoutFree['pr-overlaps'] = 'A misspelt gate id.'
}
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
Test-Case 'names the generated gate with neither' ($r.Output -match [regex]::Escape(
        "verify-evidence: scripts/onboard.ps1 generates this gate, but $script:ListPath has neither a list nor a notCheckoutFree reason for it")) $r.Output
Test-Case 'names a reason for a gate the generator does not have' ($r.Output -match [regex]::Escape(
        'pr-overlaps: notCheckoutFree names a gate scripts/onboard.ps1 does not generate')) $r.Output

Write-Case 'a consumer list from before the tree gate ran the language check'
$root = New-ScriptsCopy 'old-list'
Edit-List $root { param($gates) $gates['hosted-runner-check'] = @($gates['hosted-runner-check'] | Where-Object { $_ -ne 'consumer-language.py' }) }
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
Test-Case 'names the gate script and the language checker it runs' ($r.Output -match [regex]::Escape(
        'hosted-runner-check: scripts/hosted-runner-check.ps1 reads scripts/consumer-language.py')) $r.Output

Write-Case 'the generated pr-body.yml checks out exactly the pr-body list'
$root = New-ScriptsCopy 'sparse'
Edit-File $root 'scripts/onboard/pr-body.yml' { param($t) $t -replace '(?m)^ +/scripts/lib/git-output\.ps1\n', '' }
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
Test-Case 'names the file only the list holds' ($r.Output -match [regex]::Escape(
        "pr-body: scripts/onboard/pr-body.yml and $script:ListPath differ: scripts/lib/git-output.ps1 is only in the pr-body list")) $r.Output

Write-Case 'every list belongs to a generated gate, names its script and only existing files'
$root = New-ScriptsCopy 'entries'
Edit-List $root { param($gates)
    $gates['linked-issues'] = @('linked-issue-check.ps1')
    $gates['new-tests-check'] = @($gates['new-tests-check'] | Where-Object { $_ -ne 'new-tests-check.ps1' })
    $gates['environment-contract'] = @($gates['environment-contract']) + 'lib/retired.ps1'
}
$r = Invoke-ListCheck $root
Test-Case 'exit 1' ($r.Exit -eq 1) $r.Output
Test-Case 'names the unknown gate id' ($r.Output -match 'linked-issues: not a gate scripts/onboard\.ps1 generates') $r.Output
Test-Case 'names the gate script the list omits' ($r.Output -match [regex]::Escape(
        'new-tests-check: the list does not name scripts/new-tests-check.ps1, which scripts/onboard.ps1 runs for it')) $r.Output
Test-Case 'names the listed file that is gone' ($r.Output -match [regex]::Escape('environment-contract: listed scripts/lib/retired.ps1 does not exist')) $r.Output

Complete-Tests
