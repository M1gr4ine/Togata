@echo off
setlocal
if not defined VCToolsInstallDir (
    if defined TOGATA_VC_SETUP (
        call "%TOGATA_VC_SETUP%"
    ) else if exist "E:\DevTools\msvc\setup_x64.bat" (
        call "E:\DevTools\msvc\setup_x64.bat"
    )
)
pushd "%~dp0..\..\artifacts\win3-runner"
if errorlevel 1 exit /b 1
cl.exe /nologo /EHsc /std:c++20 /utf-8 /O2 /MT /W3 "%~dp0WindowCheck.cpp" /link /DYNAMICBASE /NXCOMPAT d3d11.lib user32.lib windowsapp.lib ole32.lib windowscodecs.lib psapi.lib
if errorlevel 1 exit /b 1
popd
