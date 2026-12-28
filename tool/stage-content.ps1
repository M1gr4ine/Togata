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
# An incremental Windows build can still have copies from the old bundle.
$omitted = 'fonts/SmileySans-Oblique.ttf'
for ($dir = $target; $dir -ne $root; $dir = Split-Path $dir) {
    if ((Test-Path -LiteralPath $dir) -and ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Linked build directory: $dir"
    }
}
if (Test-Path -LiteralPath $target) {
    if (Get-ChildItem -LiteralPath $target -Recurse -Force -Attributes ReparsePoint) { throw 'Linked content in build.' }
    $font = Join-Path $target $omitted
    if (Test-Path -LiteralPath $font) {
        if (!(Test-Path -LiteralPath $font -PathType Leaf) -or
            (Get-FileHash -LiteralPath $font).Hash -ne (Get-FileHash -LiteralPath (Join-Path $source $omitted)).Hash) {
            throw "Modified file in build, use a new folder: $font"
        }
        Remove-Item -LiteralPath $font
    }
    # An incremental build must not put retired titles back in the next ZIP.
    $retired = @(
        'films.json', 'classics.json', 'commons.json', 'modern.json', 'videos/dailydweebs.mp4',
        'stations/nasa.json', 'stations/documentaries.json', 'stations/world.json',
        'stations/recent-archive.json', 'stations/recent-world.json', 'stations/recent-docs.json'
    )
    foreach ($file in Get-ChildItem -LiteralPath $target -File -Recurse) {
        $name = [IO.Path]::GetRelativePath($target, $file.FullName).Replace('\','/')
        if ($name -cin $retired -or
            $name -cmatch '^images/(?:(?:uhd|modern|classics|commons|stations)/)?[^/]+\.jpg$' -or
            $name -cmatch '^subtitles/(?:modern/)?[^/]+\.(?:vtt|srt)$') {
            Remove-Item -LiteralPath $file.FullName
        }
    }
}

New-Item -ItemType Directory -Path $target -Force | Out-Null
foreach ($item in Get-ChildItem -LiteralPath $source -Recurse -Force) {
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked catalog resource: $item" }
    if ($item.PSIsContainer) { continue }
    $name = [IO.Path]::GetRelativePath($source, $item.FullName).Replace('\','/')
    if ($name -eq $omitted) { continue }
    $path = Join-Path $target $name
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    Copy-Item -LiteralPath $item.FullName -Destination $path -Force
}
