<#
.SYNOPSIS
    Downloads one published IP list and writes it as a tab-separated file for SQLBeat to load.

.DESCRIPTION
    Called by Weblogs.dbo.pr_ipLists_refresh through xp_cmdshell, once per list in
    Weblogs.dbo.dm_ipListSource. Prints one line: "OK <rows>" or "ERROR <message>".

    Formats:
      cidr     Any text, JSON or CSV file. Every IPv4 or IPv6 address or CIDR block in it is
               taken (Google, Bing, OpenAI, Perplexity, AWS, Oracle, DigitalOcean, Apple...).
               Output: cidr, ipVersion, rangeStartHex, rangeEndHex
      azure    Microsoft's weekly Service Tags file. -Url is its download page; the current file
               is found on it. Only the tag named by -Filter (default AzureCloud) is taken.
               Output as for cidr.
      iptoasn  The IPtoASN database (ip2asn-combined.tsv.gz).
               Output: rangeStartHex, rangeEndHex, asn, countryCode, description

    Addresses are written as 32 hex digits: IPv6 as is, IPv4 mapped into IPv6
    (::ffff:a.b.c.d), the same form as Weblogs.dbo.fn_ipToBinary.

    Works with Windows PowerShell 5.1 and PowerShell 7.

.EXAMPLE
    .\Get-IPList.ps1 -Url https://www.bing.com/toolbox/bingbot.json -OutFile C:\SQLBeat\iplists\bing.tsv
#>
param(
    [Parameter(Mandatory)] [string] $Url,
    [ValidateSet('cidr', 'azure', 'iptoasn')] [string] $Format = 'cidr',
    [Parameter(Mandatory)] [string] $OutFile,
    [string] $Filter = ''
)

$ErrorActionPreference = 'Stop'
$UserAgent = 'Mozilla/5.0 (compatible; SQLBeat/1.0; +https://www.sqlbeat.com)'

function Get-Bytes([string] $Address) {
    $client = New-Object System.Net.WebClient
    $client.Headers['User-Agent'] = $UserAgent
    try { return $client.DownloadData($Address) } finally { $client.Dispose() }
}

function Get-Text([string] $Address) {
    return [System.Text.Encoding]::UTF8.GetString((Get-Bytes $Address))
}

# 16 bytes for an address: IPv6 as is, IPv4 mapped into IPv6.
function Get-AddressBytes([System.Net.IPAddress] $Ip) {
    $bytes = $Ip.GetAddressBytes()
    if ($bytes.Length -eq 4) {
        return [byte[]](0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255) + $bytes
    }
    return $bytes
}

function ConvertTo-Hex([byte[]] $Bytes) {
    return ([System.BitConverter]::ToString($Bytes)).Replace('-', '')
}

# A strict IPv4 address: four decimal octets. (IPAddress.TryParse also accepts forms like "1.0".)
$ipv4Pattern = '^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$'

# One output row for an address or CIDR block, or $null if it isn't one.
function Get-RangeRow([string] $Token) {
    $parts = $Token.Split('/')
    if ($parts.Count -gt 2) { return $null }
    $addressText = $parts[0]
    $isV6 = $addressText.Contains(':')
    if ($isV6) {
        if (($addressText.ToCharArray() | Where-Object { $_ -eq ':' }).Count -lt 2) { return $null }
    }
    elseif ($addressText -notmatch $ipv4Pattern) { return $null }

    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($addressText, [ref] $ip)) { return $null }
    if ($isV6 -ne ($ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6)) { return $null }

    $maxPrefix = if ($isV6) { 128 } else { 32 }
    $prefix = $maxPrefix
    if ($parts.Count -eq 2) {
        if ($parts[1] -notmatch '^\d{1,3}$') { return $null }
        $prefix = [int] $parts[1]
        if ($prefix -gt $maxPrefix) { return $null }
    }
    $bits = if ($isV6) { $prefix } else { $prefix + 96 }

    $bytes = Get-AddressBytes $ip
    $start = New-Object byte[] 16
    $end = New-Object byte[] 16
    for ($i = 0; $i -lt 16; $i++) {
        $n = [Math]::Max(0, [Math]::Min(8, $bits - 8 * $i))
        $mask = (0xFF -shl (8 - $n)) -band 0xFF
        $start[$i] = [byte] ($bytes[$i] -band $mask)
        $end[$i] = [byte] ($bytes[$i] -bor (0xFF -bxor $mask))
    }
    $version = if ($isV6) { 6 } else { 4 }
    return "$($ip.ToString())/$prefix`t$version`t$(ConvertTo-Hex $start)`t$(ConvertTo-Hex $end)"
}

