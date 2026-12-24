# ADR-012, moved up from a game repository: a red optional evidence context needs a linked disclosure
# in the PR body. This checks the presence of an answer, not whether the stated cause is true.
# The names of the evidence contexts belong to the game: they come from `evidenceContexts` in the
# target's `.anwisa/factory.json` (Get-EvidenceDisclosureContexts); the core knows none of them.

# The evidence context names of a target: the `evidenceContexts` array of its `.anwisa/factory.json`.
# No file, no key or an empty list -> no contexts (nothing can be red, the verdict is success).
function Get-EvidenceDisclosureContexts {
    param([Parameter(Mandatory)][string]$ConfigPath)
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return @() }
    $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $config.PSObject.Properties['evidenceContexts']) { return @() }
    return @($config.evidenceContexts | Where-Object { $_ })
}

# The one disclosure grammar: a line saying the evidence is partial/missing
# (`evidence partial|missing|absent` or the Russian equivalents, up to 40 characters between the words)
# that names an issue - `#N`, `owner/repo#N` or a github.com issue URL - as @{ Repo; Number }. A bare `#N`
# belongs to -DefaultRepo. No such line -> no refs. The merge gate reads through this.
function Get-EvidenceDisclosureRefs {
    param([string]$Body, [string]$DefaultRepo)
    $refs = @()
    # The Russian words come from code points, so this file stays ASCII.
    $missingRu = -join ([int[]](0x43E, 0x442, 0x441, 0x443, 0x442, 0x441, 0x442, 0x432, 0x443, 0x435, 0x442) | ForEach-Object { [char]$_ })
    $partialRu = -join ([int[]](0x447, 0x430, 0x441, 0x442, 0x438, 0x447, 0x43D, 0x43E) | ForEach-Object { [char]$_ })
    $declaration = "(?i)evidence\b.{0,40}\b(partial\w*|missing|absent|$partialRu|$missingRu)"
    foreach ($line in ($Body -split '\r?\n')) {
        if ($line -notmatch $declaration) { continue }
        foreach ($m in [regex]::Matches($line, 'https://github\.com/([\w.-]+/[\w.-]+)/issues/(\d+)')) {
            $refs += [pscustomobject]@{ Repo = $m.Groups[1].Value; Number = [int]$m.Groups[2].Value }
        }
        foreach ($m in [regex]::Matches($line, '(?<![\w/])(?:([\w.-]+/[\w.-]+))?#(\d+)\b')) {
            $repo = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $DefaultRepo }
            $refs += [pscustomobject]@{ Repo = $repo; Number = [int]$m.Groups[2].Value }
        }
    }
    return $refs
}

function Get-EvidenceDisclosureVerdict {
    param([string]$Body, [object[]]$Checks, [string[]]$Contexts)

    $redResults = @('FAILURE', 'ERROR', 'TIMED_OUT', 'ACTION_REQUIRED', 'CANCELLED', 'failure', 'error', 'cancelled')
    $red = @($Checks | Where-Object {
        $name = if ($_.name) { $_.name } else { $_.context }
        $result = if ($_.conclusion) { $_.conclusion } else { $_.state }
        $name -in $Contexts -and $result -in $redResults
    } | ForEach-Object { if ($_.name) { $_.name } else { $_.context } } | Select-Object -Unique)

    if ($red.Count -eq 0) {
        return [pscustomobject]@{ State = 'success'; Description = 'No red evidence context'; Red = $red }
    }

    if (@(Get-EvidenceDisclosureRefs -Body $Body -DefaultRepo '').Count -gt 0) {
        return [pscustomobject]@{ State = 'success'; Description = 'Red evidence disclosed with linked cause'; Red = $red }
    }
    return [pscustomobject]@{ State = 'failure'; Description = 'Red evidence needs a linked disclosure in PR body'; Red = $red }
}
