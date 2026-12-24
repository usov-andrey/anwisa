# Consumer body gates owned by anwisa. Classes and optional evidence live in
# gateSets.prBody of the consumer manifest. This module never reads an event payload.
function Get-ConsumerPrBodyPolicy {
    param([string]$RepoRoot)
    $path = Join-Path $RepoRoot '.anwisa/factory.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $manifest = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if (@($manifest.gateSets.prGates) -notcontains 'pr-body') { return $null }
    $policy = $manifest.gateSets.prBody
    # A legacy `roadmap` key is ignored: the milestone check was removed.
    if (-not $policy -or $policy.verifyLine -isnot [bool] -or $policy.liveCheck.enabled -isnot [bool]) {
        throw 'gateSets.prBody requires verifyLine and liveCheck.enabled booleans'
    }
    $liveCheck = $policy.liveCheck
    if ($liveCheck.enabled -and ($liveCheck.evidenceLine -isnot [string] -or $liveCheck.evidenceLine -notmatch '^[^\r\n:]+:$')) {
        throw 'liveCheck.evidenceLine must be a nonempty line label ending in a colon'
    }
    if ($liveCheck.alternateEvidenceLine -and
        ($liveCheck.alternateEvidenceLine -isnot [string] -or $liveCheck.alternateEvidenceLine -notmatch '^[^\r\n:]+:$')) {
        throw 'liveCheck.alternateEvidenceLine must be a line label ending in a colon'
    }
    if ($liveCheck.unavailablePattern) { [void][regex]::new($liveCheck.unavailablePattern) }
    foreach ($pattern in @($liveCheck.include) + @($liveCheck.exclude)) {
        if ($pattern) { [void][regex]::new($pattern) }
    }
    if ($liveCheck.enabled -and -not $liveCheck.include) { throw 'liveCheck.include is required' }
    if ($liveCheck.PSObject.Properties['carryOver']) {
        if ($liveCheck.carryOver -isnot [array] -or
            @($liveCheck.carryOver | Where-Object { $_ -isnot [string] -or -not $_ -or $_ -match '[`\r\n]' }).Count) {
            throw 'liveCheck.carryOver must be an array of nonempty glob strings'
        }
    }
    return $policy
}

