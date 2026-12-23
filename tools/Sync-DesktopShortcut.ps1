# PowerShell 7 on Windows. Keep the shortcut pointing directly at a real build
# so a running instance continues to load its own DLLs, models and assets.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$AppDirectory,
    [string]$DesktopDirectory = [Environment]::GetFolderPath('DesktopDirectory')
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
if (!$DesktopDirectory) { throw 'The user desktop is unavailable.' }

$build=Get-Item -LiteralPath $AppDirectory
$exe=Get-Item -LiteralPath (Join-Path $build.FullName 'Togata.exe')
if ($build.LinkType -or $exe.LinkType -or $exe.VersionInfo.ProductName -ne 'Togata' -or
    !(Test-Path -LiteralPath (Join-Path $build.FullName 'Togata.dll') -PathType Leaf)) {
    throw "Not a Togata Windows build: $AppDirectory"
}

$path=Join-Path $DesktopDirectory 'Togata.lnk'
$shell=New-Object -ComObject WScript.Shell
$exists=Test-Path -LiteralPath $path
if ($exists -and ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw "Refusing to follow a filesystem link at $path"
}
$link=$shell.CreateShortcut($path)
if ($exists) {
    # Don't take over a shortcut that was repointed to a different app or checkout.
    $oldDir=[IO.Path]::GetDirectoryName($link.TargetPath)
    if (!$oldDir -or [IO.Path]::GetFileName($link.TargetPath) -ne 'Togata.exe' -or
        [IO.Path]::GetDirectoryName($oldDir) -ne $build.Parent.FullName) {
        throw "The existing shortcut targets a different installation: $path"
    }
} else {
    $link.Description='Togata 电影播放器'
}
$icon="$($exe.FullName),0"
function Test-TogataShortcut($item) {
    return $item.TargetPath -eq $exe.FullName -and $item.WorkingDirectory -eq $build.FullName -and $item.IconLocation -eq $icon
}
if (!(Test-TogataShortcut $link)) {
    # Edit only these fields, retaining arguments, hotkey and window style.
    $link.TargetPath=$exe.FullName
    $link.WorkingDirectory=$build.FullName
    $link.IconLocation=$icon
    $link.Save()
    if (!(Test-TogataShortcut ($shell.CreateShortcut($path)))) {
        throw "Could not verify the saved shortcut: $path"
    }
}
Write-Host "Togata desktop shortcut -> $($exe.FullName)"
