#Requires -Version 7.0
# Verify and stage only the native libraries from the two upstream releases. No APK install.
[CmdletBinding()]
param([string]$Stage, [switch]$Offline)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$build = Join-Path $root 'build'
$stageRoot = if ($Stage) { [IO.Path]::GetFullPath($Stage, $root) } else { Join-Path $build 'mobile' }
if ($stageRoot -ne (Join-Path $build 'mobile')) {
    throw 'Android libmpv must be staged in the project build/mobile directory.'
}
$tools = Join-Path $root '.tools'
$cache = Join-Path $tools 'android-mpv'
$lockPath = Join-Path $root 'android/mpv.lock.json'
$lock = Get-Content -LiteralPath $lockPath -Raw | ConvertFrom-Json -AsHashtable
$notice = Join-Path $root 'android/src/main/assets/MPV-LICENSES.txt'
$sources = Join-Path $root 'android/src/main/assets/MPV-SOURCES.txt'
$machines = @{'arm64-v8a' = 183; 'x86_64' = 62}

foreach ($dir in @($tools, $cache, $build, $stageRoot, "$stageRoot/jni",
        "$stageRoot/jni/arm64-v8a", "$stageRoot/jni/x86_64", "$stageRoot/assets")) {
    if ((Test-Path -LiteralPath $dir) -and ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing a linked Android mpv directory: $dir"
    }
}
Get-Item -LiteralPath $notice,$sources | Out-Null
New-Item -ItemType Directory -Path $cache -Force | Out-Null

function Assert-Library([byte[]]$Bytes, [int]$Machine, [int]$PageBytes, [string]$Name) {
    if ($Bytes.Length -lt 64 -or [BitConverter]::ToUInt32($Bytes, 0) -ne 0x464c457f -or
        $Bytes[4] -ne 2 -or $Bytes[5] -ne 1 -or [BitConverter]::ToUInt16($Bytes, 16) -ne 3 -or
        [BitConverter]::ToUInt16($Bytes, 18) -ne $Machine) {
        throw "Unexpected Android ELF architecture or format: $Name"
    }

    $first = [BitConverter]::ToUInt64($Bytes, 32)
    $entrySize = [BitConverter]::ToUInt16($Bytes, 54)
    $count = [BitConverter]::ToUInt16($Bytes, 56)
    if ($entrySize -ne 56 -or $first -gt $Bytes.Length -or $entrySize * $count -gt $Bytes.Length - $first) {
        throw "Invalid program headers: $Name"
    }

    $loads = 0
    for ($index = 0; $index -lt $count; $index++) {
        $at = [int]$first + $index * $entrySize
        if ([BitConverter]::ToUInt32($Bytes, $at) -ne 1) { continue } # PT_LOAD

        $loads++
        $offset = [BitConverter]::ToUInt64($Bytes, $at + 8)
        $address = [BitConverter]::ToUInt64($Bytes, $at + 16)
        $alignment = [BitConverter]::ToUInt64($Bytes, $at + 48)
        if ($alignment -lt $PageBytes -or $offset % $PageBytes -ne $address % $PageBytes) {
            throw "Android ELF has a LOAD segment that is not 16 KiB aligned: $Name"
        }
    }
    if (!$loads) { throw "ELF has no LOAD segments: $Name" }
}

# Verify both archives and all chosen members before changing the staging directory.
$libraries = [Collections.Generic.List[object]]::new()
foreach ($abi in $machines.Keys) {
    $abiLock = $lock.abis[$abi]
    $archive = $abiLock.archive
    $archivePath = Join-Path $cache $archive.file
    if (!(Test-Path -LiteralPath $archivePath -PathType Leaf)) {
        if ($Offline) { throw "Missing Android libmpv cache: $archivePath" }

        $download = Join-Path $cache ([guid]::NewGuid().ToString('N') + '.download')
        try {
            Invoke-WebRequest -Uri $archive.url -OutFile $download
            if ((Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash -ne $archive.sha256) {
                throw "Android libmpv archive checksum mismatch: $abi"
            }
            [IO.File]::Move($download, $archivePath)
        } finally {
            [IO.File]::Delete($download)
        }
    }
    if ((Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash -ne $archive.sha256) {
        throw "Android libmpv archive checksum mismatch: $archivePath"
    }

    $zip = [IO.Compression.ZipFile]::OpenRead($archivePath)
    try {
        foreach ($name in $abiLock.libraries.Keys) {
            if ($name -notmatch '^lib[A-Za-z0-9_+-]+\.so$') { throw "Invalid Android library name: $name" }
            $path = "lib/$abi/$name"
            $entry = $zip.GetEntry($path)
            if (!$entry) { throw "Missing Android library in archive: $path" }

            $content = [IO.MemoryStream]::new()
            $stream = $entry.Open()
            try {
                $stream.CopyTo($content)
                $bytes = $content.ToArray()
            } finally {
                $stream.Dispose()
                $content.Dispose()
            }
            $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
            if ($hash -ne $abiLock.libraries[$name]) { throw "Android library checksum mismatch: $path" }
            Assert-Library $bytes $machines[$abi] $lock.elfPageBytes "$abi/$name"
            $libraries.Add(@{ abi = $abi; name = $name; bytes = $bytes })
        }
    } finally {
        $zip.Dispose()
    }
}

foreach ($item in $libraries) {
    $dir = Join-Path $stageRoot "jni/$($item.abi)"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $tmp = Join-Path $dir ([guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllBytes($tmp, $item.bytes)
        [IO.File]::Move($tmp, (Join-Path $dir $item.name), $true)
    } finally {
        [IO.File]::Delete($tmp)
    }
}
$assets = Join-Path $stageRoot 'assets'
New-Item -ItemType Directory -Path $assets -Force | Out-Null
Copy-Item -LiteralPath $lockPath -Destination $assets
Write-Output "Prepared $($libraries.Count) Android player libraries ($($lock.mpv), $($lock.release))."
