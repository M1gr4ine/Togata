# Compile the same Rust FFI used by the Apple runners. No Gradle, signing or packaging here.
[CmdletBinding()]
param([switch]$Offline)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$root = Split-Path $PSScriptRoot
$ndk = if ($env:ANDROID_NDK_ROOT) { $env:ANDROID_NDK_ROOT } else { "$root/.tools/android-ndk-r30" }
$bin = (Resolve-Path "$ndk/toolchains/llvm/prebuilt/windows-x86_64/bin").Path
$env:Path = "$bin;$env:Path"
if ($Offline) { $env:CARGO_NET_OFFLINE = 'true' }
$stage = "$root/build/mobile"
$cache = "$root/artifacts/android-core"
$manifest = "$root/stream/core/Cargo.toml"
$targets = @{'arm64-v8a'='aarch64-linux-android'; 'x86_64'='x86_64-linux-android'}
foreach ($abi in $targets.Keys) {
    $target = $targets[$abi]
    $key = $target.Replace('-','_')
    Set-Item -Path "Env:CC_$key" -Value "$bin\clang.exe"
    Set-Item -Path "Env:AR_$key" -Value "$bin\llvm-ar.exe"
    Set-Item -Path "Env:CFLAGS_$key" -Value "--target=${target}26"
    Set-Item -Path "Env:CARGO_TARGET_$($key.ToUpperInvariant())_LINKER" -Value "$bin\clang.exe"
    Set-Item -Path "Env:CARGO_TARGET_$($key.ToUpperInvariant())_RUSTFLAGS" -Value "-C link-arg=--target=${target}26 -C link-arg=-Wl,-z,max-page-size=16384"
    cargo rustc --locked --release --lib --manifest-path $manifest --target $target --target-dir $cache --crate-type cdylib
    New-Item -ItemType Directory -Force -Path "$stage/jni/$abi" | Out-Null
    & "$bin/llvm-strip.exe" --strip-unneeded -o "$stage/jni/$abi/libtogata_core.so" "$cache/$target/release/libtogata_core.so"
}
New-Item -ItemType Directory -Force -Path "$stage/assets" | Out-Null
python "$PSScriptRoot/rust_notices.py" "$stage/assets/Rust-THIRD-PARTY-NOTICES.txt" aarch64-linux-android core
