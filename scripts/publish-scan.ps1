#Requires -Version 7
# Scanner for secrets, IP addresses, private credentials and hostnames.
# ADR-014 keeps it as the public-tree gate (3.1 O5) after the mirror export was deleted; its
# allowlists live in scripts/publish-scan.json.
#
# The `publish scan` verify stage runs it with -TrackedOnly over the whole
# repository on every PR (light-gates), so owner-specific content cannot come back. Rules added
# for that: a home directory with a real user name, the owner's workspace drive, and a private
# repository slug outside a Markdown "History" section. Private slugs are listed only as
# SHA-256 hashes (privateRepositoryHashes) so the public config does not name them.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Root,

    [string]$ManifestPath,

    # Scan the files git tracks under -Root instead of every file on disk: a CI or worker
    # checkout also holds ignored runtime state (.state/, .sortie/) that is never published.
    [switch]$TrackedOnly
)

$ErrorActionPreference = 'Stop'

if (-not $ManifestPath) {
    $ManifestPath = Join-Path $PSScriptRoot 'publish-scan.json'
}

if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Host ("::error::Root directory does not exist: {0}" -f $Root) -ForegroundColor Red
    exit 2
}

$allowedCidrs = @()
$scanAllowlist = @()
$markerExceptions = @()
$textRules = @()
$privateRepoHashes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$homePlaceholders = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$manifestFullPath = $null
if (Test-Path -LiteralPath $ManifestPath -PathType Leaf) {
    $manifestFullPath = (Resolve-Path -LiteralPath $ManifestPath).ProviderPath
    $manifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($manifest.allowedNetworks) {
        $allowedCidrs = @($manifest.allowedNetworks)
    }
    if ($manifest.scanAllowlist) {
        $scanAllowlist = @($manifest.scanAllowlist)
    }
    if ($manifest.markerExceptions) {
        $markerExceptions = @($manifest.markerExceptions)
    }
    if ($manifest.textRules) {
        $textRules = @($manifest.textRules)
        foreach ($ex in $markerExceptions) {
            if ($ex.pattern -notin $textRules.name) { continue }
            if ([string]::IsNullOrWhiteSpace($ex.value) -or [string]::IsNullOrWhiteSpace($ex.reason)) {
                Write-Host ("::error::Text rule exception '{0}' in '{1}' must name a matched value and a reason." -f $ex.pattern, $ex.path) -ForegroundColor Red
                exit 2
            }
        }
    }
    foreach ($h in @($manifest.privateRepositoryHashes)) { if ($h) { [void]$privateRepoHashes.Add([string]$h) } }
    foreach ($n in @($manifest.homePathPlaceholders)) { if ($n) { [void]$homePlaceholders.Add([string]$n) } }
}

function ConvertTo-Ipv4Uint([string]$ip) {
    $bytes = ([System.Net.IPAddress]::Parse($ip)).GetAddressBytes()
    if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($bytes) }
    return [BitConverter]::ToUInt32($bytes, 0)
}

function Test-IpAllowed([string]$ip, [string[]]$cidrs) {
    $ipNum = [int64](ConvertTo-Ipv4Uint $ip)
    foreach ($entry in $cidrs) {
        if ($entry -notmatch '^(?<net>\d{1,3}(?:\.\d{1,3}){3})(?:/(?<mask>\d{1,2}))?$') { continue }
        $netIp = $Matches['net']
        $maskBits = if ($Matches['mask']) { [int]$Matches['mask'] } else { 32 }
        $netNum = [int64](ConvertTo-Ipv4Uint $netIp)
        $mask = if ($maskBits -eq 0) { [int64]0 } else { (([int64]1 -shl $maskBits) - 1) -shl (32 - $maskBits) }
        if (($ipNum -band $mask) -eq ($netNum -band $mask)) {
            return $true
        }
    }
    return $false
}

