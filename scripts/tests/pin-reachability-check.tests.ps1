# Regression: scripts/pin-reachability-check.ps1 must catch a
# historical-commit pin in scripts/tests/**/*.ps1 or *.py that -Ref (main, in real use) cannot reach -
# the exact class of defect once found in the tree (scripts/tests/pre-push-stale-main.tests.ps1
# pinning a PR's branch head BEFORE its squash-merge, which survived only because the branch that
# produced it was not deleted).
#
# Fixtures build small, real, throwaway git repos under the per-PID lock root (same reasoning as
# every other *.tests.ps1 here that needs real git objects: link-check.tests.ps1's plain-file
# fixtures are not enough - the thing under test is COMMIT reachability, not file existence).
# -Ref is pointed at a local branch name (`main`) in every case, so no remote/origin is needed
# at all - the script's own -Ref default of `origin/main` is exercised for real by verify.ps1's
# wiring, not re-tested here.

. "$PSScriptRoot\_harness.ps1"

$pinCheckScript = Join-Path $script:RepoRoot "scripts\pin-reachability-check.ps1"
$script:FixtureRoot = Join-Path $script:LockRoot "pin-reachability-check-scratch"

function Invoke-GitQuiet([string]$workDir, [string[]]$gitArgs) {
    Push-Location $workDir
    try {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { & git @gitArgs *> $null } finally { $ErrorActionPreference = $prevEap }
        if ($LASTEXITCODE -ne 0) {
            throw "git $($gitArgs -join ' ') failed with exit $LASTEXITCODE in $workDir"
        }
    }
    finally { Pop-Location }
}

function New-GitFixtureRepo([string]$name) {
    $root = Join-Path $script:FixtureRoot $name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    Invoke-GitQuiet $root @('init', '-q', '-b', 'main')
    Invoke-GitQuiet $root @('config', 'user.email', 'pin-check-test@example.invalid')
    Invoke-GitQuiet $root @('config', 'user.name', 'pin check test')
    return $root
}

function Add-FixtureCommit([string]$root, [string]$relPath, [string]$content, [string]$message) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
    Invoke-GitQuiet $root @('add', $relPath)
    Invoke-GitQuiet $root @('commit', '-q', '-m', $message)
    return (& git -C $root rev-parse HEAD).Trim()
}

function Write-ScopeFile([string]$root, [string]$relPath, [string]$content) {
    $full = Join-Path $root $relPath
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) | Out-Null
    [System.IO.File]::WriteAllText($full, $content, [System.Text.UTF8Encoding]::new($false))
    # pin-reachability-check.ps1 now scans the git INDEX
    # (Get-TrackedFiles), not the raw working tree - every fixture file every existing case here
    # relies on being scanned must actually be staged, not merely written to disk.
    Invoke-GitQuiet $root @('add', '--', $relPath)
}

# Runs the real script as a child process (own process, file-redirected streams) - same reason
# as scripts/tests/link-check.tests.ps1's own Invoke-LinkCheck: $ErrorActionPreference = "Stop"
# in THIS process would turn a merged native stderr line (git writing to stderr on a clean
# non-error path is common) into a terminating error instead of captured output.
function Invoke-PinCheck([string]$repoRoot, [string]$ref, [string]$scope) {
    $outFile = Get-OutPath ("pin-check-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $cmd = "& '$pinCheckScript' -RepoRoot '$repoRoot' -Ref '$ref' -Scope '$scope'"
    $p = Start-Child $cmd $outFile
    $p.WaitForExit()
    $text = if (Test-Path $outFile) { Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 } else { "" }
    Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $text }
}

Initialize-TestLockRoot

# --- basic: a pin that IS an ancestor of -Ref passes ----------------------------------------

