# Rebuild the public icon from the three path elements in the project SVG.
# This does not depend on an installed font or an interactive desktop.
$ErrorActionPreference='Stop'
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
$folder=Join-Path $PSScriptRoot '../src/Togata.App/Assets/Project'
[xml]$mark=Get-Content -LiteralPath (Join-Path $folder 'Togata.svg') -Raw
$design=[System.Windows.Media.DrawingVisual]::new()
$context=$design.RenderOpen()
try {
    $context.PushTransform([System.Windows.Media.ScaleTransform]::new(4,4))
    foreach($path in $mark.svg.path) {
        $paint=[System.Windows.Media.BrushConverter]::new().ConvertFromString($path.fill)
        $shape=[System.Windows.Media.Geometry]::Parse($path.d)
        $context.DrawGeometry($paint,$null,$shape)
    }
    $context.Pop()
} finally { $context.Close() }
$bitmap=[System.Windows.Media.Imaging.RenderTargetBitmap]::new(1024,1024,96,96,[System.Windows.Media.PixelFormats]::Pbgra32)
$bitmap.Render($design)
$png=[System.Windows.Media.Imaging.PngBitmapEncoder]::new()
$png.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
$out=Join-Path $folder 'Togata.png'
$stream=[System.IO.File]::Create($out)
try { $png.Save($stream) } finally { $stream.Dispose() }
& (Join-Path $PSScriptRoot 'MakeIcon.ps1') -Source $out