function Get-ShannonEntropy([string]$s) {
    if (-not $s) { return 0.0 }
    # Counts per char code in an int[]; a hashtable keyed per char is the slow part on a
    # tree with thousands of 32+ char tokens. Same arithmetic as before.
    $freq = [System.Collections.Generic.Dictionary[char, int]]::new()
    foreach ($c in $s.ToCharArray()) {
        $n = 0
        [void]$freq.TryGetValue($c, [ref]$n)
        $freq[$c] = $n + 1
    }
    $entropy = 0.0
    foreach ($count in $freq.Values) {
        $p = $count / $s.Length
        $entropy -= $p * [math]::Log($p, 2)
    }
    return $entropy
}

# Compiled once: the scan runs every pattern over every file of the exported tree, and the
# interpreted engine plus Get-Content made one scan ~10x slower on the CI runner.
$rxOpts = [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
foreach ($rule in $textRules) {
    $rule | Add-Member -NotePropertyName Regex -NotePropertyValue ([regex]::new($rule.pattern, $rxOpts))
}
$rxIp = [regex]::new('(?<![\w.-])\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}(?![\w.-])', $rxOpts)
# Keep the full token alphabet at the boundaries. Only a run with the accepted payload
# alphabet and padding shape can survive the hex/Base64 checks below.
$rxToken = [regex]::new('(?<![A-Za-z0-9+/=_-])(?>[A-Za-z0-9+]{32,}={0,2})(?![A-Za-z0-9+/=_-])', $rxOpts)
$rxHex = [regex]::new('^[0-9a-fA-F]{32,}$', $rxOpts)
$rxHost = [regex]::new('(?i)\b[a-zA-Z0-9_-]+(?:\.[a-zA-Z0-9_-]+)*\.(?:ru|local)\b', $rxOpts)
$rxEmail = [regex]::new('(?i)\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b', $rxOpts)
# A user name after /Users/, /home/ or <drive>:\Users\. A placeholder such as <user>, $HOME
# or %USERNAME% does not start with a name character and never matches.
$rxHome = [regex]::new('(?i)(?:(?<![A-Za-z0-9._-])/(?:Users|home)/|(?<![A-Za-z0-9])[A-Z]:(?:\\{1,2}|/{1,2})Users(?:\\{1,2}|/{1,2}))(?<name>[A-Za-z0-9_][A-Za-z0-9._-]*)', $rxOpts)
# The owner's workspace root: a drive letter, one or two slashes of either kind, then SD.
$rxOwnerRoot = [regex]::new('(?i)(?<![A-Za-z0-9])[A-Z]:(?:\\{1,2}|/{1,2})SD(?![A-Za-z0-9_-])', $rxOpts)
$rxOwnerRootSuffix = [regex]::new('(?i)SD', $rxOpts)
# Start the search at each slash. The lookarounds capture the same owner/name pairs,
# including adjacent pairs that share a component in a longer path or URL.
$rxSlug = [regex]::new('/(?<=(?<![A-Za-z0-9_.-])(?<owner>[A-Za-z0-9][A-Za-z0-9-]{0,38})/)(?=(?<name>[A-Za-z0-9._-]{1,100}))', $rxOpts)
$sha256 = [System.Security.Cryptography.SHA256]::Create()
$slugHashes = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)

# Character ranges of a Markdown file that sit under a "History" heading, up to the next
# heading of the same or a higher level. The README's History section may name the private
# game it came from (22.09 rule); nothing else may. Markdig, the CommonMark parser that ships
# with PowerShell 7 (ConvertFrom-Markdown), finds the headings: a heading-shaped line inside a
# fence, an indented code block, an HTML comment or a raw HTML block is not a heading, and
# indented ATX, Setext and closing-hash forms are. Only a top-level
# heading opens a History section; a heading at any depth closes one.
# Each heading as @(index, level, title, topLevel), in document order; a Setext heading starts
# where its paragraph starts.
function Get-MarkdownHeadings([string]$text) {
    $headings = [System.Collections.Generic.List[object]]::new()
    $doc = [Markdig.Markdown]::Parse($text)
    foreach ($h in [Markdig.Syntax.MarkdownObjectExtensions]::Descendants[Markdig.Syntax.HeadingBlock]($doc)) {
        $title = ''
        if ($h.Inline) {
            $title = -join @(foreach ($i in [Markdig.Syntax.MarkdownObjectExtensions]::Descendants($h.Inline)) {
                if ($i -is [Markdig.Syntax.Inlines.LiteralInline]) { $i.Content.ToString() }
                elseif ($i -is [Markdig.Syntax.Inlines.CodeInline]) { $i.Content }
            })
        }
        $headings.Add(@($h.Span.Start, $h.Level, $title.Trim(), ($h.Parent -is [Markdig.Syntax.MarkdownDocument])))
    }
    return , $headings
}

