# Regressions for the test-layer mechanism: scripts/test-layers.json,
# scripts/lib/test-layers.ps1, and the surfaces that must agree with them - scripts/verify.ps1
# (which acts on the layer) and docs/roles/reviewer.md (which rules on the resulting coverage
# line; a second, CI-side ruler was removed whole - review on this project is one mechanism,
# the dispatcher's own subagent).
#
# Structure, same split scripts/tests/verify-scope.tests.ps1 uses:
#   1. Behavioral tests of the pure functions against hand-built manifests - no repository state,
#      so every branch (missing entry, stale entry, unjustified deferral) is reachable on demand.
#   2. The live check: THIS repository's own manifest is complete right now. This is the case that
#      goes red the day someone adds a *.tests.ps1 file without declaring its layer (AC-2), which
#      is the whole contract asked of a new test.
#   3. Structural canaries proving the wiring survives a refactor: verify.ps1 actually calls the
#      selector, labels the child process, and reports `tiered` rather than `narrowed`; the
#      coverage formatter refuses a tiered line that hides its own composition; and the reviewer
#      contract (prose + trusted workflow step) knows the value at all. A mechanism whose code
#      and contract disagree at the point of proof is worse than no mechanism.

. "$PSScriptRoot\_harness.ps1"
. (Join-Path $script:RepoRoot "scripts\lib\test-layers.ps1")
. (Join-Path $script:RepoRoot "scripts\lib\verify-coverage.ps1")

function New-Entry([string]$file, [string]$layer, $damage = $null, $seconds = $null, [string]$reason = "because") {
    return [pscustomobject]@{ file = $file; layer = $layer; damageClass = $damage; durationSeconds = $seconds; reason = $reason }
}

$tempManifests = [System.Collections.Generic.List[string]]::new()
function New-TempManifest([object[]]$entries) {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("test-layers-{0}.json" -f ([guid]::NewGuid().ToString('N')))
    $payload = [pscustomobject]@{ tests = @($entries) } | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText($path, $payload, (New-Object System.Text.UTF8Encoding($false)))
    $tempManifests.Add($path)
    return $path
}

