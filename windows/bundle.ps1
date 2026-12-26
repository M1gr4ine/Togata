# Shared by build and package. Inspect before writing anything into an existing
# installation. Never clean it in place: it may own a portable profile.
$windowsComponents = @(
    'Togata.exe', 'libmpv-2.dll', 'flutter_windows.dll', 'togata-stream.exe',
    'media/togata_core.dll', 'data/app.so', 'data/icudtl.dat', 'data/flutter_assets/NOTICES.Z',
    'licenses/Togata-GPL-3.0.txt', 'licenses/Flutter.txt',
    'licenses/Rust-THIRD-PARTY-NOTICES.txt', 'licenses/Core-NOTICES.txt',
    'licenses/libmpv/FFmpeg-COPYING.GPLv3.txt', 'licenses/libmpv/FFmpeg-COPYING.LGPLv3.txt',
    'licenses/libmpv/FFmpeg-LICENSE.md.txt', 'licenses/libmpv/LGPL-2.1.txt',
    'licenses/libmpv/mpv-Copyright.txt', 'licenses/libmpv/NOTICE.txt'
)

function Get-WindowsBundleFiles([string]$Directory, [string]$Relative = '') {
    foreach ($item in Get-ChildItem -LiteralPath $Directory -Force) {
        if (!$Relative -and $item.Name -in 'userdata','userdata.path') { continue }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Linked files and directories cannot be part of a Windows build.'
        }
        if ($item.Name -in 'userdata','userdata.path','library.json','library.lock','translation-api.dat') {
            throw 'Keep custom data outside the build folder. No files were removed.'
        }
        $path = $Relative + $item.Name
        if ($item.PSIsContainer) {
            if ((!$Relative -and $item.Name -cnotin 'content','data','licenses','media') -or
                $path -like 'media/*' -or
                ($path -like 'licenses/*' -and $path -cne 'licenses/libmpv')) {
                throw 'Unexpected or legacy directory. Run a full build with -Folder set to a new name.'
            }
            Get-WindowsBundleFiles $item.FullName "$path/"
            continue
        }
        if ($path -cin $windowsComponents -or $path -ceq '使用说明.md') {
            $item
            continue
        }
        if (($path -cnotlike 'content/*' -and $path -cnotlike 'data/flutter_assets/*') -or
            $item.Extension -in '.dll','.exe' -or
            $item.Name -ieq 'Togata-MIT.txt' -or
            $item.Name -match '^(ggml.*\.bin|.*\.enzh\..*\.(bin|spm)|translation-assets\.json)$') {
            throw 'Unexpected or legacy files. Run a full build with -Folder set to a new name.'
        }
        $item
    }
}

function Assert-WindowsComponents([string]$Directory) {
    foreach ($name in $windowsComponents) {
        $path = Join-Path $Directory $name
        if (!(Test-Path -LiteralPath $path -PathType Leaf) -or !(Get-Item -LiteralPath $path -Force).Length) {
            throw "Missing or empty $name. Run a full build first."
        }
    }
}
