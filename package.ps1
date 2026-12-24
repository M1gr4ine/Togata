# PowerShell 7. Build first, then package the selected Windows directory.
[CmdletBinding()]
param([ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9.-]*$')][string]$Folder = 'Togata')
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = $PSScriptRoot
$app = Join-Path $repo "outputs/$Folder"
$destination = Join-Path $repo 'outputs/Togata-Windows-x64'
$work = Join-Path $repo '_work/win3'
$bundle = 'Togata-Windows-x64.zip'
$dart = Join-Path $repo '.tools/flutter/bin/cache/dart-sdk/bin/dart.exe'
if (!(Test-Path -LiteralPath $dart)) { $dart = (Get-Command dart).Source }
$env:DART_SUPPRESS_ANALYTICS = 'true'
foreach ($path in @($app,$destination,$work)) {
    if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected linked folder: $path"
    }
}
New-Item -ItemType Directory -Path $work,$destination -Force | Out-Null
$staging = Join-Path $work ("bundle-" + [guid]::NewGuid().ToString('N') + '.zip')

function Get-BundleFiles([string]$folder) {
    foreach ($item in Get-ChildItem -LiteralPath $folder -Force) {
        if ($item.Name -in 'userdata','userdata.path') { continue }
        if ($item.Name -ieq 'Togata-MIT.txt') {
            throw "Legacy Togata license found in $folder. Build into a clean folder before packaging."
        }
        if ($item.Name -match '^(ggml.*\.bin|.*whisper.*\.dll|bergamot.*\.dll|NAudio\..*\.dll|.*\.enzh\..*\.(bin|spm)|translation-assets\.json|ffmpeg\.exe)$') {
            throw "Legacy media assets found in $folder. Build into a clean folder before packaging."
        }
        if ($item.Name -in 'library.json','library.lock','translation-api.dat') {
            throw 'Custom data directories must be outside the build folder before packaging.'
        }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Linked files cannot be distributed'
        }
        if ($item.PSIsContainer) { Get-BundleFiles $item.FullName }
        else { $item }
    }
}

if (!(Test-Path -LiteralPath (Join-Path $app 'licenses/Togata-GPL-3.0.txt') -PathType Leaf)) {
    throw 'The GPL-3.0 license is missing. Build the client before packaging.'
}
$files = Get-BundleFiles $app
$zip = [IO.Compression.ZipFile]::Open($staging, 'Create', [Text.Encoding]::UTF8)
try {
    foreach ($file in $files | Sort-Object FullName) {
        $entry = [IO.Path]::GetRelativePath($app, $file.FullName).Replace('\','/')
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
            $zip, $file.FullName, "Togata/$entry", [IO.Compression.CompressionLevel]::Optimal) | Out-Null
    }
} finally {
    $zip.Dispose()
}
& $dart "$PSScriptRoot/tool/package_check.dart" $staging $app
if ($LASTEXITCODE -ne 0) { throw "Bundle validation failed: $staging" }
$hash = (Get-FileHash -LiteralPath $staging -Algorithm SHA256).Hash.ToLowerInvariant()
$target = Join-Path $destination $bundle
[IO.File]::Move($staging, $target, $true)
Set-Content -LiteralPath "$destination/SHA256SUMS.txt" -Value "$hash  $bundle" -Encoding ascii
Get-Item -LiteralPath $target | Select-Object FullName,Length,@{Name='SHA256';Expression={$hash}}
