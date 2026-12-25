# PowerShell 7. Build and sign a release APK. No device operations.
[CmdletBinding()]
param([switch]$Offline)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$tools = Join-Path $root '.tools/next-android'
$mediaCache = Join-Path $root '.tools/android'
$keyStore = Join-Path $mediaCache 'togata.p12'
$secret = Join-Path $mediaCache 'togata.pass'
if (!(Test-Path -LiteralPath $keyStore -PathType Leaf) -or !(Test-Path -LiteralPath $secret -PathType Leaf)) {
    throw 'Missing original Togata Android release signing identity in .tools/android.'
}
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
    Copy-Item -LiteralPath "$root/LICENSE" -Destination "$stage/assets/Togata-GPL-3.0.txt"
    Copy-Item -LiteralPath "$env:FLUTTER_ROOT/LICENSE" -Destination "$stage/assets/Flutter.txt"
    $lock = 'android/media.lock.json'
    Copy-Item -LiteralPath $lock -Destination "$stage/assets/media.lock.json"
    New-Item -ItemType Directory -Force -Path "$stage/media" | Out-Null
    $deps = Get-Content -Raw -LiteralPath $lock | ConvertFrom-Json -AsHashtable
    foreach ($name in $deps.Keys) {
        if ($name -notmatch '^[a-zA-Z0-9._-]+\.(aar|jar)$') { throw "Invalid dependency name: $name" }
        $file = Join-Path $mediaCache $name
        if (!(Test-Path -LiteralPath $file -PathType Leaf)) {
            if ($Offline) { throw "Missing cached dependency: $name" }
            Invoke-WebRequest -Uri $deps[$name].url -OutFile $file
        }
        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $deps[$name].sha256) {
            throw "Unexpected checksum: $name"
        }
        Copy-Item -LiteralPath $file -Destination "$stage/media"
    }
    $core = @('-NoProfile','-File',"$root/tool/build-android-core.ps1")
    if ($Offline) { $core += '-Offline' }
    Invoke-BuildTool pwsh $core
    & "$root/tool/prepare-android-mpv.ps1" -Stage $stage -Offline:$Offline
    $mpvLock = Get-Content -Raw -LiteralPath "$root/android/mpv.lock.json" | ConvertFrom-Json -AsHashtable
    $ndk = if ($env:ANDROID_NDK_ROOT) { $env:ANDROID_NDK_ROOT } else { "$root/.tools/android-ndk-r30" }
    $objcopy = "$ndk/toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-objcopy.exe"
    $engines = @{'arm64-v8a'='android-arm64-release'; 'x86_64'='android-x64-release'}
    foreach ($abi in $engines.Keys) {
        Copy-Item -LiteralPath "build/android-aot/$abi/app.so" -Destination "$stage/jni/$abi/libapp.so"
        $jar = "$env:FLUTTER_ROOT/bin/cache/artifacts/engine/$($engines[$abi])/flutter.jar"
        if (!(Test-Path -LiteralPath $jar)) { throw 'Run flutter precache --android before building.' }
        $archive = [IO.Compression.ZipFile]::OpenRead($jar)
        $native = "$stage/jni/$abi/libflutter.so"
        try {
            $engine = $archive.GetEntry("lib/$abi/libflutter.so")
            [IO.Compression.ZipFileExtensions]::ExtractToFile($engine, $native)
        } finally { $archive.Dispose() }
        Invoke-BuildTool $objcopy @('--strip-unneeded', $native)
    }
    $options = @('-p','android','--console','plain','--no-daemon','-Djava.net.useSystemProxies=true')
    if ($Offline) { $options += '--offline' }
    Invoke-BuildTool $gradle ($options + 'assembleRelease')
    $unsigned = Get-ChildItem 'build/android-host/outputs/apk/release' -Filter '*-unsigned.apk' -File
    if (@($unsigned).Count -ne 1) { throw 'Expected a single universal APK.' }
    $android = "$env:ANDROID_HOME/build-tools/35.0.0"
    $signed = "$stage/Togata-Android.apk"
    Invoke-BuildTool java @('-jar',"$android/lib/apksigner.jar",'sign','--ks',$keyStore,
        '--ks-pass',"file:$secret",'--v4-signing-enabled','false','--out',$signed,$unsigned.FullName)
    $apk = Get-Item -LiteralPath $signed
    Invoke-BuildTool java @('-jar',"$android/lib/apksigner.jar",'verify',$apk.FullName)
    $manifest = & "$android/aapt2.exe" dump badging $apk.FullName
    if ($LASTEXITCODE -or !($manifest -match "^package: name='app\.togata' versionCode='26' versionName='3\.1\.0' ") -or
        !($manifest -match "^launchable-activity: name='app.togata.next.MainActivity'")) {
        throw 'Unexpected Android package or launcher.'
    }
    $zip = [IO.Compression.ZipFile]::OpenRead($apk.FullName)
    try {
        foreach ($abi in $engines.Keys) {
            foreach ($name in $mpvLock.abis[$abi].libraries.Keys) {
                if (!$zip.GetEntry("lib/$abi/$name")) { throw "Missing $name ($abi) in APK." }
            }
        }
        foreach ($path in @('assets/MPV-LICENSES.txt','assets/MPV-SOURCES.txt','assets/mpv.lock.json',
            'assets/content/films.json','assets/content/stations/bt-features.json',
            'assets/content/videos/dailydweebs.mp4','assets/flutter_assets/AssetManifest.bin',
            'assets/Togata-GPL-3.0.txt','assets/Rust-THIRD-PARTY-NOTICES.txt','assets/NOTICES.txt',
            'lib/arm64-v8a/libtogata_core.so','lib/x86_64/libtogata_core.so',
            'lib/arm64-v8a/libapp.so','lib/arm64-v8a/libflutter.so',
            'lib/x86_64/libapp.so','lib/x86_64/libflutter.so')) {
            if (!$zip.GetEntry($path)) { throw "Missing $path in APK." }
        }
    } finally { $zip.Dispose() }
    New-Item -Type Directory -Force -Path "$root/outputs" | Out-Null
    $result = "$root/outputs/Togata-Android.apk"
    Copy-Item -LiteralPath $apk.FullName -Destination $result -Force
    Get-FileHash -LiteralPath $result | Format-List
} finally { Pop-Location }
