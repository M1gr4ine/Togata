[CmdletBinding()]
param(
    [string]$Ffmpeg,
    [string]$OutputRoot
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
if (!$Ffmpeg) { $Ffmpeg = Join-Path $repo '.tools/engine/ffmpeg/ffmpeg.exe' }
if (!$OutputRoot) { $OutputRoot = Join-Path $repo '_work/win3/seek-samples' }
$Ffmpeg = (Get-Command $Ffmpeg -CommandType Application -ErrorAction Stop).Source
$engine = Join-Path $OutputRoot 'artifacts/engine'
$samples = Join-Path $OutputRoot 'artifacts/seek/samples'
New-Item -ItemType Directory -Force $engine, $samples | Out-Null

function Encode {
    & $Ffmpeg -nostdin -hide_banner -loglevel error -y @args
    if ($LASTEXITCODE -ne 0) { throw "FFmpeg failed: $LASTEXITCODE" }
}

$h264 = Join-Path $engine '1080p-h264.mp4'
$hevc = Join-Path $engine '2160p-hevc10.mp4'

# Same visual generator, frame rate, GOP and codecs as the old sample builder.
# Only video is generated; both versions use these exact media files.
Encode -f lavfi -i 'testsrc2=size=1920x1080:rate=24' -an -t 8 -g 24 -movflags '+faststart' `
    -threads 6 -preset ultrafast '-c:v' libx264 -pix_fmt yuv420p -color_primaries bt709 `
    -color_trc bt709 -colorspace bt709 -crf 20 $h264
Encode -f lavfi -i 'testsrc2=size=3840x2160:rate=24' -an -t 8 -g 24 -movflags '+faststart' `
    -threads 6 -preset ultrafast '-c:v' libx265 -pix_fmt yuv420p10le -color_primaries bt2020 `
    -color_trc smpte2084 -colorspace bt2020nc '-tag:v' hvc1 -crf 22 `
    -x265-params 'log-level=error:pools=6:frame-threads=3' $hevc

Push-Location $samples
try {
    Encode -stream_loop 4 -i $hevc -map 0:v -an -c copy -movflags '+faststart' 'range.mp4'
    Encode -stream_loop 6 -i $h264 -map 0:v -an -c copy -f hls -hls_time 2 -hls_playlist_type vod `
        -hls_segment_filename '%d.ts' 'stream.m3u8'
    Encode -i $h264 -map 0:v -an '-c:v' libx264 -threads 4 -preset veryfast -g 96 -keyint_min 96 `
        -sc_threshold 0 -crf 20 -movflags '+faststart' 'long.mp4'
} finally {
    Pop-Location
}

[pscustomobject]@{
    BenchmarkWorkingDirectory = (Resolve-Path $OutputRoot).Path
    OriginFixtureDirectory = (Resolve-Path $samples).Path
    LocalHevc = (Resolve-Path $hevc).Path
    LocalLongGop = (Resolve-Path (Join-Path $samples 'long.mp4')).Path
}
