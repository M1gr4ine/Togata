# PowerShell 7. Exercises the same read-only preflight used by build and package.
[CmdletBinding()]
param([ValidatePattern('^[a-zA-Z0-9-]+$')][string]$WorkName = 'win3')
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. "$repo/windows/bundle.ps1"
$work = Join-Path $repo "_work/$WorkName"
$caseName = 'bundle-test-' + [guid]::NewGuid().ToString('N')
$folder = (New-Item -ItemType Directory -Path (Join-Path $work $caseName)).FullName

function Write-TestComponent([string]$Name, [string]$Base = $folder) {
    $path = Join-Path $Base $Name
    New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
    Set-Content -LiteralPath $path -Value 'fixture' -NoNewline
}

function Assert-RejectedComponent([string]$Name) {
    $directory = Join-Path $folder ([guid]::NewGuid().ToString('N'))
    $path = Join-Path $directory $Name
    Write-TestComponent $Name $directory
    Write-TestComponent 'userdata/library.json' $directory
    $rejected = $false
    try { Get-WindowsBundleFiles $directory | Out-Null }
    catch { $rejected = $_.Exception.Message -match 'legacy|custom data' }
    if (!$rejected -or (Get-Content -LiteralPath $path -Raw) -cne 'fixture' -or
        (Get-Content -LiteralPath "$directory/userdata/library.json" -Raw) -cne 'fixture') {
        throw "Unexpected preflight result for $Name"
    }
}

try {
    $components = $windowsComponents + @('content/discover.json','data/flutter_assets/assets/Eri.png','使用说明.md')
    foreach ($name in $components) { Write-TestComponent $name }
    Write-TestComponent 'userdata/library.json'
    Write-TestComponent 'userdata/media/other.dll'
    Write-TestComponent 'userdata.path'
    Assert-WindowsComponents $folder
    $files = Get-WindowsBundleFiles $folder | ForEach-Object {
        [IO.Path]::GetRelativePath($folder, $_.FullName).Replace('\','/')
    }
    if (Compare-Object -ReferenceObject $components -DifferenceObject $files -CaseSensitive) {
        throw 'The distribution includes profile files or omits a required component.'
    }
    Set-Content -LiteralPath "$folder/licenses/Core-NOTICES.txt" -Value '' -NoNewline
    $rejected = $false
    try { Assert-WindowsComponents $folder }
    catch { $rejected = $_.Exception.Message -like '*Core-NOTICES.txt*' }
    if (!$rejected) { throw 'Empty Rust notices were accepted.' }

    foreach ($name in @('media/Togata.Media.exe','media/unknown.txt','media/extra/other.dll',
            'licenses/torrent/LICENSE.MonoTorrent.txt','content/Togata-MIT.txt','content/other.dll',
            'content/custom/library.json','data/userdata/private.txt','other.exe')) {
        Assert-RejectedComponent $name
    }
    Write-Output 'Windows build and package preflight passed.'
} finally {
    $resolved = (Resolve-Path -LiteralPath $folder).Path
    if ($resolved -ne (Join-Path (Resolve-Path -LiteralPath $work).Path $caseName) -or
        ((Get-Item -LiteralPath $resolved).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Unexpected test directory.'
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
