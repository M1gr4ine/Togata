# PowerShell 7, Flutter stable Windows x64, x64 MSVC, Rust MSVC and .NET 10.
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
$stage = Join-Path $root 'artifacts/win3-runner'
$destination = Join-Path $root "outputs/$Folder"
foreach ($path in @($stage,$destination)) {
    if ((Test-Path $path) -and ((Get-Item $path).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing a linked output path $path"
    }
    New-Item -Force -ItemType Directory -Path $path | Out-Null
}

function Run([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command exited with $LASTEXITCODE" }
}

Push-Location $PSScriptRoot
try {
    $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
    $env:DOTNET_NOLOGO = '1'
    $env:DOTNET_CLI_HOME = Join-Path $root '.tools/dotnet-home'
    $env:NUGET_PACKAGES = Join-Path $root '.tools/packages'
    if (Test-Path "$root/.tools/dotnet/dotnet.exe") {
        $env:DOTNET_ROOT = Join-Path $root '.tools/dotnet'
        $env:Path = "$env:DOTNET_ROOT;$env:Path"
    }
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
    if (!$SkipClient) {
        & ./prepare.ps1
        $pub = @('--no-version-check','pub','get','--enforce-lockfile')
        if ($Offline) { $pub += '--offline' }
        Run $flutter $pub
        # Flutter hardcodes <project>/windows/flutter/ephemeral even with --output.
        # Lend it the cached directory for assemble, leaving any existing project directory alone.
        $windows = Join-Path $root 'windows'
        $engineRoot = $windows
        if (!(Test-Path -LiteralPath $windows)) {
            $engineRoot = Join-Path $stage 'windows'
            [IO.Directory]::CreateDirectory($engineRoot).MoveTo($windows)
        }
        try {
            Run $flutter @('--no-version-check','assemble','--output=build/win',
                '-dTargetFile=lib/main.dart','-dTargetPlatform=windows-x64','-dBuildMode=release',
                '-dDartObfuscation=false','-dTreeShakeIcons=true','release_bundle_windows-x64_assets')
        } finally {
            if ($engineRoot -ne $windows) { [IO.Directory]::Move($windows, $engineRoot) }
        }
        Run './platform/windows/compile.cmd' @($stage,$destination)
        $runner = Join-Path $engineRoot 'flutter/ephemeral'
        $data = Join-Path $destination 'data'
        New-Item -Force -Type Directory $data | Out-Null
        Copy-Item "$runner/flutter_windows.dll" $destination
        Copy-Item "$runner/icudtl.dat",'build/win/windows/app.so' $data
        Copy-Item 'build/win/flutter_assets' -Destination $data -Recurse -Force
        $mpv = Join-Path $root 'native/win-x64/libmpv-2.dll'
        if (!$Offline) { & "$root/tool/engine-prepare.ps1" }
        if ((Get-FileHash $mpv).Hash -ne 'F31F0AE14866A4E10D07804F23A95859FB29732C3498DA2244B3EE33CE686A04') {
            throw 'Run ./tool/engine-prepare.ps1 to restore the pinned libmpv.'
        }
        Copy-Item $mpv $destination
        Copy-Item "$root/content","$root/native/win-x64/licenses" -Destination $destination -Recurse -Force
        Copy-Item "$root/LICENSE" "$destination/licenses/Togata-GPL-3.0.txt"
        Copy-Item "$env:FLUTTER_ROOT/LICENSE" "$destination/licenses/Flutter.txt"
        Copy-Item -LiteralPath '使用说明.md' -Destination $destination
    }
    if (!$ClientOnly) {
        $target = Join-Path $root 'artifacts/win3-stream'
        if ($Offline) { $env:CARGO_NET_OFFLINE='true' }
        Run './platform/windows/stream.cmd' @($target)
        Copy-Item "$target/x86_64-pc-windows-msvc/release/togata-stream.exe" $destination
        $runtime = Join-Path $destination 'media'
        $flags = @('publish','media/Togata.Media.csproj','-c','Release','-r','win-x64',
            '--self-contained','true','--artifacts-path',"$root/artifacts/win3-media",
            '-p:DebugType=embedded','-p:DebugSymbols=false','--nologo','-o',$runtime)
        if ($Offline) { $flags += @('--source',$env:NUGET_PACKAGES,'-p:NuGetAudit=false') }
        Run 'dotnet' $flags
        $licenses = Join-Path $destination 'licenses'
        New-Item -Force -ItemType Directory "$licenses/dotnet" | Out-Null
        $config = Get-Content -Raw "$runtime/Togata.Media.runtimeconfig.json" | ConvertFrom-Json
        $framework = $config.runtimeOptions.includedFrameworks | Where-Object name -eq 'Microsoft.NETCore.App'
        $pack = Join-Path $env:NUGET_PACKAGES "microsoft.netcore.app.runtime.win-x64/$($framework.version)"
        Copy-Item "$pack/LICENSE.TXT","$pack/THIRD-PARTY-NOTICES.TXT" "$licenses/dotnet"
        Run 'python' @('tool/rust_notices.py',"$licenses/Rust-THIRD-PARTY-NOTICES.txt")
        foreach ($file in @('Togata.exe','libmpv-2.dll','data/app.so','flutter_windows.dll',
                'togata-stream.exe','media/Togata.Media.exe','media/MonoTorrent.dll')) {
            if (!(Test-Path -LiteralPath (Join-Path $destination $file))) { throw "Missing $file" }
        }
    }
    Write-Output "Windows output: $destination"
} finally {
    Pop-Location
}
