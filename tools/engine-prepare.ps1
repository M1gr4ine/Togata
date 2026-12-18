# Optional network restore. Only replaces files whose hashes match the pinned build.
[CmdletBinding()]
param([switch]$WithFfmpeg)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = Split-Path $PSScriptRoot -Parent
$cache = Join-Path $root '.tools/engine'
$dest = Join-Path $root 'native/win-x64'
$base = 'https://github.com/zhongfly/mpv-winbuild/releases/download/2026-12-18-af46702b05'
New-Item -Path $dest,$cache -ItemType Directory -Force | Out-Null

function Restore-EngineBinary {
    param($Archive, $ArchiveHash, $Binary, $BinaryHash, $Directory)
    $installed = Join-Path $Directory $Binary
    if ((Test-Path -LiteralPath $installed) -and (Get-FileHash -LiteralPath $installed).Hash -eq $BinaryHash) {
        Get-FileHash -LiteralPath $installed
        return
    }
    $path = Join-Path $cache $Archive
    if (!(Test-Path -LiteralPath $path)) {
        Invoke-WebRequest -Uri "$base/$Archive" -OutFile $path -TimeoutSec 180 -UseBasicParsing
    }
    if ((Get-FileHash -LiteralPath $path).Hash -ne $ArchiveHash) { throw "Unexpected SHA-256 of $Archive" }
    $staging = Join-Path $cache 'unpack'
    New-Item -Path $staging,$Directory -ItemType Directory -Force | Out-Null
    tar.exe -xf $path -C $staging $Binary
    if ($LASTEXITCODE -ne 0) { throw "Could not extract $Archive. Use Windows tar with 7z support." }
    $file = Join-Path $staging $Binary
    if ((Get-FileHash -LiteralPath $file).Hash -ne $BinaryHash) { throw "Unexpected SHA-256 of $Binary" }
    Copy-Item -LiteralPath $file -Destination $installed
    Get-FileHash -LiteralPath $installed
}

Restore-EngineBinary 'mpv-dev-lgpl-x86_64-20261218-git-af46702b05.7z' '250c39f30a5d6ac61b0a962936dfe34661c867790eb5263b6a0d039b3afdb504' 'libmpv-2.dll' 'f31f0ae14866a4e10d07804f23a95859fb29732c3498da2244b3ee33ce686a04' $dest
if ($WithFfmpeg) {
    Restore-EngineBinary 'ffmpeg-x86_64-git-bd505dec2.7z' '1a8828184687eec8ee401dee65a416a9bd549dfc13733c9d900bc7560bf0d018' 'ffmpeg.exe' '483792a20fff2ddfe3b33901f64e7ade188aac612863e1d0345593395fbc62cb' (Join-Path $cache 'ffmpeg')
}