Write-Case "a pin naming a commit that IS an ancestor of -Ref passes"
$r1 = New-GitFixtureRepo "reachable"
$c1 = Add-FixtureCommit $r1 "README.md" "hello`n" "init"
Add-FixtureCommit $r1 "b.txt" "b`n" "second" | Out-Null
Write-ScopeFile $r1 "scripts/tests/example.tests.ps1" "# pin: $c1`n"
$res1 = Invoke-PinCheck $r1 "main" "scripts/tests"
Test-Case "exit 0 - the pin is reachable from main" ($res1.ExitCode -eq 0) $res1.Output
Test-Case "reports exactly 1 pin found" ($res1.Output -match 'Pins found: 1(?!\d)') $res1.Output
Test-Case "reports ok" ($res1.Output -match 'ok: every pin is reachable') $res1.Output

# --- the recorded shape: pre-squash branch head survives only via an undeleted branch -------
#
# Reproduces the real defect's own mechanics, not just its symptom: a feature branch is
# squash-merged into main, producing a NEW commit object on main (the squash commit) distinct
# from the feature branch's own last commit (the pre-squash head) - exactly the recorded shape
# (main's squash commit `8d3077a` vs. the pre-squash branch head `a9d3980`, two different SHAs
# for what looks like "the same change"). The feature branch is deliberately left undeleted
# (same as `fix/issue-131-pre-push-stale-main` in the real repo), so the pre-squash head object
# still exists in the repository - `git cat-file -e` would find it - but `git merge-base
# --is-ancestor` against `main` correctly says no. This is what distinguishes this case from
# "object does not exist at all" below, and is exactly the distinction
# scripts/pin-reachability-check.ps1's two different failure reasons are for.

Write-Case "the recorded scenario: a pin to a pre-squash branch head (not an ancestor of main) is caught red"
$r2 = New-GitFixtureRepo "presquash-head"
Add-FixtureCommit $r2 "README.md" "hello`n" "init" | Out-Null
Invoke-GitQuiet $r2 @('checkout', '-q', '-b', 'feature')
$preSquashHead = Add-FixtureCommit $r2 "feature.txt" "wip`n" "feature: wip"
Invoke-GitQuiet $r2 @('checkout', '-q', 'main')
Invoke-GitQuiet $r2 @('merge', '-q', '--squash', 'feature')
Invoke-GitQuiet $r2 @('commit', '-q', '-m', 'feature: squashed')
$squashCommit = (& git -C $r2 rev-parse HEAD).Trim()

Test-Case "fixture sanity: squash commit and pre-squash head are different objects" `
    ($squashCommit -ne $preSquashHead) "squash=$squashCommit preSquashHead=$preSquashHead"
& git -C $r2 merge-base --is-ancestor $preSquashHead main 2>$null
$preSquashIsAncestor = ($LASTEXITCODE -eq 0)
Test-Case "fixture sanity: pre-squash head is genuinely NOT an ancestor of main (the exact defect shape)" `
    (-not $preSquashIsAncestor) "preSquashHead=$preSquashHead isAncestor=$preSquashIsAncestor"

