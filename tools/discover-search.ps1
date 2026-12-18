#requires -Version 7.6
# Check catalogue lookups via the app's actual MacCMS parser. No media probes.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$catalog = Get-Content (Join-Path $root 'content/discover.json') -Raw | ConvertFrom-Json
$rules = Get-Content (Join-Path $root 'content/sources.json') -Raw | ConvertFrom-Json
$library = Join-Path $root 'src/Togata.Providers/bin/Release/net10.0/Togata.Providers.dll'
Add-Type -Path $library
$http = [Net.Http.HttpClient]::new()
$http.Timeout = [TimeSpan]::FromSeconds(10)
$http.DefaultRequestHeaders.UserAgent.ParseAdd('Togata/0.1')
$providers = foreach ($rule in $rules) {
    if ($rule.name -notin '非凡资源','魔都资源','优质资源','360资源') { continue }
    $address = [uri]$rule.url
    if ($address.Scheme -ne 'https' -or $address.Host -notin 'api.ffzyapi.com','www.mdzyapi.com','api.yyzy-tv.vip','360zyzz.com') { continue }
    [pscustomobject]@{name=$rule.name; client=[Togata.Providers.MacCmsProvider]::new($http,$rule.url)}
}
if (-not $providers) { throw 'No supported sample providers in content/sources.json' }

function Get-FilmNameKey([string]$name) {
    $name.Normalize([Text.NormalizationForm]::FormKC) -replace '[^\p{L}\p{Nd}]', ''
}
$rows = [Collections.Generic.List[object]]::new()
try {
    $index = 0
    foreach ($entry in ($catalog | Select-Object -First 12)) {
        $matched = $false
        $attempts = [Collections.Generic.List[object]]::new()
        for ($i = 0; $i -lt [Math]::Min(2, $providers.Count); $i++) {
            $provider = $providers[($index + $i) % $providers.Count]
            $hits = 0
            $status = 'ok'
            try {
                $result = $provider.client.SearchAsync($entry.title, [Threading.CancellationToken]::None).GetAwaiter().GetResult()
                $hits = @($result | Where-Object {
                    (Get-FilmNameKey $_.Title) -eq (Get-FilmNameKey $entry.title) -and $_.Year -eq $entry.year
                }).Count
            } catch { $status = $_.Exception.GetBaseException().GetType().Name }
            $attempts.Add([ordered]@{provider=$provider.name; status=$status; exactMatches=$hits})
            Start-Sleep -Milliseconds 450
            if ($hits -gt 0) { $matched = $true; break }
        }
        $rows.Add([ordered]@{title=$entry.title; year=$entry.year; matched=$matched; attempts=$attempts})
        Write-Output "$($entry.title) $($entry.year) $matched"
        $index++
    }
} finally { $http.Dispose() }
$out = Join-Path $root 'artifacts/discover'
New-Item -ItemType Directory -Force -Path $out | Out-Null
[ordered]@{
    checkedUtc = [datetime]::UtcNow.ToString('o')
    parserSha256 = (Get-FileHash -LiteralPath $library -Algorithm SHA256).Hash
    checkedPlayback = $false
    total = $rows.Count
    matched = @($rows | Where-Object { $_.matched }).Count
    films = $rows
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $out 'search.json') -Encoding utf8