function Test-ConsumerPathGlob {
    param([string[]]$Files, [string[]]$Globs, [switch]$CaseSensitive)
    foreach ($glob in $Globs) {
        if (-not $glob) { continue }
        $pattern = [regex]::Escape($glob).Replace('\*\*/', '(?:.*/)?').Replace('\*\*', '.*').Replace('\*', '[^/]*')
        foreach ($file in $Files) {
            if ($CaseSensitive) { if ($file.Replace('\', '/') -cmatch "^$pattern`$") { return $true } }
            elseif ($file.Replace('\', '/') -match "^$pattern`$") { return $true }
        }
    }
    return $false
}

function Get-ConsumerVisiblePaths {
    param([string[]]$Files, $LiveCheck)
    @($Files | Where-Object {
        $p = $_.Replace('\', '/')
        @($LiveCheck.include | Where-Object { $p -match $_ }).Count -gt 0 -and
        @($LiveCheck.exclude | Where-Object { $_ -and $p -match $_ }).Count -eq 0
    })
}

function Test-ConsumerPrBodyEvidence {
    param([string]$Body, [string[]]$Files, [object[]]$Comments, $Policy, [string]$HeadSha)
    $full = Test-ConsumerPathGlob $Files @($Policy.goldenRun.full)
    $room = Test-ConsumerPathGlob $Files @($Policy.goldenRun.room)
    if ($full -or $room) {
        # Only a plain line is evidence. Markdown bullets, quoted/fenced examples and
        # HTML comments must not make a malformed golden-run line green.
        # Result word: English green/red or the legacy Russian pair, written as escapes:
        # \u0437\u0435\u043b\u0451\u043d\u044b\u0439 = "green", \u043a\u0440\u0430\u0441\u043d\u044b\u0439 = "red" (consumer games keep their own language).
        $plain = [regex]::Replace($Body, '(?ms)^[ \t]*(```|~~~).*?^\s*\1[^\r\n]*$', '')
        $valid = $plain -match '(?m)^[ \t]*golden-run:[ \t]*\d{4}-\d{2}-\d{2}[ \t]+(green|red|\u0437\u0435\u043b\u0451\u043d\u044b\u0439|\u043a\u0440\u0430\u0441\u043d\u044b\u0439)\b'
        if (-not $full -and -not $valid) {
            $valid = $plain -match '(?m)^[ \t]*golden-run-room:[ \t]*\d{4}-\d{2}-\d{2}[ \t]+(green|red|\u0437\u0435\u043b\u0451\u043d\u044b\u0439|\u043a\u0440\u0430\u0441\u043d\u044b\u0439)[ \t]+room=[a-z][a-z0-9_]*[ \t]+difficulty=[1-3](?:\s|$)'
        }
        if (-not $valid) { return '[golden-run-line]: add a plain golden-run: line (room evidence only for the room class).' }
    }
    if ($Policy.verifyLine) {
        $lines = [regex]::Matches($Body, '(?m)^verify:[^\r\n]*\s([a-f0-9]{40})[ \t]*\r?$')
        if (-not $lines.Count -or @($lines | Where-Object { $_.Groups[1].Value -cne $HeadSha }).Count) {
            return '[verify-line-sha]: verify evidence must name the current head.'
        }
    }
    $visible = @(Get-ConsumerVisiblePaths $Files $Policy.liveCheck)
    if (-not $Policy.liveCheck.enabled -or -not $visible.Count) { return $null }
    $texts = @($Body) + @($Comments | ForEach-Object { [regex]::Replace([string]$_.body, '(?s)<!--.*?-->', '') })
    $all = $texts -join "`n"
    $skip = $null; $seen = $null
    $linePattern = '(?im)^[ \t>*_-]*' + [regex]::Escape($Policy.liveCheck.evidenceLine) + '[ \t]*(.*)$'
    foreach ($match in [regex]::Matches($all, $linePattern)) {
        $value = $match.Groups[1].Value.Trim()
        if ($value -match '^(?i)skip\b') { $skip = $value } elseif ($value.Length -ge 10) { $seen = $value }
    }
    $unavailable = $Policy.liveCheck.unavailablePattern
    if ($seen) {
        if (($unavailable -and $seen -match $unavailable) -or ($Policy.liveCheck.rejectNotPerformed -and
            $seen -match '(?i)(\u043d\u0435\s+\u0432\u044b\u043f\u043e\u043b\u043d|\u043d\u0435\s+\u043f\u0440\u043e\u0432\u0435\u0440|\u043d\u0435\s+\u0441\u043d\u044f\u0442|\u043f\u0440\u043e\u0432\u0435\u0440\u0438\u0442\s+\u0432\u043b\u0430\u0434\u0435\u043b|not\s+(run|checked|verified|performed|done|captured)\b|owner\s+will\s+(check|verify))')) {
            return '[live-check]: the line says the check was not performed.'
        }
        if ($all -match '(?i)(!\[[^\]]*\]\([^)\s]+\)|<img\s[^>]*src=|https?://\S+\.(png|jpe?g|gif|webp)\b|https://github\.com/user-attachments/\S+)') { return $null }
        if ($Policy.liveCheck.readabilityScript -and $Policy.liveCheck.alternateEvidenceLine) {
            # The consumer predicate validates the payload in its own body/comment format.
            $alternate = '(?im)^[ \t]*' + [regex]::Escape($Policy.liveCheck.alternateEvidenceLine)
            if ($all -match $alternate) { return $null }
        }
        return '[live-check]: add a frame or consumer-defined evidence.'
    }
    if ($skip) {
        $reason = ($skip -replace '^(?i)skip\b[\s:\-–—]*', '').Trim()
        if ($reason.Length -ge 15 -and (-not $unavailable -or $reason -notmatch $unavailable)) { return $null }
    }
    return "[live-check]: add $($Policy.liveCheck.evidenceLine) with evidence or a justified skip."
}
