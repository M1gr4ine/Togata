# PowerShell 7. Build and sign one release APK per ABI. No device operations.
[CmdletBinding()]
param([switch]$Offline)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$release = python "$root/tool/version.py"
if ($LASTEXITCODE) { throw 'Inconsistent Togata version.' }
$versionName, $versionCode = $release.Split('+')
$expectedName = [regex]::Escape($versionName)
$output = if ($versionName.Contains('-beta.')) { "$root/outputs/Beta" } else { "$root/outputs" }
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
      '-dDartObfuscation=false','-dTreeShakeIcons=true')
    if ($env:TOGATA_SYNC_ORIGIN) {
        $syncDefine = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("TOGATA_SYNC_ORIGIN=$env:TOGATA_SYNC_ORIGIN"))
        $assemble += "-dDartDefines=$syncDefine"
    }
    Invoke-BuildTool $flutter ($assemble + @('android_aot_bundle_release_android-arm64','android_aot_bundle_release_android-x64'))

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
    Copy-Item -LiteralPath 'build/android-aot/flutter_assets' -Destination "$stage/assets" -Recurse
    & "$root/tool/stage-content.ps1" -Destination "$stage/assets/content"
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
        # Keep Flutter's unstripped AOT output locally for debugging.
        Invoke-BuildTool $objcopy @('--strip-unneeded', "build/android-aot/$abi/app.so", "$stage/jni/$abi/libapp.so")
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
    $android = "$env:ANDROID_HOME/build-tools/35.0.0"
    foreach ($abi in $engines.Keys) {
        $unsigned = @(Get-ChildItem 'build/android-host/outputs/apk/release' -Filter "*-$abi-release-unsigned.apk" -File)
        if ($unsigned.Count -ne 1) { throw "Expected one unsigned APK for $abi." }
        $signed = Join-Path $stage "Togata-Android-$abi.apk"
        Invoke-BuildTool java @('-jar',"$android/lib/apksigner.jar",'sign','--ks',$keyStore,
            '--ks-pass',"file:$secret",'--v4-signing-enabled','false','--out',$signed,$unsigned[0].FullName)
        Invoke-BuildTool java @('-jar',"$android/lib/apksigner.jar",'verify',$signed)
        $manifest = & "$android/aapt2.exe" dump badging $signed
        if ($LASTEXITCODE -or !($manifest -match "^package: name='app\.togata' versionCode='$versionCode' versionName='$expectedName' ") -or
            !($manifest -match "^launchable-activity: name='app\.togata\.next\.MainActivity'")) {
            throw "Unexpected Android package or launcher in $signed."
        }
        $zip = [IO.Compression.ZipFile]::OpenRead($signed)
        try {
            $actualAbis = @($zip.Entries | Where-Object { $_.FullName -match '^lib/([^/]+)/[^/]+\.so$' } |
                ForEach-Object { $_.FullName.Split('/')[1] } | Sort-Object -Unique)
            if ($actualAbis.Count -ne 1 -or $actualAbis[0] -ne $abi) { throw "Unexpected native ABIs in $signed." }
            $libraries = @('libtogata_core.so','libapp.so','libflutter.so') + @($mpvLock.abis[$abi].libraries.Keys)
            foreach ($name in $libraries) {
                if (!$zip.GetEntry("lib/$abi/$name")) { throw "Missing $name in $signed." }
            }
            foreach ($path in @('assets/MPV-LICENSES.txt','assets/MPV-SOURCES.txt','assets/mpv.lock.json',
                'assets/content/discover.json','assets/content/stations/bt-features.json',
                'assets/content/series.json','assets/content/stations/bt-series.json',
                'assets/content/fonts/OFL.txt','assets/flutter_assets/AssetManifest.bin',
                'assets/flutter_assets/assets/SmileySans-Oblique.ttf',
                'assets/Togata-GPL-3.0.txt','assets/Rust-THIRD-PARTY-NOTICES.txt','assets/NOTICES.txt')) {
                if (!$zip.GetEntry($path)) { throw "Missing $path in $signed." }
            }
            foreach ($path in @('assets/content/fonts/SmileySans-Oblique.ttf')) {
                if ($zip.GetEntry($path)) { throw "Unexpected $path in $signed." }
            }
        } finally { $zip.Dispose() }
    }
    New-Item -Type Directory -Force -Path $output | Out-Null
    foreach ($abi in $engines.Keys) {
        $result = Join-Path $output "Togata-Android-$abi.apk"
        Copy-Item -LiteralPath "$stage/Togata-Android-$abi.apk" -Destination $result -Force
        Get-FileHash -LiteralPath $result | Format-List
    }
} finally { Pop-Location }
