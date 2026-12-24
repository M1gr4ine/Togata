param([string]$MediaFolder)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
if (!$MediaFolder) { $MediaFolder = Join-Path $repo 'artifacts/win3-media/publish' }
$appPath = (Resolve-Path (Join-Path $MediaFolder 'Togata.Media.exe')).Path
$ffmpeg = (Resolve-Path (Join-Path $MediaFolder 'ffmpeg.exe')).Path
$picture = (Resolve-Path (Join-Path $repo 'content/videos/dailydweebs.mp4')).Path
$work = Join-Path $repo '_work/win3'
New-Item -ItemType Directory -Path $work -Force | Out-Null
$sample = Join-Path $work ('offline-protocol-' + [guid]::NewGuid().ToString('N') + '.pcm')
$sidecar = $null
$diagnostics = $null
try {
& $ffmpeg -nostdin -loglevel error -y -ss 35 -t 5 -i $picture -vn -ac 1 -ar 16000 -f s16le $sample
if ($LASTEXITCODE) { throw 'Could not read existing clip sound.' }
$start = [System.Diagnostics.ProcessStartInfo]::new($appPath)
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
$start.RedirectStandardInput = $true
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$start.StandardInputEncoding = [System.Text.UTF8Encoding]::new($false)
$start.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
$start.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
$sidecar = [Diagnostics.Process]::Start($start)
$diagnostics = $sidecar.StandardError.ReadToEndAsync()
function Send($request) {
  $line = ConvertTo-Json -Compress -InputObject $request
  $sidecar.StandardInput.WriteLine($line)
  $sidecar.StandardInput.Flush()
}
function Receive {
  $line = $sidecar.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(45)).GetAwaiter().GetResult()
  if (-not $line) { throw 'Unexpected NDJSON EOF.' }
  ConvertFrom-Json $line -AsHashtable
}
  Send @{ id = 1; op = 'translate'; lines = @('Good morning, my friend.', 'The train arrives at noon.') }
  Send @{ id = 2; op = 'transcribe'; language = 'en'; pcm = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path $sample))) }
  Send @{ id = 3; op = 'listen'; language = 'auto'; pid = $PID }
  $replies = @{}
  while ($replies.Count -lt 3) {
    $message = Receive
    if ($message.Contains('id')) { $replies[[int]$message.id] = $message }
  }
  $replies.Values | ConvertTo-Json -Compress -Depth 5
  if ($replies[1].error -or $replies[1].result.lines.Count -ne 2 -or $replies[1].result.lines[0] -notmatch '[\u4e00-\u9fff]') { throw 'Translation failed.' }
  if ($replies[2].error -or $replies[2].result.language -ne 'en' -or -not $replies[2].result.Contains('text')) { throw 'Transcription failed.' }
  if ($replies[3].error) { throw 'Process loopback failed.' }
  Send @{ id = 4; op = 'stopListen' }
  Send @{ id = 5; op = 'unsupported' }
  $answers = @{}
  while ($answers.Count -lt 2) {
    $message = Receive
    if ($message.Contains('id')) { $answers[[int]$message.id] = $message }
  }
  if ($answers[4].error -or -not $answers[5].error) { throw 'Stop / protocol error path failed.' }
  $sidecar.StandardInput.Close()
  if (-not $sidecar.WaitForExit(12000) -or $sidecar.ExitCode -ne 0) { throw 'Sidecar did not cleanly exit on EOF.' }
  'PASS actual NDJSON concurrent translation / Whisper / WASAPI process activation / stop / error / EOF'
}
finally {
  if ($sidecar) {
    if (-not $sidecar.HasExited) { $sidecar.Kill($true); $sidecar.WaitForExit() }
    if ($diagnostics) { $diagnostics.GetAwaiter().GetResult() }
    $sidecar.Dispose()
  }
  if (Test-Path -LiteralPath $sample) { Remove-Item -LiteralPath $sample }
}