function Get-HistoryRanges([string]$text) {
    $ranges = [System.Collections.Generic.List[int[]]]::new()
    $open = $null
    foreach ($h in (Get-MarkdownHeadings $text)) {
        if ($open -and $h[1] -le $open[1]) {
            $ranges.Add(@($open[0], $h[0]))
            $open = $null
        }
        if (-not $open -and $h[3] -and $h[2] -match '^(?i)history$') {
            $open = @($h[0], $h[1])
        }
    }
    if ($open) { $ranges.Add(@($open[0], $text.Length)) }
    return , $ranges
}

# One exception list serves every rule class, keyed by rule name ('ipv4', 'hostname',
# 'email', or a marker name). An entry without `value` exempts the whole rule class in the
# matched file; an entry WITH `value` exempts only that exact matched text, so a fixture
# file stays guarded against every other literal of the same class - which is what keeps a
# real address from hiding inside a test that is allowed to carry a fake one.
function Test-ScanExempt {
    param(
        [Parameter(Mandatory = $true)][string]$RuleName,
        [Parameter(Mandatory = $true)][string]$RelPath,
        [string]$Value
    )
    foreach ($ex in $markerExceptions) {
        if ($ex.pattern -ne $RuleName) { continue }
        $glob = $ex.path.Replace('/', '\')
        $relWin = $RelPath.Replace('/', '\')
        if (-not ($relWin -like $glob -or $RelPath -like $ex.path)) { continue }
        if ($ex.PSObject.Properties.Name -contains 'value' -and $ex.value) {
            if ($ex.value -cne $Value) { continue }
        }
        return $true
    }
    return $false
}

$markerPatterns = @(
    @{ Name = 'agent-secrets'; Pattern = 'agent-secrets' },
    @{ Name = 'GH_TOKEN='; Pattern = 'GH_TOKEN=' },
    @{ Name = 'Authorization: Bearer'; Pattern = 'Authorization:\s*Bearer' },
    @{ Name = 'RSA PRIVATE KEY'; Pattern = 'BEGIN\s+RSA\s+PRIVATE\s+KEY' },
    @{ Name = 'OPENSSH PRIVATE KEY'; Pattern = 'BEGIN\s+OPENSSH\s+PRIVATE\s+KEY' },
    @{ Name = 'ssh root@'; Pattern = 'ssh\s+root@' },
    @{ Name = '.pem private key'; Pattern = '\b[a-zA-Z0-9_-]+\.pem\b' },
    @{ Name = 'id_rsa key'; Pattern = '\bid_rsa\b' }
)

foreach ($mp in $markerPatterns) { $mp.Regex = [regex]::new($mp.Pattern, $rxOpts) }
$rxAnyMarker = [regex]::new(($markerPatterns.Pattern -join '|'), $rxOpts)
$utf8Strict = [System.Text.UTF8Encoding]::new($false)

$findings = [System.Collections.Generic.List[string]]::new()
$Root = (Resolve-Path -LiteralPath $Root).ProviderPath
if ($TrackedOnly) {
    $prevEncoding = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    try { $listed = @(& git -C $Root -c core.quotepath=off ls-files) }
    finally { [Console]::OutputEncoding = $prevEncoding }
    if ($LASTEXITCODE -ne 0) {
        Write-Host ("::error::git ls-files failed under {0} (exit {1}); -TrackedOnly needs a git work tree." -f $Root, $LASTEXITCODE) -ForegroundColor Red
        exit 2
    }
    $allFiles = @(foreach ($relPath in $listed) {
        if (-not $relPath) { continue }
        $fullPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($Root, $relPath))
        if ([System.IO.File]::Exists($fullPath)) { $fullPath }
    })
}
else {
    $allFiles = @(foreach ($file in (Get-ChildItem -LiteralPath $Root -Recurse -File)) { $file.FullName })
}

foreach ($fullPath in $allFiles) {
    $rel = $fullPath.Substring($Root.Length).TrimStart('\', '/') -replace '\\', '/'
    if ($rel -match '^.git(/|$)') { continue }
    # The scanner's own config holds the exception values and hashes it applies; it is the
    # rule set, not a leak.
    if ($manifestFullPath -and $fullPath -eq $manifestFullPath) { continue }
    $content = [System.IO.File]::ReadAllText($fullPath, $utf8Strict)
    if ($content.Length -eq 0) { continue }

    # 1. IP check (ignore four-part version numbers written in prose)
    $ipMatches = $rxIp.Matches($content)
    foreach ($m in $ipMatches) {
        $ip = $m.Value
        $parsed = $null
        if ([System.Net.IPAddress]::TryParse($ip, [ref]$parsed)) {
            if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                $octets = $ip.Split('.')
                # If first octet is single digit and last octet is 0, check context for a version string
                if ([int]$octets[0] -lt 10 -and [int]$octets[3] -eq 0) {
                    if ($content -match ('build\s*\(' + [regex]::Escape($ip) + '\)')) { continue }
                }
                if (-not (Test-IpAllowed -ip $ip -cidrs $allowedCidrs)) {
                    if (-not (Test-ScanExempt -RuleName 'ipv4' -RelPath $rel -Value $ip)) {
                        $findings.Add(("[{0}] Forbidden IPv4 address found: {1}" -f $rel, $ip))
                    }
                }
            }
        }
    }

    # 2. Markers
    if ($rxAnyMarker.IsMatch($content)) {
        foreach ($mp in $markerPatterns) {
            if (-not $mp.Regex.IsMatch($content)) { continue }
            $isMarkerExempt = (Test-ScanExempt -RuleName $mp.Name -RelPath $rel) -or
                              (Test-ScanExempt -RuleName $mp.Pattern -RelPath $rel)
            if (-not $isMarkerExempt) {
                $findings.Add(("[{0}] Secret/marker string found: {1}" -f $rel, $mp.Name))
            }
        }
    }

    # 3. High-entropy literals (Hex and Base64 tokens length >= 32)
    foreach ($t in $rxToken.Matches($content)) {
        $val = $t.Value
        $isHex = $rxHex.IsMatch($val)
        $isB64 = [regex]::IsMatch($val, '\d') -and [regex]::IsMatch($val, '[A-Z]') -and [regex]::IsMatch($val, '[a-z]')
        if (-not ($isHex -or $isB64)) { continue }
        $entropy = Get-ShannonEntropy $val
        if ($entropy -lt 3.0) { continue }
        $isExempt = $false
        foreach ($entry in $scanAllowlist) {
            if ([regex]::IsMatch($val, '^' + $entry.pattern + '$')) {
                $isExempt = $true
                break
            }
        }
        if (-not $isExempt) {
            $findings.Add(("[{0}] High-entropy token found: {1}" -f $rel, $val))
        }
    }

    # 4. Hostnames (.ru, .local, internal suffixes)
    # The pattern needs a literal `.ru`/`.local`, so the backtracking regex only runs on files
    # that contain one of them.
    $hostMatches = if ($content.IndexOf('.ru', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or $content.IndexOf('.local', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $rxHost.Matches($content) } else { @() }
    foreach ($hm in $hostMatches) {
        if (Test-ScanExempt -RuleName 'hostname' -RelPath $rel -Value $hm.Value) { continue }
        $findings.Add(("[{0}] Forbidden hostname/domain suffix found: {1}" -f $rel, $hm.Value))
    }

    # 5. Personal data: email addresses
    if ([System.IO.Path]::GetFileName($fullPath) -ne 'LICENSE.md') {
        $emailMatches = if ($content.Contains('@')) { $rxEmail.Matches($content) } else { @() }
        foreach ($em in $emailMatches) {
            $email = $em.Value
            if ($email -match '(?i)^no-?reply@') { continue }
            if ($email -match '(?i)@(example\.com|example\.invalid)$') { continue }
            if ($email -match '(?i)noreply\.github\.com$') { continue }
            if ($email -ieq 'git@github.com') { continue }
            if (Test-ScanExempt -RuleName 'email' -RelPath $rel -Value $email) { continue }
            $findings.Add(("[{0}] Personal email address found: {1}" -f $rel, $email))
        }
    }

    # 6. Home directories with a real user name
    if ($content.IndexOf('Users', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or $content.Contains('/home/')) {
        foreach ($hm in $rxHome.Matches($content)) {
            $name = $hm.Groups['name'].Value
            if ($homePlaceholders.Contains($name)) { continue }
            if (Test-ScanExempt -RuleName 'home-path' -RelPath $rel -Value $hm.Value) { continue }
            $findings.Add(("[{0}] Home directory path found: {1}" -f $rel, $hm.Value))
        }
    }

    # 7. The owner's workspace root
    if ($rxOwnerRootSuffix.IsMatch($content)) {
        foreach ($om in $rxOwnerRoot.Matches($content)) {
            if (Test-ScanExempt -RuleName 'owner-path' -RelPath $rel -Value $om.Value) { continue }
            $findings.Add(("[{0}] Owner workspace path found: {1}" -f $rel, $om.Value))
        }
    }

    # 8. Private repository slugs outside a Markdown History section
    if ($privateRepoHashes.Count -gt 0 -and $content.Contains('/')) {
        $historyRanges = $null
        foreach ($sm in $rxSlug.Matches($content)) {
            $owner = $sm.Groups['owner'].Value
            $slug = "$owner/$($sm.Groups['name'].Value)".TrimEnd('.')
            if ($slug.EndsWith('.git', [System.StringComparison]::OrdinalIgnoreCase)) { $slug = $slug.Substring(0, $slug.Length - 4) }
            # The same path fragments recur across the tree. Cache only their hashes so
            # every occurrence still goes through its own History and exception checks.
            $slugHash = $null
            if (-not $slugHashes.TryGetValue($slug, [ref]$slugHash)) {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($slug.ToLowerInvariant())
                $slugHash = [System.Convert]::ToHexString($sha256.ComputeHash($bytes)).ToLowerInvariant()
                $slugHashes.Add($slug, $slugHash)
            }
            if (-not $privateRepoHashes.Contains($slugHash)) { continue }
            if ($rel -match '(?i)\.md$') {
                if ($null -eq $historyRanges) { $historyRanges = Get-HistoryRanges $content }
                $inHistory = $false
                $slugStart = $sm.Index - $owner.Length
                foreach ($r in $historyRanges) { if ($slugStart -ge $r[0] -and $slugStart -lt $r[1]) { $inHistory = $true; break } }
                if ($inHistory) { continue }
            }
            if (Test-ScanExempt -RuleName 'private-repo' -RelPath $rel -Value $slugHash) { continue }
            $findings.Add(("[{0}] Private repository slug found outside a History section: {1}" -f $rel, $slug))
        }
    }

    # 9. Publication text rules. Check each match so an allowed literal does not exempt its neighbors.
    foreach ($rule in $textRules) {
        foreach ($match in $rule.Regex.Matches($content)) {
            $value = $match.Value
            if ($rule.hashMatch) {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($value)
                $value = [System.Convert]::ToHexString($sha256.ComputeHash($bytes)).ToLowerInvariant()
            }
            if (Test-ScanExempt -RuleName $rule.name -RelPath $rel -Value $value) { continue }
            $findings.Add(("[{0}] Forbidden text ({1}): {2}" -f $rel, $rule.name, $match.Value))
        }
    }
}

if ($findings.Count -gt 0) {
    Write-Host ("::error::Publish scan found {0} issue(s):" -f $findings.Count) -ForegroundColor Red
    foreach ($f in $findings) {
        Write-Host ("  - {0}" -f $f) -ForegroundColor Red
    }
    exit 1
}

Write-Host ("::notice::Publish scan clean: 0 findings across {0} file(s)." -f $allFiles.Count) -ForegroundColor Green
exit 0