try {
    # -------------------------------------------------------------------------------------
    # Part 1: the completeness contract (AC-2), as pure decisions
    # -------------------------------------------------------------------------------------

    Write-Case "a manifest that names every file, and nothing else, has no problems"
    $ok = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "pr"), (New-Entry "b.tests.ps1" "pr")) -ExistingFiles @("a.tests.ps1", "b.tests.ps1")
    Test-Case "no problems reported" ($ok.Count -eq 0) "reported: $($ok -join ' | ')"

    Write-Case "AC-2: a test file with no manifest entry is a problem, and the problem names the file"
    $missing = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "pr")) -ExistingFiles @("a.tests.ps1", "brand-new.tests.ps1")
    Test-Case "exactly one problem" ($missing.Count -eq 1) "reported: $($missing -join ' | ')"
    Test-Case "it names the undeclared file" ($missing -join ' ' -match 'brand-new\.tests\.ps1') "a message that does not name the file leaves the reader to diff 147 entries by hand: $($missing -join ' | ')"

    Write-Case "the reverse direction: an entry whose file is gone is a stale decision, also named"
    $stale = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "pr"), (New-Entry "deleted.tests.ps1" "pr")) -ExistingFiles @("a.tests.ps1")
    Test-Case "reported" ($stale.Count -eq 1 -and ($stale -join ' ') -match 'deleted\.tests\.ps1') "reported: $($stale -join ' | ')"

    Write-Case "a deferral has to pay for itself; keeping a file on every PR does not"
    $noDamage = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "daily" $null 12)) -ExistingFiles @("a.tests.ps1")
    Test-Case "layer=daily without damageClass is refused" (($noDamage -join ' ') -match 'damageClass') "reported: $($noDamage -join ' | ')"
    $noSeconds = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "daily" "D2" $null)) -ExistingFiles @("a.tests.ps1")
    Test-Case "layer=daily without durationSeconds is refused" (($noSeconds -join ' ') -match 'durationSeconds') "reported: $($noSeconds -join ' | ')"
    $badDamage = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "daily" "D9" 12)) -ExistingFiles @("a.tests.ps1")
    Test-Case "a damage class outside D1..D4 is refused" ($badDamage.Count -ge 1) "an invented class would let any string pass as a justification"
    $goodDaily = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "daily" "D2" 53)) -ExistingFiles @("a.tests.ps1")
    Test-Case "a fully justified daily entry passes" ($goodDaily.Count -eq 0) "reported: $($goodDaily -join ' | ')"
    $prNulls = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "pr" $null $null)) -ExistingFiles @("a.tests.ps1")
    Test-Case "a pr entry may leave both fields null" ($prNulls.Count -eq 0) "reported: $($prNulls -join ' | ') - the manifest deliberately ships 145 unmeasured pr entries; requiring numbers there would only produce invented ones"

    Write-Case "other malformed shapes are caught rather than silently ignored"
    $dup = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "pr"), (New-Entry "a.tests.ps1" "daily" "D1" 1)) -ExistingFiles @("a.tests.ps1")
    Test-Case "two entries for one file" ($dup.Count -ge 1) "with two entries, which one is the decision is unanswerable"
    $badLayer = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "weekly")) -ExistingFiles @("a.tests.ps1")
    Test-Case "an unknown layer name" ($badLayer.Count -ge 1) "reported: $($badLayer -join ' | ')"
    $noReason = Get-TestLayerProblems -Entries @((New-Entry "a.tests.ps1" "pr" $null $null "")) -ExistingFiles @("a.tests.ps1")
    Test-Case "an entry with no reason" ($noReason.Count -ge 1) "a layer decision with no recorded reason cannot be re-examined by whoever inherits it"

    # -------------------------------------------------------------------------------------
    # Part 2: selection, and what the two layers mean (AC-6, AC-7)
    # -------------------------------------------------------------------------------------

    Write-Case "AC-2: an incomplete manifest stops the run instead of narrowing quietly"
    $incomplete = New-TempManifest @((New-Entry "a.tests.ps1" "pr"))
    $threw = $false; $message = ""
    try { Get-TestLayerSelection -Root $script:RepoRoot -ManifestPath $incomplete -ExistingFiles @("a.tests.ps1", "undeclared.tests.ps1") | Out-Null }
    catch { $threw = $true; $message = $_.Exception.Message }
    Test-Case "it throws" $threw "an incomplete manifest returned a selection - a run would then execute a set nobody declared"
    Test-Case "the exception names the offending file" ($message -match 'undeclared\.tests\.ps1') "message was: $message"

    Write-Case "AC-6: the pr layer excludes a daily file; the daily layer runs everything"
    $mixed = New-TempManifest @(
        (New-Entry "kept.tests.ps1" "pr"),
        (New-Entry "moved.tests.ps1" "daily" "D2" 53)
    )
    $onDisk = @("kept.tests.ps1", "moved.tests.ps1")
    $pr = Get-TestLayerSelection -Root $script:RepoRoot -Layer 'pr' -ManifestPath $mixed -ExistingFiles $onDisk
    $daily = Get-TestLayerSelection -Root $script:RepoRoot -Layer 'daily' -ManifestPath $mixed -ExistingFiles $onDisk
    Test-Case "pr layer runs the pr file" ($pr.Files -contains "kept.tests.ps1") "pr selection: $($pr.Files -join ', ')"
    Test-Case "pr layer does NOT run the daily file" (-not ($pr.Files -contains "moved.tests.ps1")) "the deferred file still ran on the PR - nothing was actually deferred"
    Test-Case "pr layer reports it as deferred, by name" ($pr.DeferredFiles -contains "moved.tests.ps1") "deferred: $($pr.DeferredFiles -join ', ')"
    Test-Case "daily layer runs BOTH" (($daily.Files -contains "kept.tests.ps1") -and ($daily.Files -contains "moved.tests.ps1")) "daily selection: $($daily.Files -join ', ') - a daily layer that ran only the deferred files would leave no complete run anywhere (AC-5)"
    Test-Case "daily layer defers nothing" ($daily.DeferredFiles.Count -eq 0) "deferred on the daily run: $($daily.DeferredFiles -join ', ')"
    Test-Case "both layers agree on the total" ($pr.TotalFiles -eq 2 -and $daily.TotalFiles -eq 2) "pr=$($pr.TotalFiles) daily=$($daily.TotalFiles)"
    Test-Case "executed + deferred == total on the pr layer" (($pr.Files.Count + $pr.DeferredFiles.Count) -eq $pr.TotalFiles) "this identity is what the coverage line's own consumer (docs/roles/reviewer.md) checks to confirm the whole pr layer ran"

    Write-Case "AC-7: moving a file back is one field in one entry, no code change"
    $reverted = New-TempManifest @(
        (New-Entry "kept.tests.ps1" "pr"),
        (New-Entry "moved.tests.ps1" "pr")
    )
    $back = Get-TestLayerSelection -Root $script:RepoRoot -Layer 'pr' -ManifestPath $reverted -ExistingFiles $onDisk
    Test-Case "the same selector, unchanged, now runs it on every PR" ($back.Files -contains "moved.tests.ps1") "pr selection after the one-field edit: $($back.Files -join ', ')"
    Test-Case "and defers nothing" ($back.DeferredFiles.Count -eq 0) "deferred: $($back.DeferredFiles -join ', ')"

    Write-Case "a transient fixture is not declarable, and is not required to be"
    # Found live, not reasoned about: the first version of this mechanism killed the nested
    # verify.ps1 run inside a since-deleted test, which created a real
    # `zzz-transient-*.tests.ps1` file under scripts/tests for the duration of one test case.
    # Such a file belongs to no layer, exists for seconds, and nobody can declare it in advance.
    $transientName = New-TransientFixtureName -Suffix "layers-probe-$([guid]::NewGuid().ToString('N')).tests.ps1"
    $withTransient = Get-TestLayerSelection -Root $script:RepoRoot -Layer 'pr' -ManifestPath $mixed -ExistingFiles ($onDisk + $transientName)
    Test-Case "its presence does not stop the run" ($withTransient.Files.Count -eq 1) "selection: $($withTransient.Files -join ', ')"
    Test-Case "it is not counted in the total" ($withTransient.TotalFiles -eq 2) "TotalFiles=$($withTransient.TotalFiles) - counting scratch would break the executed + deferred == total identity the coverage line's own consumer checks"
    Test-Case "and it is not selected into the pr layer" (-not ($withTransient.Files -contains $transientName)) "the same exclusion scripts/verify-staged.ps1 applies against its plan-vs-disk race"

    # -------------------------------------------------------------------------------------
    # Part 3: this repository's own manifest, right now
    # -------------------------------------------------------------------------------------

    Write-Case "the real scripts/test-layers.json is complete and well-formed"
    $realPath = Get-TestLayerManifestPath -Root $script:RepoRoot
    Test-Case "the manifest exists" (Test-Path -LiteralPath $realPath) "expected at $realPath"
    $realEntries = Read-TestLayerManifest -Path $realPath
    $realFiles = @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot "scripts\tests") -Filter "*.tests.ps1" -File |
        Where-Object { -not (Test-TransientFixtureName -Name $_.Name) } | Select-Object -ExpandProperty Name)
    $realProblems = Get-TestLayerProblems -Entries $realEntries -ExistingFiles $realFiles
    Test-Case "no undeclared and no stale files" ($realProblems.Count -eq 0) "$($realProblems -join ' | ')"
    $realSelection = Get-TestLayerSelection -Root $script:RepoRoot
    Test-Case "the pr layer plus the deferred set is the whole directory" (($realSelection.Files.Count + $realSelection.DeferredFiles.Count) -eq $realFiles.Count) "pr=$($realSelection.Files.Count) deferred=$($realSelection.DeferredFiles.Count) on disk=$($realFiles.Count)"
    Test-Case "at least one file is actually deferred" ($realSelection.DeferredFiles.Count -ge 1) "the 2026-09-08 layout defers 60 real files; deferred=0 here means the tiering silently stopped honouring the daily layer, and every PR run is quietly executing what the manifest says it defers"

    # -------------------------------------------------------------------------------------
    # Part 3b: the layout's two standing exceptions
    # -------------------------------------------------------------------------------------
    #
    # WHY THESE ARE TESTS AND NOT A COMMENT. The verify-duration audit originally named fourteen
    # files whose breakage is not "one red PR a day later": they guard privileges, the merge gate,
    # the coverage line itself, and exclusive task ownership (classes D4 and D3). A comment in the
    # manifest saying so survives exactly until the next person shaving minutes off the PR run
    # edits one `layer` field. Layout AC-1 therefore asks for the list as a gate. The same holds
    # for AC-2's single exception: run-tests-missing-pester-report.tests.ps1 is the test of the
    # mechanism ("a file that never printed its check count is not green"), so deferring IT hides the next
    # breakage as a silently green file rather than a red PR - the one deferral whose cost is not
    # a day of delay but the loss of the completeness signal.
    #
    # The first removal from the original fourteen - the mutation-isolation test of the old claim
    # script's tests - was deliberate: its own D3 rationale, a same-directory
    # mutation race, no longer had a code path to guard once those tests moved off the
    # mutate-a-private-copy mechanism entirely. D3 is otherwise a standing "never move without a recorded reason"
    # class, not a "shrinks when convenient" one - this is a deletion of the guard because its
    # target vanished, not a quiet reclassification, which is why it is named here explicitly
    # rather than just dropped from the array below. The list is now thirteen, not fourteen.
    #
    # A second file left the thirteen - the invariants-check test for the CI-side reviewer
    # workflow - because review on this
    # project is one mechanism (the dispatcher's own subagent), and its D4 rationale (a
    # privileged workflow executing PR code) no longer has a workflow to guard, because that
    # workflow itself was deleted whole, not merely disabled. Same "deletion of the guard because
    # its target vanished" shape as the first removal above. The list is now twelve, not thirteen.
    #
    # A third left - the test of the review-required gate script - because that script
    # was deleted with the old merge lane (tag anwisa-2.x-final). Same shape again. The list is
    # now eleven, not twelve.
    #
    # A fourth left - the test of the old claim script - because that script was deleted
    # with the old claim/coordination code (tag anwisa-2.x-final). Same shape again. The list is
    # now ten, not eleven.
    #
    # Then the three old-loop security sentry suites were removed with their production scripts
    # (tag anwisa-2.x-final). The list is now seven; current reviewer and hook guards remain.
    # The mutation proof suite left with its gate during the 3.1 cut-over cleanup.
    #
    # The list is written out literally here on purpose: reading it back out of the manifest
    # would make the gate agree with whatever the manifest currently says, which is the failure
    # mode it exists to catch.

    Write-Case "layout AC-1 (as amended): the six remaining D4/D3 files named in the audit are still on the pr layer"
    $untouchable = @(
        "deny-main-checkout-writes.tests.ps1"
        "verify-coverage.tests.ps1"
        "gh-reviewer-self-approval.tests.ps1"
        "pr-gates-invariants-check.tests.ps1"
        "claim-holder.tests.ps1"
        "stop-guard.tests.ps1"
    )
    $layerOf = @{}
    foreach ($entry in $realEntries) { $layerOf[$entry.file] = $entry.layer }
    $undeclared = @($untouchable | Where-Object { -not $layerOf.ContainsKey($_) })
    Test-Case "each of the six still has a manifest entry" ($undeclared.Count -eq 0) "no entry for: $($undeclared -join ', ') - a rename is not an exemption; rename it here too, or take the removal to the owner first"
    $wronglyDeferred = @($untouchable | Where-Object { $layerOf.ContainsKey($_) -and $layerOf[$_] -ne "pr" })
    Test-Case "and none of them is in the daily layer" ($wronglyDeferred.Count -eq 0) "deferred: $($wronglyDeferred -join ', ') - the audit priced a day of delay on these as privileges granted, merges made without review, a coverage line that lies, or two agents on one task; the layout may not buy minutes with them"

    Write-Case "layout AC-2: the no-check-count mechanism's own test stays on pr as a named exception"
    $mechanismTest = "run-tests-missing-pester-report.tests.ps1"
    Test-Case "it is declared" ($layerOf.ContainsKey($mechanismTest)) "no entry for $mechanismTest"
    Test-Case "and it is on the pr layer" ($layerOf.ContainsKey($mechanismTest) -and $layerOf[$mechanismTest] -eq "pr") "layer=$($layerOf[$mechanismTest]) - the audit itself recommended excepting this one from the 18 it listed: its breakage does not show up as a red PR the next day, it shows up as a file that reports nothing and counts as green"


    # -------------------------------------------------------------------------------------
    # Part 4: the coverage line (AC-3)
    # -------------------------------------------------------------------------------------

    Write-Case "AC-3: scope=tiered is a real, distinct value that must state its own composition"
    $tieredLine = Get-VerifyCoverageSummaryLine -Status "complete" -Mode "tiered" -SelectedCount 146 -TotalCount 147 -DeferredCount 1
    Test-Case "the summary line carries deferred=" ($tieredLine -eq "[verify-coverage] status=complete scope=tiered files=146/147 deferred=1") "line was: $tieredLine"
    $refused = $false
    try { Get-VerifyCoverageSummaryLine -Status "complete" -Mode "tiered" -SelectedCount 146 -TotalCount 147 | Out-Null } catch { $refused = $true }
    Test-Case "a tiered line without deferred= is refused" $refused "an incomplete run that will not say how incomplete is exactly what scope=narrowed already was"
    $refusedElsewhere = $false
    try { Get-VerifyCoverageSummaryLine -Status "complete" -Mode "full" -SelectedCount 147 -TotalCount 147 -DeferredCount 0 | Out-Null } catch { $refusedElsewhere = $true }
    Test-Case "deferred= is refused on any other scope" $refusedElsewhere "a scope=full line carrying deferred=0 would suggest some other full run might defer something"
    $fullLine = Get-VerifyCoverageSummaryLine -Status "complete" -Mode "full" -SelectedCount 147 -TotalCount 147
    Test-Case "scope=full stays byte-for-byte what it was" ($fullLine -eq "[verify-coverage] status=complete scope=full files=147/147") "line was: $fullLine - reviewer.md still accepts this shape unchanged"

    Write-Case "run-tests.ps1's own tiered pair is recognised as genuine ground truth"
    $tieredPair = @(
        "[verify-coverage] scope=infra-tests mode=tiered files=146/147",
        "[verify-coverage] scope=infra-tests executed=146/147"
    )
    $gt = Get-InfraTestsGroundTruth -InfraOutput $tieredPair -ExitCode 0
    Test-Case "confirmed" ($gt.GroundTruthConfirmed) "reason: $($gt.Reason)"
    Test-Case "mode comes back as tiered" ($gt.Mode -eq "tiered") "mode=$($gt.Mode) - if the parser dropped the value, verify.ps1 would report a scope run-tests.ps1 never claimed"
    Test-Case "the shared line filter accepts it" (Test-IsGenuineInfraCoverageLine -Line $tieredPair[0]) "the collapse display would hide the tier's own selection line"
    Test-Case "and still rejects an invented mode" (-not (Test-IsGenuineInfraCoverageLine -Line "[verify-coverage] scope=infra-tests mode=whatever files=1/147")) "the anchored pattern must not have been loosened into a prefix match"

    # -------------------------------------------------------------------------------------
    # Part 5: structural canaries - the wiring, and the contract that rules on it
    # -------------------------------------------------------------------------------------

    Write-Case "scripts/verify.ps1 wires the layer in, and reports it honestly"
    $verifyText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\verify.ps1"), [System.Text.Encoding]::UTF8)
    Test-Case "calls the real selector, not a second copy of the logic" ($verifyText -match 'Get-TestLayerSelection') "verify.ps1 no longer calls Get-TestLayerSelection - two layer-selection logics would drift apart, the defect a single manifest exists to remove"
    Test-Case "dot-sources lib/test-layers.ps1 behind a Test-Path guard" ($verifyText -match 'Test-Path\s+\$layersLib') "no guard - a fixture repo without scripts/lib would throw instead of behaving as it always has"
    Test-Case "the manifest is validated on EVERY run, not only on pull_request" ($verifyText -match "(?s)Get-TestLayerSelection.*?GITHUB_EVENT_NAME\s*-eq\s*'pull_request'") "the completeness check moved behind the pull_request branch - a new undeclared test would then reach main through any other trigger"
    Test-Case "tiered is decided before the generic narrowed test" ($verifyText -match '(?s)elseif \(\$tieredApplied\) \{ "tiered" \}.*?elseif \(\$OnlyInfraFiles\.Count -gt 0\) \{ "narrowed" \}') "the layer run would report scope=narrowed, which docs/roles/reviewer.md rejects outright - every PR would be unmergeable"
    Write-Case "the required PR check runs the infra tests tied to the diff (tiered), full when unsure"
    # The pull_request branch body: from the event-name guard to the elseif that starts the
    # non-PR (auto-scope) branch. The whole diff selection lives inside it.
    $prBranch = [regex]::Match($verifyText, "(?s)if \(\`$isRequiredPrCheck -and.*?\r?\n    \}\r?\n    elseif").Value
    Test-Case "the pull_request branch is found" ($prBranch.Length -gt 0) "verify.ps1's `$isRequiredPrCheck branch moved or was renamed - re-point this canary"
    # The one allowed skip is the confident "nothing to check" decision; any other is the old
    # skip-every-infra-test rule coming back.
    $prBranchNoSkipDecision = [regex]::Replace($prBranch, "(?s)if \(\`$prDecision -eq 'skip'\) \{.*?\r?\n        \}", '')
    Test-Case "the skip decision exists only under prDecision -eq 'skip'" ($prBranch -match "if \(\`$prDecision -eq 'skip'\) \{\s*(?:#[^\r\n]*\r?\n\s*)*\`$SkipInfraTests = \`$true") "the 'nothing to check' skip branch moved or lost its guard"
    Test-Case "it no longer skips infra-tests wholesale" ($prBranchNoSkipDecision -notmatch '\$SkipInfraTests = \$true') "the required PR check skips every infra test again - a diff selection replaced that skip"
    Test-Case "it selects by diff with one reverse-reference hop and the always-run tests" ($prBranch -match 'Get-VerifyAutoScope -Root \$root -ClosureDepth 1 -AlwaysTests \$prAlwaysTests') "the PR selection lost its hop or its always-run set - the replay in docs/process/pr-test-selection-history-1339.md no longer describes it"
    Test-Case "the always-run set holds the three selection-mechanism tests" ($prBranch -match 'incremental-selection\.tests\.ps1' -and $prBranch -match 'verify-scope\.tests\.ps1' -and $prBranch -match 'verify-selection-contract\.tests\.ps1') "a broken selection could pass silently"
    Test-Case "the selection is labelled tiered" ($prBranch -match '\$tieredApplied = \$true') "a diff selection would print scope=narrowed, which reviewer.md refuses"
    Test-Case "an unsure selection runs the full set and says so" ($prBranch -match 'selection unsure') "the fallback must name itself (a log line is the only place the reason is visible)"
    Test-Case "the log reason names the PR selection policy, not a caller flag" ($verifyText -match 'elseif \(\$prInfraSelectionApplied\) \{ \$prSelectionReason \}') "the infra-tests step would report a caller-flag reason for a policy selection"
    $nonPrBranch = [regex]::Match($verifyText, "(?s)\r?\n    elseif \(-not \`$OnlyLightGates -and.*?Get-VerifyAutoScope -Root \`$root\r?\n").Value
    Test-Case "the non-PR branch (main/daily/local) does not force a skip" ($nonPrBranch.Length -gt 0 -and $nonPrBranch -notmatch '\$SkipInfraTests = \$true') "main or daily could also skip infra-tests - then no trigger runs the full set at all"

    Test-Case "the selection label crosses the process boundary" ($verifyText -match 'ANWISA_VERIFY_SELECTION_MODE') "run-tests.ps1 would print mode=narrowed for a tiered run and verify.ps1's own mismatch check would red the run"
    Test-Case "a label that does not come back is not accepted" ($verifyText -match "\`$groundTruth\.Mode -ne 'tiered'") "verify.ps1 no longer checks that run-tests.ps1 reported the same mode it was asked for - the coverage line could name a scope nobody ran"

    Write-Case "scripts/tests/run-tests.ps1 labels its own selection and does not leak the label to children"
    $runTestsText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "scripts\tests\run-tests.ps1"), [System.Text.Encoding]::UTF8)
    Test-Case "has a -SelectionMode parameter" ($runTestsText -match '\[string\]\$SelectionMode') "nothing distinguishes a policy layer from a diff selection in this process's own report"
    Test-Case "reads the environment fallback" ($runTestsText -match 'ANWISA_VERIFY_SELECTION_MODE') "verify.ps1 spawns this file with -File; a [string[]]/parameter hand-off across that boundary is exactly what the ANWISA_VERIFY_ONLY_FILES comment above it documents as unreliable"
    Test-Case "clears it before spawning any test file" ($runTestsText -match "Clear-AnwisaEnv -Name 'ANWISA_VERIFY_SELECTION_MODE'") "the ANWISA_VERIFY_ONLY_FILES reasoning applies unchanged: a child test file must not learn whether this is an unattended partial run"

    Write-Case "AC-4: the reviewer contract knows the value the code now prints"
    $reviewerText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot "docs\roles\reviewer.md"), [System.Text.Encoding]::UTF8)
    # The required PR check prints scope=tiered (diff selection) or scope=full (unsure).
    Test-Case "docs/roles/reviewer.md names scope=tiered S+D=N for the PR check" ($reviewerText -match 'scope=tiered files=S/N deferred=D') "the contract does not name the diff-selection line the PR check prints - a reviewer would wait forever on every PR's required check"
    Test-Case "and still rejects scope=narrowed" ($reviewerText -match 'narrowed') "narrowed must stay a standing reason to refuse: it means incomplete BY ACCIDENT, which no policy blesses"
    # A second structural canary used to read the CI-side reviewer workflow file here, to
    # prove its own trusted step accepted scope=tiered and checked deferred=/
    # executed+deferred==total. That workflow was removed whole - review on this project
    # is one mechanism now, the dispatcher's own subagent reading reviewer.md above - so there is
    # no second surface left to canary against.

    Write-Case "AC-5: a daily workflow exists, runs the whole set unscoped, and reds main"
    $dailyPath = Join-Path $script:RepoRoot ".github\workflows\verify-daily.yml"
    Test-Case "the workflow file exists" (Test-Path -LiteralPath $dailyPath) "the daily layer would be deferred to a run that does not exist - files would simply stop being checked"
    $dailyText = [System.IO.File]::ReadAllText($dailyPath, [System.Text.Encoding]::UTF8)
    Test-Case "scheduled daily" ($dailyText -match 'cron:\s*"0 \d+ \* \* \*"') "not a daily cadence - the deferred layer's detection window is what the whole trade rests on"
    # Issue 4058: the whole suite is split into two lanes of shard jobs; together they are every
    # file (scripts/tests/test-lanes.tests.ps1 checks the split, the shards and the status job).
    foreach ($lane in @('main', 'template')) {
        Test-Case "explicitly selects the whole suite of the $lane lane, including on a branch dispatch" ($dailyText -match "(?m)^\s*pwsh \./scripts/verify\.ps1 '-SkipInfraTests:\`$false'(?: -SkipLightGates| \`$gates)? -InfraLane $lane -InfraShard `"\$\{\{ matrix\.shard \}\}/\d+`" \| tee `"[^`"]*`"\r?$") "a bare invocation auto-narrows on a branch ahead of main; keep the false switch single-quoted for bash"
    }
    # Inspect executable lines so workflow comments can describe the forbidden flag.
    $dailyCode = (($dailyText -split "`r`n|`n") | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
    Test-Case "no AutoScopeBaseRef in any executed line" ($dailyCode -notmatch 'AutoScopeBaseRef') "range-narrowing here would recreate exactly the gap this workflow exists to close"
    $defaultBranchGuard = [regex]::Escape("github.ref == format('refs/heads/{0}', github.event.repository.default_branch)")
    # One failed-items report for the whole run, in the status job, which runs only on the default branch.
    Test-Case "the failed-items report requires the default branch" (
        [regex]::Matches($dailyCode, "(?m)^\s*- name: report the failed items of the red daily$").Count -eq 1 -and
        $dailyCode -match "(?m)^  verify-daily-status:\n(?:\s+[^\n]*\n)*?\s+if: always\(\) && $defaultBranchGuard\n(?:\s+[^\n]*\n)*?\s*- name: report the failed items of the red daily\n"
    ) "a manual branch run must report its own job result without a main-red report"
    Test-Case "main status publication requires the default branch" (
        $dailyCode -match "(?m)^  verify-daily-status:\n(?:\s+[^\n]*\n)*?\s+if: always\(\) && $defaultBranchGuard$"
    ) "a manual branch run must report its own job result without publishing main's status"
    Test-Case "a red run fails the job" ($dailyText -match 'exit 1') "a daily run that cannot go red is a report, not a gate"

    Complete-Tests
}
finally {
    foreach ($p in $tempManifests) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
}
