param([string]$MediaFolder)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (!$MediaFolder) { $MediaFolder = Join-Path $repo 'artifacts/win3-media/publish' }
$executable = (Resolve-Path -LiteralPath (Join-Path $MediaFolder 'Togata.Media.exe')).Path

& $executable --self-test
if ($LASTEXITCODE -ne 0) { throw "BT offline self-test failed ($LASTEXITCODE)." }

function Start-TestService {
  $options = [Diagnostics.ProcessStartInfo]::new($executable)
  $options.WorkingDirectory = Split-Path -Parent $executable
  $options.UseShellExecute = $false
  $options.CreateNoWindow = $true
  $options.RedirectStandardInput = $true
  $options.RedirectStandardOutput = $true
  $options.RedirectStandardError = $true
  $options.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
  $options.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
  $options.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
  return [Diagnostics.Process]::Start($options)
}
function Send-TestRequest($Process, $Request) {
  $Process.StandardInput.WriteLine((ConvertTo-Json -Compress -InputObject $Request))
  $Process.StandardInput.Flush()
}
function Read-TestReply($Process) {
  $line = $Process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(20)).GetAwaiter().GetResult()
  if (-not $line) { throw 'BT service closed stdout unexpectedly.' }
  return ConvertFrom-Json -InputObject $line -AsHashtable
}
function Close-TestService($Process, $Diagnostics) {
  if (-not $Process.HasExited) {
    $Process.StandardInput.Close()
    if (-not $Process.WaitForExit(12000)) { $Process.Kill($true); $Process.WaitForExit(); throw 'BT service did not exit.' }
  }
  $log = $Diagnostics.GetAwaiter().GetResult()
  if ($Process.ExitCode -ne 0) { throw "BT service failed ($($Process.ExitCode)): $log" }
  $Process.Dispose()
}

$service = Start-TestService
$logTask = $service.StandardError.ReadToEndAsync()
try {
  $removed = @('translate', 'transcribe', 'listen', 'stopListen', 'prepareAudio', 'readAudio', 'cancelAudio')
  $id = 0
  foreach ($operation in $removed) { $id++; Send-TestRequest $service @{ id = $id; op = $operation } }
  Send-TestRequest $service @{ id = 8; op = 'btStats'; stream = 'missing' }
  Send-TestRequest $service @{ id = 9; op = 'btClose'; stream = 'missing' }
  Send-TestRequest $service @{ id = 10; op = 'cancel'; request = 9999 }
  Send-TestRequest $service @{ id = 11; op = 'btOpen'; metadata = '' }
  $replies = @{}
  while ($replies.Count -lt 11) {
    $reply = Read-TestReply $service
    if (-not $reply.ContainsKey('id') -or $replies.ContainsKey([int]$reply.id)) { throw 'Invalid or duplicate protocol reply.' }
    $replies[[int]$reply.id] = $reply
  }
  for ($i = 1; $i -le $removed.Count; $i++) {
    if ($replies[$i].error -ne '不支持的媒体操作。') { throw "Removed operation still accepted: $($removed[$i-1])" }
  }
  if (-not $replies[8].error -or $replies[9].error -or $replies[10].error -or -not $replies[11].error) {
    throw 'BT invalid handle, close, cancel or metadata validation failed.'
  }
  $service.StandardInput.WriteLine('{invalid-json')
  $bad = Read-TestReply $service
  if ($bad.id -ne 0 -or -not $bad.error) { throw 'Malformed request was not rejected.' }
  Send-TestRequest $service @{ id = 13; op = 'btRecent'; input = 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567' }
  $recent = Read-TestReply $service
  if ($recent.id -ne 13 -or $recent.error -or $recent.result.Count -ne 0) { throw 'Expected an empty probe cache.' }
  Send-TestRequest $service @{ id = 12; op = 'shutdown' }
  $shutdown = Read-TestReply $service
  if ($shutdown.id -ne 12 -or $shutdown.error) { throw 'Shutdown was not acknowledged.' }
} finally {
  Close-TestService $service $logTask
}

$service = Start-TestService
$logTask = $service.StandardError.ReadToEndAsync()
Close-TestService $service $logTask
Write-Output 'PASS BT protocol, removed operations, validation, cancellation, shutdown and EOF'
