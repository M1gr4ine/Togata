param([string]$Source = (Join-Path $PSScriptRoot '..\src\Togata.App\Assets\Project\Togata.png'))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing.Common
$Source = (Resolve-Path -LiteralPath $Source).Path
$iconPath = Join-Path ([System.IO.Path]::GetDirectoryName($Source)) 'Togata.ico'
$original = [System.Drawing.Image]::FromFile($Source)
$frames = [ordered]@{}
try {
    foreach ($side in 16,20,24,32,40,48,64,96,128,256) {
        $image = [System.Drawing.Bitmap]::new($side,$side,[System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $graphics = [System.Drawing.Graphics]::FromImage($image)
        $dest = [System.IO.MemoryStream]::new()
        try {
            $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
            $graphics.DrawImage($original,[System.Drawing.Rectangle]::new(0,0,$side,$side))
            $image.Save($dest,[System.Drawing.Imaging.ImageFormat]::Png)
            $frames[[string]$side] = $dest.ToArray()
        } finally {
            $dest.Dispose()
            $graphics.Dispose()
            $image.Dispose()
        }
    }
} finally { $original.Dispose() }
$writer = [System.IO.BinaryWriter]::new([System.IO.File]::Create($iconPath))
try {
    $writer.Write([UInt16]0)
    $writer.Write([UInt16]1)
    $writer.Write([UInt16]$frames.Count)
    $offset = 6 + 16 * $frames.Count
    foreach ($frame in $frames.GetEnumerator()) {
        $w = [byte]([int]$frame.Key % 256)
        $writer.Write([byte[]]@($w,$w,0,0))
        $writer.Write([UInt16]1)
        $writer.Write([UInt16]32)
        $writer.Write([UInt32]$frame.Value.Length)
        $writer.Write([UInt32]$offset)
        $offset += $frame.Value.Length
    }
    foreach ($bytes in $frames.Values) { $writer.Write([byte[]]$bytes) }
} finally { $writer.Dispose() }
Write-Output "ICO $($frames.Count) sizes | $iconPath"