Write-ScopeFile $r2 "scripts/tests/example.tests.ps1" "# pin: $preSquashHead`n"
$res2 = Invoke-PinCheck $r2 "main" "scripts/tests"
Test-Case "RED before the fix: exit 1 - pin points at the pre-squash head, unreachable from main" `
    ($res2.ExitCode -eq 1) $res2.Output
Test-Case "names the unreachable pin and the ancestry reason (not an ancestor), not the missing-object reason" `
    ($res2.Output -match [regex]::Escape($preSquashHead) -and $res2.Output -match 'not an ancestor of main' -and $res2.Output -notmatch 'object not found') `
    $res2.Output

# GREEN after the fix: replace the pin with the commit that actually landed on main (the
# "commit-ancestor of main" option) - same file, same scope, only the pinned SHA changes.
# This is the AC-4 red-then-green proof, permanent and automated rather than a one-off manual
# run: the check is shown catching today's exact defect shape, and clean once it is fixed.
Write-ScopeFile $r2 "scripts/tests/example.tests.ps1" "# pin: $squashCommit`n"
$res2fixed = Invoke-PinCheck $r2 "main" "scripts/tests"
Test-Case "GREEN after the fix: exit 0 once the pin names the commit that actually landed on main" `
    ($res2fixed.ExitCode -eq 0) $res2fixed.Output

# --- a pin naming an object that does not exist at all gets a DISTINCT reason ----------------

Write-Case "a pin naming an object that does not exist at all is caught, with a distinct reason"
$r3 = New-GitFixtureRepo "nonexistent-object"
Add-FixtureCommit $r3 "README.md" "hello`n" "init" | Out-Null
$fakeSha = ("1" * 36) + "abcd"
Test-Case "fixture sanity: fabricated SHA is exactly 40 hex chars (the regex's own match width)" `
    ($fakeSha.Length -eq 40) "fakeSha=$fakeSha length=$($fakeSha.Length)"
Write-ScopeFile $r3 "scripts/tests/example.tests.ps1" "# pin: $fakeSha`n"
$res3 = Invoke-PinCheck $r3 "main" "scripts/tests"
Test-Case "exit 1 - fabricated SHA is not a real object" ($res3.ExitCode -eq 1) $res3.Output
Test-Case "names the distinct reason (object not found), not the ancestry reason" `
    ($res3.Output -match [regex]::Escape($fakeSha) -and $res3.Output -match 'object not found') $res3.Output

# --- git's null-OID sentinel is never treated as a pin ----------------------------------------

Write-Case "git's null-OID sentinel (all zeros) is never treated as a pin"
$r4 = New-GitFixtureRepo "null-oid"
Add-FixtureCommit $r4 "README.md" "hello`n" "init" | Out-Null
Write-ScopeFile $r4 "scripts/tests/example.tests.ps1" "# ref deletion sentinel: 0000000000000000000000000000000000000000`n"
$res4 = Invoke-PinCheck $r4 "main" "scripts/tests"
Test-Case "exit 0 - the null OID is not a pin" ($res4.ExitCode -eq 0) $res4.Output
Test-Case "reports 0 pins found (null OID excluded outright)" ($res4.Output -match 'Pins found: 0(?!\d)') $res4.Output

# --- transient test fixtures are not stable scan inputs ---------------------------------------

Write-Case "a transient test fixture that vanishes during a sibling test run is excluded from the pin scan"
$rTransient = New-GitFixtureRepo "transient-fixture"
$reachableTransient = Add-FixtureCommit $rTransient "README.md" "hello`n" "init"
$unreachableTransient = ("2" * 36) + "abcd"
$transientFixtureName = New-TransientFixtureName "race.tests.ps1"
Write-ScopeFile $rTransient "scripts/tests/real.tests.ps1" "# pin: $reachableTransient`n"
Write-ScopeFile $rTransient "scripts/tests/$transientFixtureName" "# pin: $unreachableTransient`n"
$resTransient = Invoke-PinCheck $rTransient "main" "scripts/tests"
Test-Case "exit 0 - transient fixture content cannot create a false unreachable pin" ($resTransient.ExitCode -eq 0) $resTransient.Output
Test-Case "reports only the stable file's pin" ($resTransient.Output -match 'Pins found: 1(?!\d)') $resTransient.Output

# --- a good pin in one file does not hide a bad pin in another --------------------------------

Write-Case "a good pin in one file does not hide a bad pin in another"
$r5 = New-GitFixtureRepo "mixed"
$good = Add-FixtureCommit $r5 "README.md" "hello`n" "init"
Invoke-GitQuiet $r5 @('checkout', '-q', '-b', 'side')
$bad = Add-FixtureCommit $r5 "side.txt" "side`n" "side: unmerged"
Invoke-GitQuiet $r5 @('checkout', '-q', 'main')
Write-ScopeFile $r5 "scripts/tests/a.tests.ps1" "# good pin: $good`n"
Write-ScopeFile $r5 "scripts/tests/b.tests.ps1" "# bad pin: $bad`n"
$res5 = Invoke-PinCheck $r5 "main" "scripts/tests"
Test-Case "exit 1 - the one bad pin fails the gate" ($res5.ExitCode -eq 1) $res5.Output
Test-Case "reports exactly 1 unreachable pin, not 2" ($res5.Output -match 'UNREACHABLE PINS: 1(?!\d)') $res5.Output
Test-Case "names the bad file's pin" ($res5.Output -match 'b\.tests\.ps1.*' + [regex]::Escape($bad)) $res5.Output