# Every address or CIDR block found in a piece of text, as output rows, without duplicates.
function Get-RangeRows([string] $Text) {
    $seen = @{}
    foreach ($token in ($Text -split '[\s",;''<>()\[\]{}=]+')) {
        if ($token.Length -lt 2 -or $token -notmatch '^[0-9A-Fa-f:.]+(/\d{1,3})?$') { continue }
        $row = Get-RangeRow $token
        if ($row -and -not $seen.ContainsKey($row)) { $seen[$row] = $true; $row }
    }
}

try {
    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 -bor [System.Net.SecurityProtocolType]::Tls13
    }
    catch {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    }

    $folder = Split-Path -Parent $OutFile
    if ($folder -and -not (Test-Path $folder)) { New-Item -ItemType Directory -Force -Path $folder | Out-Null }

    switch ($Format) {
        'cidr' {
            $rows = @(Get-RangeRows (Get-Text $Url))
        }
        'azure' {
            $tag = if ($Filter) { $Filter } else { 'AzureCloud' }
            $pattern = 'https://download\.microsoft\.com/download/[^"''\s<>]+?ServiceTags_Public_\d+\.json'
            $page = Get-Text $Url
            $match = [regex]::Match($page, $pattern)
            if (-not $match.Success) {
                $page = Get-Text ($Url -replace 'details\.aspx', 'confirmation.aspx')
                $match = [regex]::Match($page, $pattern)
            }
            if (-not $match.Success) { throw "No Service Tags file link found on $Url" }
            # The file is several MB, over Windows PowerShell 5.1's ConvertFrom-Json limit, so the
            # tag's addressPrefixes array is found by searching the text instead.
            $text = Get-Text $match.Value
            $tagMatch = [regex]::Match($text, '"name"\s*:\s*"' + [regex]::Escape($tag) + '"')
            if (-not $tagMatch.Success) { throw "Service tag '$tag' not found in $($match.Value)" }
            $listStart = $text.IndexOf('[', $text.IndexOf('"addressPrefixes"', $tagMatch.Index))
            $listEnd = $text.IndexOf(']', $listStart)
            if ($listStart -lt 0 -or $listEnd -lt 0) { throw "No addressPrefixes for tag '$tag'" }
            $rows = @(Get-RangeRows $text.Substring($listStart, $listEnd - $listStart))
        }
        'iptoasn' {
            $compressed = New-Object System.IO.MemoryStream(, (Get-Bytes $Url))
            $gzip = New-Object System.IO.Compression.GZipStream($compressed, [System.IO.Compression.CompressionMode]::Decompress)
            $reader = New-Object System.IO.StreamReader($gzip, [System.Text.Encoding]::UTF8)
            $list = New-Object System.Collections.Generic.List[string]
            while ($null -ne ($line = $reader.ReadLine())) {
                $f = $line.Split("`t")
                if ($f.Count -lt 5) { continue }
                $first = $null; $last = $null
                if (-not [System.Net.IPAddress]::TryParse($f[0], [ref] $first)) { continue }
                if (-not [System.Net.IPAddress]::TryParse($f[1], [ref] $last)) { continue }
                $description = ($f[4] -replace '[\t\r\n]', ' ')
                if ($description.Length -gt 400) { $description = $description.Substring(0, 400) }
                $list.Add("$(ConvertTo-Hex (Get-AddressBytes $first))`t$(ConvertTo-Hex (Get-AddressBytes $last))`t$($f[2])`t$($f[3])`t$description")
            }
            $reader.Dispose()
            $rows = $list.ToArray()
        }
    }

    if (-not $rows -or $rows.Count -eq 0) { throw "No addresses found at $Url" }

    # LF line endings and UTF-8 without a BOM, as pr_ipLists_refresh's BULK INSERT expects.
    [System.IO.File]::WriteAllText($OutFile, (($rows -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    Write-Output "OK $($rows.Count)"
}
catch {
    Write-Output ("ERROR " + ($_.Exception.Message -replace '[\r\n]+', ' '))
    exit 1
}
