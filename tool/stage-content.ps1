# Stage the Windows and Android catalog. Apple runners and offline tests use the originals.
param([Parameter(Mandatory)] [string]$Destination)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$source = Join-Path $root 'content'
$target = [IO.Path]::GetFullPath($Destination)
$relative = [IO.Path]::GetRelativePath($root, $target).Replace('\','/')
if ($relative -notmatch '^(outputs/[a-zA-Z0-9][a-zA-Z0-9.-]*|build/mobile/assets)/content$') {
    throw "Expected a Windows or Android build content directory: $target"
}
$ffmpeg = Join-Path $root '.tools/engine/ffmpeg/ffmpeg.exe'
if (!(Test-Path -LiteralPath $ffmpeg)) {
    $ffmpeg = Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
    if (!$ffmpeg) { throw 'Run ./tool/engine-prepare.ps1 -WithFfmpeg or install FFmpeg on PATH.' }
}

# An incremental Windows build can still have copies from the old bundle.
$omitted = @('fonts/SmileySans-Oblique.ttf', 'videos/dailydweebs.mp4')
for ($dir = $target; $dir -ne $root; $dir = Split-Path $dir) {
    if ((Test-Path -LiteralPath $dir) -and ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Linked build directory: $dir"
    }
}
if (Test-Path -LiteralPath $target) {
    if (Get-ChildItem -LiteralPath $target -Recurse -Force -Attributes ReparsePoint) { throw 'Linked content in build.' }
    foreach ($name in $omitted) {
        $path = Join-Path $target $name
        if (!(Test-Path -LiteralPath $path)) { continue }
        if (!(Test-Path -LiteralPath $path -PathType Leaf) -or
            (Get-FileHash -LiteralPath $path).Hash -ne (Get-FileHash -LiteralPath (Join-Path $source $name)).Hash) {
            throw "Modified file in build, use a new folder: $path"
        }
        Remove-Item -LiteralPath $path
    }
}

$films = Get-Content -LiteralPath "$source/films.json" -Raw | ConvertFrom-Json
$sample = $films | Where-Object { $_.sources.url -contains 'videos/dailydweebs.mp4' }
$remote = @($sample.sources | Where-Object url -NE 'videos/dailydweebs.mp4')
$official = $remote | Where-Object { $_.height -eq 1080 -and ([uri]$_.url).Host -eq 'video.blender.org' }
if (@($sample).Count -ne 1 -or @($official).Count -ne 1) { throw 'Check the bundled sample and its official 1080p stream.' }
$sample.sources = @($official) + @($remote | Where-Object url -NE $official.url)

# Keep catalog paths and offline artwork. Prefer the original whenever encoding makes a larger file.
$scale = "scale='if(gt(iw,ih),min(1280,iw),min(600,iw))':'if(gt(iw,ih),min(720,ih),min(900,ih))':force_original_aspect_ratio=decrease"
New-Item -ItemType Directory -Path $target -Force | Out-Null
foreach ($item in Get-ChildItem -LiteralPath $source -Recurse -Force) {
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked catalog resource: $item" }
    if ($item.PSIsContainer) { continue }
    $name = [IO.Path]::GetRelativePath($source, $item.FullName).Replace('\','/')
    if ($name -in $omitted -or $name -eq 'films.json') { continue }
    $path = Join-Path $target $name
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    if ($name -like 'images/*.jpg') {
        & $ffmpeg -hide_banner -loglevel error -nostdin -y -i $item.FullName -frames:v 1 -vf $scale -q:v 5 -update 1 $path
        if ($LASTEXITCODE) { throw "Could not compress $name" }
        if ((Get-Item -LiteralPath $path).Length -lt $item.Length) { continue }
    }
    Copy-Item -LiteralPath $item.FullName -Destination $path -Force
}
ConvertTo-Json -InputObject $films -Depth 32 -Compress | Set-Content -LiteralPath "$target/films.json" -Encoding utf8NoBOM