# --- a Python template fixture is scanned too ------------------------------------------------
#
# The template fixtures under scripts/tests/fixtures/ are Python. A release SHA pinned there rots
# the same way a PowerShell pin does, and a repository that starts from one fresh commit holds
# none of today's history, so a scan of *.ps1 alone would pass while the fixture fails.

Write-Case "an unreachable pin in a Python fixture is caught red"
$rPy = New-GitFixtureRepo "python-fixture"
$goodPy = Add-FixtureCommit $rPy "README.md" "hello`n" "init"
Invoke-GitQuiet $rPy @('checkout', '-q', '-b', 'side')
$badPy = Add-FixtureCommit $rPy "side.txt" "side`n" "side: unmerged"
Invoke-GitQuiet $rPy @('checkout', '-q', 'main')
Write-ScopeFile $rPy "scripts/tests/a.tests.ps1" "# good pin: $goodPy`n"
Write-ScopeFile $rPy "scripts/tests/fixtures/template/test_release.py" "RELEASE = '$badPy'`n"
$resPy = Invoke-PinCheck $rPy "main" "scripts/tests"
Test-Case "exit 1 - the Python fixture's unreachable pin fails the gate" ($resPy.ExitCode -eq 1) $resPy.Output
Test-Case "reports both files' pins" ($resPy.Output -match 'Pins found: 2 \(in 2 file') $resPy.Output
Test-Case "names the Python file, its line and the pin" `
    ($resPy.Output -match ('scripts/tests/fixtures/template/test_release\.py:1\s+' + [regex]::Escape($badPy))) $resPy.Output

Write-Case "a Python fixture alone is a scan, not an empty scan"
$rPyOnly = New-GitFixtureRepo "python-only"
$goodPyOnly = Add-FixtureCommit $rPyOnly "README.md" "hello`n" "init"
Write-ScopeFile $rPyOnly "scripts/tests/fixtures/test_release.py" "RELEASE = '$goodPyOnly'`n"
$resPyOnly = Invoke-PinCheck $rPyOnly "main" "scripts/tests"
Test-Case "exit 0 - the reachable Python pin passes" ($resPyOnly.ExitCode -eq 0) $resPyOnly.Output
Test-Case "reports the Python file's pin" ($resPyOnly.Output -match 'Pins found: 1 \(in 1 file') $resPyOnly.Output

# --- an untracked file cannot flip this gate's verdict -----------------------------------------
#
# Before this gate scanned the git INDEX (Get-TrackedFiles), a *.ps1 file merely sitting under
# scripts/tests/ on disk - another worktree's stray output, an editor backup, a half-finished
# edit nobody staged - could carry an unreachable-looking 40-hex pin and flip the gate red on
# something nobody actually committed. The same defect class Get-TrackedFiles closes for the
# other checks in this suite.

