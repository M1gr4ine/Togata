$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$ffmpeg = Join-Path $root '.tools/engine/ffmpeg/ffmpeg.exe'
$fixtures = Join-Path $root 'artifacts/engine'
$folder = Join-Path $root 'artifacts/seek/samples'
New-Item -ItemType Directory -Path $folder -Force | Out-Null
function Invoke-SampleBuild {
    & $ffmpeg -nostdin -hide_banner -loglevel error -y @args
    if ($LASTEXITCODE -ne 0) { throw "ffmpeg exit code $LASTEXITCODE" }
}
Push-Location $folder
try {
    # Copy the original elementary streams. Longer timelines prevent all test targets fitting in mpv's read-ahead.
    Invoke-SampleBuild -stream_loop 4 -i (Join-Path $fixtures '2160p-hevc10.mp4') -map 0:v -map 0:a:0 -c copy -movflags '+faststart' 'range.mp4'
    Invoke-SampleBuild -stream_loop 6 -i (Join-Path $fixtures '1080p-h264.mp4') -map 0:v -map 0:a:0 -c copy -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_filename '%d.ts' 'stream.m3u8'
    Invoke-SampleBuild -i (Join-Path $fixtures '1080p-h264.mp4') -map 0:v -map 0:a:0 '-c:a' copy '-c:v' libx264 -threads 4 -preset veryfast -g 96 -keyint_min 96 -sc_threshold 0 -crf 20 -movflags '+faststart' 'long.mp4'
} finally { Pop-Location }
