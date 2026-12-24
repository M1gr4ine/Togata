# PowerShell 7. Builds a side-by-side, debug-signed development APK without touching any phone.
[CmdletBinding()]
param([switch]$Offline)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$tools = Join-Path $root '.tools/next-android'
if (Test-Path "$root/.tools/flutter/bin/flutter.bat") {
    $env:FLUTTER_ROOT = "$root/.tools/flutter"
} elseif (!$env:FLUTTER_ROOT) {
    $env:FLUTTER_ROOT = Split-Path (Split-Path (Get-Command flutter.bat).Source)
}
$flutter = Join-Path $env:FLUTTER_ROOT 'bin/flutter.bat'
if (Test-Path "$tools/sdk/platforms/android-35/android.jar") { $env:ANDROID_HOME = "$tools/sdk" }
if (!$env:ANDROID_HOME) { $env:ANDROID_HOME = $env:ANDROID_SDK_ROOT }
if (!$env:ANDROID_HOME) { throw 'Set ANDROID_HOME to Android SDK 35.' }
$env:ANDROID_SDK_ROOT = $env:ANDROID_HOME
$env:ANDROID_USER_HOME = "$tools/android-user"
$env:GRADLE_USER_HOME = "$tools/gradle-cache"
if ($env:JAVA_HOME) { $env:JAVA_HOME = $env:JAVA_HOME.TrimEnd('\') }
$gradle = "$tools/gradle-8.11.1/bin/gradle.bat"
if (!(Test-Path $gradle)) { $gradle = (Get-Command gradle.bat).Source }
$env:CI = 'true'
$env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
$env:DART_SUPPRESS_ANALYTICS = 'true'
$env:PUB_CACHE = "$root/.tools/pub-cache"

function Invoke-BuildTool([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE) { throw "$Command exited with $LASTEXITCODE" }
}
Push-Location $PSScriptRoot
try {
    & ./prepare.ps1
    $pub = @('--no-version-check','pub','get','--enforce-lockfile')
    if ($Offline) { $pub += '--offline' }
    Invoke-BuildTool $flutter $pub
    $assemble = @('--no-version-check','assemble','--output=build/android-aot',
      '-dTargetFile=lib/main_android.dart','-dTargetPlatform=android','-dAndroidArchs=android-arm64 android-x64','-dMinSdkVersion=26','-dBuildMode=release',
      '-dDartObfuscation=false','-dTreeShakeIcons=true',
      'android_aot_bundle_release_android-arm64','android_aot_bundle_release_android-x64')
    Invoke-BuildTool $flutter $assemble

    $stage = Join-Path $PSScriptRoot 'build/mobile'
    if (Test-Path -LiteralPath $stage) {
        $existing = Get-Item -LiteralPath $stage
        if ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint -or
            $existing.FullName -ne [IO.Path]::GetFullPath($stage) -or
            (Get-Item -LiteralPath "$PSScriptRoot/build").Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Refusing to refresh a linked staging directory.'
        }
        Remove-Item -LiteralPath $existing.FullName -Force -Recurse
    }
    New-Item -ItemType Directory -Force -Path "$stage/assets","$stage/res/drawable-nodpi" | Out-Null
    Copy-Item -LiteralPath 'build/android-aot/flutter_assets',"$root/content" -Destination "$stage/assets" -Recurse
    Copy-Item -LiteralPath 'resources/Eri.png' -Destination "$stage/res/drawable-nodpi/eri.png"
    Copy-Item -LiteralPath "$root/LICENSE" -Destination "$stage/assets/Togata-MIT.txt"
    Copy-Item -LiteralPath "$env:FLUTTER_ROOT/LICENSE" -Destination "$stage/assets/Flutter.txt"
    # Use the exact release engines cached by Flutter. A build-tools-only SDK
    # has no NDK strip task, so strip the engine's debug symbols here when possible.
    $objcopy = (Get-Command llvm-objcopy.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)
    if (!$objcopy -and (Get-Command rustc.exe -ErrorAction SilentlyContinue)) {
        $candidate = Join-Path (Split-Path (rustc.exe --print target-libdir)) 'bin/rust-objcopy.exe'
        if (Test-Path -LiteralPath $candidate) { $objcopy = $candidate }
    }
    $engines = @{'arm64-v8a'='android-arm64-release'; 'x86_64'='android-x64-release'}
    foreach ($abi in $engines.Keys) {
        New-Item -ItemType Directory -Force -Path "$stage/jni/$abi" | Out-Null
        Copy-Item -LiteralPath "build/android-aot/$abi/app.so" -Destination "$stage/jni/$abi/libapp.so"
        $jar = "$env:FLUTTER_ROOT/bin/cache/artifacts/engine/$($engines[$abi])/flutter.jar"
        if (!(Test-Path -LiteralPath $jar)) { throw 'Run flutter precache --android before building.' }
        $archive = [IO.Compression.ZipFile]::OpenRead($jar)
        $native = "$stage/jni/$abi/libflutter.so"
        try {
            $engine = $archive.GetEntry("lib/$abi/libflutter.so")
            [IO.Compression.ZipFileExtensions]::ExtractToFile($engine, $native)
        } finally { $archive.Dispose() }
        if ($objcopy) { Invoke-BuildTool $objcopy @('--strip-unneeded', $native) }
    }
    $options = @('-p','platform/android','--console','plain','--no-daemon','-Djava.net.useSystemProxies=true')
    if ($Offline) { $options += '--offline' }
    Invoke-BuildTool $gradle ($options + 'assembleRelease')
    $apk = Get-ChildItem 'build/android-host/outputs/apk/release' -Filter '*.apk' -File
    if (@($apk).Count -ne 1) { throw 'Expected a single universal APK.' }
    $android = "$env:ANDROID_HOME/build-tools/35.0.0"
    Invoke-BuildTool java @('-jar',"$android/lib/apksigner.jar",'verify',$apk.FullName)
    $manifest = & "$android/aapt2.exe" dump badging $apk.FullName
    if ($LASTEXITCODE -or !($manifest -match "^package: name='app.togata.next' ") -or
        !($manifest -match "^launchable-activity: name='app.togata.next.MainActivity'")) {
        throw 'Unexpected Android package or launcher.'
    }
    $zip = [IO.Compression.ZipFile]::OpenRead($apk.FullName)
    try {
        foreach ($path in @('assets/content/films.json','assets/content/stations/bt-features.json',
            'assets/content/videos/dailydweebs.mp4','assets/flutter_assets/AssetManifest.bin',
            'lib/arm64-v8a/libapp.so','lib/arm64-v8a/libflutter.so',
            'lib/x86_64/libapp.so','lib/x86_64/libflutter.so')) {
            if (!$zip.GetEntry($path)) { throw "Missing $path in APK." }
        }
    } finally { $zip.Dispose() }
    New-Item -Type Directory -Force -Path "$root/outputs" | Out-Null
    $result = "$root/outputs/Togata-Next-Android.apk"
    Copy-Item -LiteralPath $apk.FullName -Destination $result -Force
    Get-FileHash -LiteralPath $result | Format-List
} finally { Pop-Location }
