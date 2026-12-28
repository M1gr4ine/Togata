# PowerShell 7. Build first, then package the selected Windows directory.
[CmdletBinding()]
param([ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9.-]*$')][string]$Folder = 'Togata')
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = $PSScriptRoot
$release = python "$repo/tool/version.py"
if ($LASTEXITCODE) { throw 'Inconsistent Togata version.' }
$beta = $release.Contains('-beta.')
if ($beta -and !$PSBoundParameters.ContainsKey('Folder')) { $Folder = 'Togata-Beta' }
. "$repo/windows/bundle.ps1"
$app = Join-Path $repo "outputs/$Folder"
$destination = if ($beta) { "$repo/outputs/Togata-Beta-Windows-x64" } else { "$repo/outputs/Togata-Windows-x64" }
$work = Join-Path $repo '_work/win3'
$bundle = 'Togata-Windows-x64.zip'
$dart = Join-Path $repo '.tools/flutter/bin/cache/dart-sdk/bin/dart.exe'
if (!(Test-Path -LiteralPath $dart)) { $dart = (Get-Command dart).Source }
$env:DART_SUPPRESS_ANALYTICS = 'true'
foreach ($path in @("$repo/outputs",$app,$destination,$work)) {
    if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected linked folder: $path"
    }
}
$files = Get-WindowsBundleFiles $app
Assert-WindowsComponents $app
New-Item -ItemType Directory -Path $work,$destination -Force | Out-Null
$staging = Join-Path $work ("bundle-" + [guid]::NewGuid().ToString('N') + '.zip')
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
