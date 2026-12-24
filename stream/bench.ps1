[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Exe,
    [Parameter(Mandatory)][string]$Samples,
    [ValidateRange(1, 40)][int]$Rounds = 5,
    [ValidateRange(0, 5000)][int]$HlsDelayMs = 220
)

$ErrorActionPreference = 'Stop'
$Exe = (Resolve-Path -LiteralPath $Exe).Path
$Samples = (Resolve-Path -LiteralPath $Samples).Path
$rangeLength = (Get-Item -LiteralPath (Join-Path $Samples 'range.mp4')).Length
if ($rangeLength -lt 8MB) { throw 'The MP4 fixture needs at least 8 MiB to test an uncached range.' }
$script:StreamBenchmarkId = 0

function Rpc($Worker, [hashtable]$Request) {
    $Request.id = ++$script:StreamBenchmarkId
    $Worker.StandardInput.WriteLine((ConvertTo-Json -InputObject $Request -Compress))
    do {
        $line = $Worker.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(30)).GetAwaiter().GetResult()
        if ($null -eq $line) { throw 'The streaming process exited before responding.' }
        $response = ConvertFrom-Json -InputObject $line
        if ($response.event -eq 'fault') { throw $response.error }
    } until ($response.id -eq $Request.id)
    if ($response.error) { throw $response.error }
    $response.result
}

function Source([string]$Op, [string]$Name, [string]$Kind) {
    @{ op=$Op; url="https://fixture.example/$Name"; target=0; kind=$Kind; mode='system' }
}

function Read-Bytes([uri]$Url, [long]$From = -1, [long]$To = -1) {
    $message = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $Url)
    try {
        if ($From -ge 0) { $message.Headers.Range = [Net.Http.Headers.RangeHeaderValue]::new($From, $To) }
        $answer = $client.SendAsync($message).GetAwaiter().GetResult()
        try {
            $null = $answer.EnsureSuccessStatusCode()
            return [long]$answer.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult().Length
        } finally { $answer.Dispose() }
    } finally { $message.Dispose() }
}

$results = [System.Collections.Generic.List[object]]::new()
$handler = [Net.Http.HttpClientHandler]::new()
$handler.UseProxy = $false
$client = [Net.Http.HttpClient]::new($handler)
$client.Timeout = [TimeSpan]::FromSeconds(30)
try {
    for ($round = 0; $round -le $Rounds; $round++) {
        $startInfo = [Diagnostics.ProcessStartInfo]::new($Exe)
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
        $startInfo.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
        foreach ($item in @('--fixture', $Samples, '--fixture-delay-ms', $HlsDelayMs.ToString())) { $startInfo.ArgumentList.Add($item) }
        $process = [Diagnostics.Process]::Start($startInfo)
        try {
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $probe = Rpc $process (Source 'check' 'stream.m3u8' 'hls')
            if (!$probe.measured) { throw 'The HLS fixture did not yield an actual video size.' }
            $probeMs = $timer.Elapsed.TotalMilliseconds
            $null = Rpc $process (Source 'warm' 'stream.m3u8' 'hls')
            $timer.Restart()
            $hls = Rpc $process (Source 'open' 'stream.m3u8' 'hls')
            $base = [uri]$hls.url
            $null = Read-Bytes $base
            $null = Read-Bytes ([uri]::new($base, '0.ts'))
            $openingHls = $timer.Elapsed.TotalMilliseconds
            $timer.Restart()
            $null = Rpc $process @{ op='seek'; stream=$hls.stream; seconds=36.375 }
            $null = Read-Bytes ([uri]::new($base, '18.ts'))
            $hlsSeek = $timer.Elapsed.TotalMilliseconds
            $null = Rpc $process @{ op='close'; stream=$hls.stream }

            $null = Rpc $process (Source 'warm' 'range.mp4' 'file')
            $timer.Restart()
            $file = Rpc $process (Source 'open' 'range.mp4' 'file')
            $null = Read-Bytes ([uri]$file.url) 0 262143
            $openingMp4 = $timer.Elapsed.TotalMilliseconds
            $timer.Restart()
            $jump = [long]($rangeLength * 0.66)
            $uncached = Read-Bytes ([uri]$file.url) $jump ($jump + 262143)
            if ($uncached -ne 262144) { throw 'The relay returned the wrong file range length.' }
            $mp4Seek = $timer.Elapsed.TotalMilliseconds
            $null = Rpc $process @{ op='close'; stream=$file.stream }
            $null = Rpc $process @{ op='shutdown' }
            if ($round -gt 0) {
                $results.Add([pscustomobject]@{ probe=$probeMs; hlsOpen=$openingHls; hlsJump=$hlsSeek; mp4Open=$openingMp4; mp4Jump=$mp4Seek })
            }
        } finally {
            $process.StandardInput.Close()
            if (!$process.WaitForExit(5000)) { $process.Kill(); $process.WaitForExit() }
            $process.Dispose()
        }
    }
} finally { $client.Dispose() }

$summary = foreach ($metric in @('probe', 'hlsOpen', 'hlsJump', 'mp4Open', 'mp4Jump')) {
    $ordered = @($results | ForEach-Object { $_.$metric } | Sort-Object)
    [pscustomobject]@{
        metric=$metric
        p50=[Math]::Round($ordered[[int][Math]::Ceiling($Rounds * 0.50) - 1], 2)
        p95=[Math]::Round($ordered[[int][Math]::Ceiling($Rounds * 0.95) - 1], 2)
    }
}
[pscustomobject]@{ unit='ms'; scope='relay-only; no libmpv decode'; rounds=$Rounds; summary=@($summary); samples=$results.ToArray() } |
    ConvertTo-Json -Depth 5
