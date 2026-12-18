[CmdletBinding()]
param([string]$Ffmpeg, [switch]$FallbackOnly)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if (!$Ffmpeg) { $Ffmpeg = Join-Path $root '.tools/engine/ffmpeg/ffmpeg.exe' }
if (!(Test-Path -LiteralPath $Ffmpeg)) { throw 'Specify -Ffmpeg or run engine-prepare.ps1 -WithFfmpeg first.' }
$out = Join-Path $root 'artifacts/engine'
New-Item -Path $out -ItemType Directory -Force | Out-Null
function Invoke-EngineEncoder {
    & $Ffmpeg -nostdin -hide_banner -loglevel error -y @args
    if ($LASTEXITCODE -ne 0) { throw "FFmpeg failed with $LASTEXITCODE" }
}
Push-Location $out
try {
    $sound = @('-f','lavfi','-i','sine=frequency=440:sample_rate=48000','-f','lavfi','-i','sine=frequency=660:sample_rate=48000','-map','0:v','-map','1:a','-map','2:a','-c:a','aac','-b:a','96k','-metadata:s:a:0','language=eng','-metadata:s:a:1','language=zho')
    $video = @('-t','8','-g','24','-movflags','+faststart','-threads','6','-preset','ultrafast')
    Invoke-EngineEncoder -f lavfi -i 'testsrc2=size=960x540:rate=24' -t 4 -g 24 -movflags '+faststart' -threads 3 -preset ultrafast '-c:v' libx264 -pix_fmt yuv444p10le -crf 22 'fallback-444p10.mp4'
    if ($FallbackOnly) { return }
    Invoke-EngineEncoder -f lavfi -i 'testsrc2=size=1920x1080:rate=24' @sound @video '-c:v' libx264 -pix_fmt yuv420p -color_primaries bt709 -color_trc bt709 -colorspace bt709 -crf 20 '1080p-h264.mp4'
    Invoke-EngineEncoder -f lavfi -i 'testsrc2=size=3840x2160:rate=24' @sound @video '-c:v' libx265 -pix_fmt yuv420p10le -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc '-tag:v' hvc1 -crf 22 -x265-params 'log-level=error:pools=6:frame-threads=3' '2160p-hevc10.mp4'
    Invoke-EngineEncoder -i '1080p-h264.mp4' -c copy -map 0:v -map 0:a:0 -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_filename 'segment%d.ts' 'stream.m3u8'
    @('1','00:00:00,000 --> 00:00:07,000','Togata','') | Set-Content -LiteralPath 'track.srt' -Encoding ASCII
    Get-ChildItem *.mp4,*.m3u8,*.ts,*.srt | Select-Object Name,Length
} finally {
    Pop-Location
}
