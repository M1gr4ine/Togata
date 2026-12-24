param([string]$MediaFolder, [switch]$Mpv)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
if (!$MediaFolder) { $MediaFolder = Join-Path $repo 'artifacts/win3-media/publish' }
$executable = (Resolve-Path (Join-Path $MediaFolder 'Togata.Media.exe')).Path
$ffmpeg = (Resolve-Path (Join-Path $MediaFolder 'ffmpeg.exe')).Path
$work = Join-Path $repo '_work/win3'
New-Item -ItemType Directory -Path $work -Force | Out-Null
$root = Join-Path $work ('offline-audio-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
$fixture = Join-Path $root 'silence.mkv'
$sidecar = $null
$log = $null
try {
& $executable --self-test
if ($LASTEXITCODE) { throw 'BT offline checks failed.' }
& $ffmpeg -nostdin -loglevel error -y -f lavfi -i 'color=c=black:s=160x90:r=8:d=10' -f lavfi -i 'anullsrc=r=16000:cl=mono:d=10' -c:v libx264 -threads 1 -g 24 -c:a pcm_s16le $fixture
if ($LASTEXITCODE) { throw 'Failed to prepare silent fixture.' }
$start = [Diagnostics.ProcessStartInfo]::new($executable)
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
$start.RedirectStandardInput = $true
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
$start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
$start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
$sidecar = [Diagnostics.Process]::Start($start)
$log = $sidecar.StandardError.ReadToEndAsync()
function Send($request) {
  $sidecar.StandardInput.WriteLine((ConvertTo-Json -Compress -InputObject $request))
  $sidecar.StandardInput.Flush()
}
function Receive {
  $line = $sidecar.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(20)).GetAwaiter().GetResult()
  if (-not $line) { throw 'Unexpected NDJSON EOF.' }
  ConvertFrom-Json $line -AsHashtable
}
function Request($obj) { Send $obj; Receive }
if ($Mpv) {
  $native = (Resolve-Path (Join-Path $repo 'native/win-x64/libmpv-2.dll')).Path
  $mpvTest = @'
using System;
using System.Runtime.InteropServices;
public static class AheadMpv {
 [DllImport(@"NATIVE", CallingConvention=CallingConvention.Cdecl)] public static extern IntPtr mpv_create();
 [DllImport(@"NATIVE", CallingConvention=CallingConvention.Cdecl)] public static extern void mpv_terminate_destroy(IntPtr h);
 [DllImport(@"NATIVE", CallingConvention=CallingConvention.Cdecl)] public static extern int mpv_initialize(IntPtr h);
 [DllImport(@"NATIVE", CallingConvention=CallingConvention.Cdecl)] public static extern int mpv_set_option_string(IntPtr h,[MarshalAs(UnmanagedType.LPUTF8Str)]string k,[MarshalAs(UnmanagedType.LPUTF8Str)]string v);
 [DllImport(@"NATIVE", CallingConvention=CallingConvention.Cdecl)] public static extern IntPtr mpv_get_property_string(IntPtr h,[MarshalAs(UnmanagedType.LPUTF8Str)]string k);
 [DllImport(@"NATIVE", CallingConvention=CallingConvention.Cdecl)] public static extern int mpv_set_property_string(IntPtr h,[MarshalAs(UnmanagedType.LPUTF8Str)]string k,[MarshalAs(UnmanagedType.LPUTF8Str)]string v);
 [DllImport(@"NATIVE", CallingConvention=CallingConvention.Cdecl)] public static extern void mpv_free(IntPtr p);
 [DllImport(@"NATIVE", CallingConvention=CallingConvention.Cdecl)] private static extern int mpv_command(IntPtr h,IntPtr[] argv);
 public static void Command(IntPtr h, params string[] args) {
   var v=new IntPtr[args.Length+1];
   try { for(int i=0;i<args.Length;i++) v[i]=Marshal.StringToCoTaskMemUTF8(args[i]); int code=mpv_command(h,v); if(code<0)throw new Exception(args[0]+": "+code); }
   finally { foreach(var p in v) Marshal.FreeCoTaskMem(p); }
 }
 public static string Get(IntPtr h, string key) {
  var p=mpv_get_property_string(h,key);
  try { return Marshal.PtrToStringUTF8(p); } finally { if(p!=IntPtr.Zero)mpv_free(p); }
 }
}
'@
  Add-Type -TypeDefinition ($mpvTest.Replace('NATIVE', $native))
}
  $local = Request @{ id = 1; op = 'prepareAudio'; file = $fixture; start = 2.25; seconds = 2; audio = 1; language = 'en' }
  if ($local.error -or $local.result.pipe -or -not $local.result.job) { throw "prepare local failed: $($local.error)" }
  $decoded = Request @{ id = 2; op = 'readAudio'; job = $local.result.job }
  if ($decoded.error -or $decoded.result.seconds -ne 2 -or $decoded.result.segments.Count -ne 0) { throw "local offline PCM output incorrect: $($decoded | ConvertTo-Json -Compress -Depth 6)" }

  $rejected = Request @{ id = 3; op = 'prepareAudio'; file = 'https://127.0.0.1:9/never-open.mkv'; start = 2; seconds = 2; audio = 1; language = 'en' }
  if (-not $rejected.error) { throw 'External URL passed local preflight.' }
  $wrongTrack = Request @{ id = 4; op = 'prepareAudio'; file = $fixture; start = 2; seconds = 2; audio = 0; language = 'en' }
  $wrongTrackOut = Request @{ id = 5; op = 'readAudio'; job = $wrongTrack.result.job }
  if (-not $wrongTrackOut.error) { throw 'Non-audio stream was decoded.' }

  $cacheStart = if ($Mpv) { 1.25 } else { 7.25 }
  $cache = Request @{ id = 6; op = 'prepareAudio'; start = $cacheStart; seconds = 2; audio = 1; language = 'en'; format = 'mkv' }
  if ($cache.error -or -not $cache.result.pipe) { throw 'prepare cache failed.' }
  if ($Mpv) {
    $handle = [AheadMpv]::mpv_create()
    try {
      foreach ($option in @{'vo'='null'; 'ao'='null'; 'pause'='yes'; 'cache'='yes'; 'cache-pause'='no'; 'demuxer-seekable-cache'='yes'; 'cache-secs'='15'}.GetEnumerator()) {
        if ([AheadMpv]::mpv_set_option_string($handle, $option.Key, $option.Value) -lt 0) { throw "mpv config $($option.Key) failed" }
      }
      if ([AheadMpv]::mpv_initialize($handle) -lt 0) { throw 'mpv initialize failed' }
      [AheadMpv]::Command($handle,'loadfile',$fixture,'replace')
      $clock = [Diagnostics.Stopwatch]::StartNew()
      do {
        if ($clock.Elapsed.TotalSeconds -ge 7) { throw 'mpv did not fill local demux cache.' }
        Start-Sleep -Milliseconds 50
        $state = [AheadMpv]::Get($handle,'demuxer-cache-state')
      } while ($state -notmatch 'seekable-ranges')
      foreach ($setting in @{'ab-loop-count'='0';'ab-loop-a'='1.25';'ab-loop-b'='3.25'}.GetEnumerator()) {
        $null = [AheadMpv]::mpv_set_property_string($handle,$setting.Key,$setting.Value)
      }
      [AheadMpv]::Command($handle,'ab-loop-align-cache')
      $anchor=[double]::Parse([AheadMpv]::Get($handle,'ab-loop-a'),[Globalization.CultureInfo]::InvariantCulture)
      $null = [AheadMpv]::mpv_set_property_string($handle,'ab-loop-a','no')
      $null = [AheadMpv]::mpv_set_property_string($handle,'ab-loop-b','no')
      $null = [AheadMpv]::mpv_set_property_string($handle,'ab-loop-count','inf')
      Send @{ id = 7; op = 'readAudio'; job = $cache.result.job; anchor = $anchor }
      [AheadMpv]::Command($handle,'dump-cache','1.25','3.25',$cache.result.pipe)
      "PASS actual libmpv dump-cache, aligned at $anchor seconds"
    } finally { [AheadMpv]::mpv_terminate_destroy($handle) }
  } else {
    Send @{ id = 7; op = 'readAudio'; job = $cache.result.job; anchor = 6 }
    $name = $cache.result.pipe.Substring('\\.\pipe\'.Length)
    $writer = [IO.Pipes.NamedPipeClientStream]::new('.', $name, [IO.Pipes.PipeDirection]::Out)
    try {
      $writer.Connect(2000)
      $bytes = [IO.File]::ReadAllBytes($fixture)
      $writer.Write($bytes, 0, $bytes.Length)
    } finally { $writer.Dispose() }
  }
  $dumped = Receive
  if ($dumped.error -or $dumped.result.seconds -ne 2 -or $dumped.result.segments.Count -ne 0) { throw "cached PCM output incorrect: $($dumped | ConvertTo-Json -Compress -Depth 6)" }

  $unclaimed = Request @{ id = 8; op = 'prepareAudio'; start = 7; seconds = 2; audio = 1; language = 'en' }
  Send @{ id = 9; op = 'readAudio'; job = $unclaimed.result.job; anchor = 6 }
  Start-Sleep -Milliseconds 100
  Send @{ id = 10; op = 'cancel'; request = 9 }
  $cancelAnswers = @(Receive; Receive)
  if (-not ($cancelAnswers | Where-Object { $_.id -eq 9 -and $_.error -match '取消' })) { throw 'Active audio request was not cancelled.' }

  $sidecar.StandardInput.Close()
  if (-not $sidecar.WaitForExit(12000) -or $sidecar.ExitCode -ne 0) { throw 'Sidecar did not cleanly exit on EOF.' }
  'PASS offline FFmpeg path + selected track, named-pipe cache + timestamp alignment, invalid URL/track, cancellation and EOF'
} finally {
  if ($sidecar) {
    if (-not $sidecar.HasExited) { $sidecar.Kill($true); $sidecar.WaitForExit() }
    if ($log) { $log.GetAwaiter().GetResult() }
    $sidecar.Dispose()
  }
  $exactRoot = (Resolve-Path -LiteralPath $root).Path
  $exactWork = (Resolve-Path -LiteralPath $work).Path + [IO.Path]::DirectorySeparatorChar
  if ($exactRoot.StartsWith($exactWork, [StringComparison]::OrdinalIgnoreCase)) {
    Remove-Item -LiteralPath $exactRoot -Recurse -Force
  }
}
