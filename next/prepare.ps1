[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$assets = Join-Path $PSScriptRoot 'assets'
New-Item -Force -Type Directory -Path $assets | Out-Null
Copy-Item -LiteralPath (Join-Path $root 'content/fonts/SmileySans-Oblique.ttf') -Destination $assets
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'resources/Eri.png') -Destination $assets
