# PowerShell 7, Flutter stable Windows x64, x64 MSVC, Rust MSVC and Python 3.
[CmdletBinding()]
param(
    [switch]$Offline,
    [switch]$ClientOnly,
    [switch]$SkipClient,
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9.-]*$')][string]$Folder = 'Togata'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($ClientOnly -and $SkipClient) { throw 'Select at least one component.' }
$root = $PSScriptRoot
$release = python "$root/tool/version.py"
if ($LASTEXITCODE) { throw 'Inconsistent Togata version.' }
if ($release.Contains('-beta.') -and !$PSBoundParameters.ContainsKey('Folder')) { $Folder = 'Togata-Beta' }
. "$root/windows/bundle.ps1"
$stage = Join-Path $root 'artifacts/win3-runner'
$destination = Join-Path $root "outputs/$Folder"
foreach ($path in @("$root/outputs",$stage,$destination)) {
    if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing a linked output path $path"
    }
}
if (Test-Path -LiteralPath $destination) { Get-WindowsBundleFiles $destination | Out-Null }
if ($ClientOnly -or $SkipClient) { Assert-WindowsComponents $destination }
New-Item -Force -ItemType Directory -Path $stage,$destination | Out-Null

function Run([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command exited with $LASTEXITCODE" }
}

Push-Location $PSScriptRoot
try {
    $env:CI = 'true'
    $env:DART_SUPPRESS_ANALYTICS = 'true'
    $env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
    $env:PUB_CACHE = Join-Path $root '.tools/pub-cache'
    if (Test-Path "$root/.tools/flutter/bin/flutter.bat") {
        $env:FLUTTER_ROOT = Join-Path $root '.tools/flutter'
    } elseif (!$env:FLUTTER_ROOT) {
        $env:FLUTTER_ROOT = Split-Path (Split-Path (Get-Command flutter.bat).Source)
    }
    $flutter = Join-Path $env:FLUTTER_ROOT 'bin/flutter.bat'
    $licenses = Join-Path $destination 'licenses'
    New-Item -Force -ItemType Directory -Path $licenses | Out-Null
    if (!$SkipClient) {
        & ./prepare.ps1
        $pub = @('--no-version-check','pub','get','--enforce-lockfile')
        if ($Offline) { $pub += '--offline' }
        Run $flutter $pub
        $assemble = @('--no-version-check','assemble','--output=build/win',
            '-dTargetFile=lib/main.dart','-dTargetPlatform=windows-x64','-dBuildMode=release',
            '-dDartObfuscation=false','-dTreeShakeIcons=true')
        if ($env:TOGATA_SYNC_ORIGIN) {
            $syncDefine = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("TOGATA_SYNC_ORIGIN=$env:TOGATA_SYNC_ORIGIN"))
            $assemble += "-dDartDefines=$syncDefine"
        }
        Run $flutter ($assemble + 'release_bundle_windows-x64_assets')
        Run './windows/compile.cmd' @($stage,$destination)
        $runner = 'windows/flutter/ephemeral'
        $data = Join-Path $destination 'data'
        New-Item -Force -Type Directory $data | Out-Null
        Copy-Item "$runner/flutter_windows.dll" $destination
        Copy-Item "$runner/icudtl.dat",'build/win/windows/app.so' $data
        Copy-Item 'build/win/flutter_assets' -Destination $data -Recurse -Force
        $mpv = Join-Path $root 'native/win-x64/libmpv-2.dll'
        if (!$Offline) { & "$root/tool/engine-prepare.ps1" -WithFfmpeg }
        if ((Get-FileHash $mpv).Hash -ne 'F31F0AE14866A4E10D07804F23A95859FB29732C3498DA2244B3EE33CE686A04') {
            throw 'Run ./tool/engine-prepare.ps1 to restore the pinned libmpv.'
        }
        Copy-Item $mpv $destination
        & "$root/tool/stage-content.ps1" -Destination "$destination/content"
        foreach ($name in 'series.json','stations/bt-series.json') {
            if (!(Get-Item -LiteralPath "$destination/content/$name").Length) { throw "Empty catalog file $name" }
        }
        Copy-Item -LiteralPath "$root/native/win-x64/licenses/libmpv" -Destination $licenses -Recurse -Force
        Copy-Item "$root/LICENSE" "$licenses/Togata-GPL-3.0.txt"
        Copy-Item "$env:FLUTTER_ROOT/LICENSE" "$licenses/Flutter.txt"
        Copy-Item -LiteralPath '使用说明.md' -Destination $destination
    }
    if (!$ClientOnly) {
        $target = Join-Path $root 'artifacts/win3-stream'
        if ($Offline) { $env:CARGO_NET_OFFLINE='true' }
        Run './windows/stream.cmd' @($target)
        $core = Join-Path $root 'artifacts/windows-core'
        Run './windows/stream.cmd' @($core,'core')
        Run 'python' @('tool/rust_notices.py',"$stage/Rust-THIRD-PARTY-NOTICES.txt")
        Run 'python' @('tool/rust_notices.py',"$stage/Core-NOTICES.txt",'x86_64-pc-windows-msvc','core')
        $runtime = Join-Path $destination 'media'
        New-Item -Force -ItemType Directory -Path $runtime | Out-Null
        Copy-Item "$target/x86_64-pc-windows-msvc/release/togata-stream.exe" $destination
        Copy-Item "$core/x86_64-pc-windows-msvc/release/togata_core.dll" $runtime
        Copy-Item -LiteralPath "$stage/Rust-THIRD-PARTY-NOTICES.txt","$stage/Core-NOTICES.txt" -Destination $licenses
    }
    Get-WindowsBundleFiles $destination | Out-Null
    Assert-WindowsComponents $destination
    Write-Output "Windows output: $destination"
} finally {
    Pop-Location
}
