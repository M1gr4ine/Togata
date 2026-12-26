@echo off
setlocal
if not defined VCToolsInstallDir (
    if defined TOGATA_VC_SETUP (
        call "%TOGATA_VC_SETUP%"
    ) else if exist "E:\DevTools\msvc\setup_x64.bat" (
        call "E:\DevTools\msvc\setup_x64.bat"
    ) else (
        echo Please use an x64 Developer PowerShell or set TOGATA_VC_SETUP to your x64 setup script.
        exit /b 1
    )
)
if not defined FLUTTER_ROOT exit /b 1
if "%~1" == "" exit /b 1
if "%~2" == "" exit /b 1
set "ENGINE=%FLUTTER_ROOT%\bin\cache\artifacts\engine\windows-x64-release"
pushd "%~dp0"
rc.exe /nologo /fo "%~1\app.res" app.rc
if errorlevel 1 exit /b 1
cl.exe /nologo /O2 /MT /W4 /EHsc /std:c++17 /utf-8 /D_WIN32_WINNT=0x0A00 /I"%ENGINE%" runner.cpp /Fo"%~1\runner.obj" /Fe"%~2\Togata.exe" /link /SUBSYSTEM:WINDOWS /IMPLIB:"%~1\runner.lib" /DYNAMICBASE /NXCOMPAT "%~1\app.res" "%ENGINE%\flutter_windows.dll.lib" user32.lib gdi32.lib dwmapi.lib ole32.lib comctl32.lib comdlg32.lib shell32.lib crypt32.lib iphlpapi.lib
if errorlevel 1 exit /b 1
popd