Write-Case "an untracked file's unreachable-looking pin does not flip the gate"
$r7 = New-GitFixtureRepo "untracked-pin"
Add-FixtureCommit $r7 "README.md" "hello`n" "init" | Out-Null
$fakeSha7 = ("3" * 36) + "abcd"
$full7 = Join-Path $r7 "scripts/tests/stray.tests.ps1"
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full7) | Out-Null
[System.IO.File]::WriteAllText($full7, "# pin: $fakeSha7`n", [System.Text.UTF8Encoding]::new($false))
# Deliberately no `git add` - this models the exact state the review found: a real file on disk,
# never staged, never committed.
$untrackedCheck7 = @(& git -C $r7 ls-files -- "scripts/tests/stray.tests.ps1")
Test-Case "fixture sanity: the stray file is genuinely untracked" (
    $untrackedCheck7.Count -eq 0
) ($untrackedCheck7 -join ', ')
$res7 = Invoke-PinCheck $r7 "main" "scripts/tests"
Test-Case "exit 2 - the untracked file is invisible to the scan, which is now an empty scan, not a false red" `
    ($res7.ExitCode -eq 2) $res7.Output
Test-Case "does not report the untracked file's fabricated pin as unreachable" (
    $res7.Output -notmatch [regex]::Escape($fakeSha7)
) $res7.Output

# --- -Scope pointing at a missing directory ---------------------------------------------------
#
# This used to assert exit 0 ("a clean no-op"). A missing scope directory is
# exactly the shape of the empty-scan defect - a renamed scripts/tests made this gate report
# success without reading a line. It is a failure with a named reason now, still not a crash.

Write-Case "-Scope pointing at a directory that does not exist is an empty scan, not a pass"
$r6 = New-GitFixtureRepo "no-scope-dir"
Add-FixtureCommit $r6 "README.md" "hello`n" "init" | Out-Null
$res6 = Invoke-PinCheck $r6 "main" "does-not-exist"
Test-Case "exit 2 - a gate that read nothing is a failure" ($res6.ExitCode -eq 2) $res6.Output
Test-Case "names the empty scan explicitly" ($res6.Output -match 'EMPTY SCAN') $res6.Output
Test-Case "prints the machine-readable scanned count" ($res6.Output -match 'gate=pin-reachability .*scanned=0') $res6.Output

# --- the supplier's own manifest pin -----------------------------------------------------------
#
# A repository whose .anwisa/factory.json names itself as its supplier (targetRepo equals
# anwisaRepo) pins one of its own commits there. A pin from a history the repository no longer
# holds rots the same way a test pin does. A consumer's manifest pins another repository.

function Write-OwnManifest([string]$root, [string]$target, [string]$pin) {
    Write-ScopeFile $root ".anwisa/factory.json" ("{`n  `"targetRepo`": `"$target`",`n  `"anwisaRepo`": `"owner/supplier`",`n  `"pin`": `"$pin`"`n}`n")
}

Write-Case "the supplier manifest pin must be a commit main reaches"
$r8 = New-GitFixtureRepo "own-manifest"
$own8 = Add-FixtureCommit $r8 "README.md" "hello`n" "init"
Write-ScopeFile $r8 "scripts/tests/example.tests.ps1" "# no pin here`n"
$lost8 = ("4" * 36) + "abcd"
Write-OwnManifest $r8 'owner/supplier' $lost8
$res8 = Invoke-PinCheck $r8 "main" "scripts/tests"
Test-Case "exit 1 - a supplier manifest pin from a lost history fails the gate" ($res8.ExitCode -eq 1) $res8.Output
Test-Case "names the manifest, its pin line and the pin" `
    ($res8.Output -match ('\.anwisa/factory\.json:4\s+' + [regex]::Escape($lost8)) -and $res8.Output -match 'set pin to a commit of main') $res8.Output
Write-OwnManifest $r8 'owner/supplier' $own8
$res8fixed = Invoke-PinCheck $r8 "main" "scripts/tests"
Test-Case "exit 0 once the manifest pins a commit of main" ($res8fixed.ExitCode -eq 0) $res8fixed.Output
Test-Case "counts the manifest pin" ($res8fixed.Output -match 'Pins found: 1 .*own \.anwisa/factory\.json') $res8fixed.Output
Write-OwnManifest $r8 'owner/consumer' $lost8
$res8consumer = Invoke-PinCheck $r8 "main" "scripts/tests"
Test-Case "exit 0 - a consumer manifest pins another repository and is not checked" `
    ($res8consumer.ExitCode -eq 0 -and $res8consumer.Output -match 'Pins found: 0(?!\d)') $res8consumer.Output

Complete-Tests
