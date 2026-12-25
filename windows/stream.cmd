@echo off
setlocal
if not defined VCToolsInstallDir (
    if defined TOGATA_VC_SETUP (
        call "%TOGATA_VC_SETUP%"
    ) else if exist "E:\DevTools\msvc\setup_x64.bat" (
        call "E:\DevTools\msvc\setup_x64.bat"
    )
)
set "fixture="
if /I "%~2"=="fixture" set "fixture=--features fixture"
set "CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUSTFLAGS=-C target-feature=+crt-static"
set "AWS_LC_SYS_PREBUILT_NASM=1"
if /I "%~2"=="core" (
    cargo rustc --release --locked --lib --crate-type cdylib --target x86_64-pc-windows-msvc --manifest-path "%~dp0..\stream\core\Cargo.toml" --target-dir "%~1"
    exit /b
)
cargo build --release --locked --target x86_64-pc-windows-msvc --manifest-path "%~dp0..\stream\Cargo.toml" --target-dir "%~1" %fixture%
