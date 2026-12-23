# Run in PowerShell 7 on Windows x64 with .NET SDK 10 or the project-local SDK.
[CmdletBinding()]
param(
    [switch]$Test,
    [switch]$OnlyTest,
    [switch]$Offline,
    [switch]$SkipDesktopShortcut,
    [switch]$ReadyToRun = $true,
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9.-]*$')][string]$Folder = 'Togata'
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
Push-Location -LiteralPath $root
try {
    $env:DOTNET_CLI_TELEMETRY_OPTOUT='1'
    $env:DOTNET_NOLOGO='1'
    $sdk=Join-Path $root '.tools/dotnet/dotnet.exe'
    if (Test-Path -LiteralPath $sdk) {
        $env:DOTNET_ROOT=Split-Path $sdk -Parent
        $env:DOTNET_CLI_HOME=Join-Path $root '.tools/dotnet-home'
    } else {
        $sdk=(Get-Command dotnet -CommandType Application | Select-Object -First 1).Source
    }
    $packages=Join-Path $root '.tools/packages'
    $env:NUGET_PACKAGES=$packages
    $engine=Join-Path $root 'native/win-x64/libmpv-2.dll'
    $ffmpeg=Join-Path $root '.tools/engine/ffmpeg/ffmpeg.exe'
    $runChecks=$Test -or $OnlyTest
    if ($Offline) {
        if (!(Test-Path -LiteralPath $engine) -or ($runChecks -and !(Test-Path -LiteralPath $ffmpeg))) {
            throw 'Offline binaries missing. Run ./tools/engine-prepare.ps1 -WithFfmpeg once.'
        }
    }
    if ((Test-Path -LiteralPath $engine) -and (Get-FileHash -LiteralPath $engine).Hash -ne 'F31F0AE14866A4E10D07804F23A95859FB29732C3498DA2244B3EE33CE686A04') {
        throw 'Unexpected libmpv. Restore the pinned binary or review the version change first.'
    }
    if ($Offline -and $runChecks -and (Get-FileHash -LiteralPath $ffmpeg).Hash -ne '483792A20FFF2DDFE3B33901F64E7ADE188AAC612863E1D0345593395FBC62CB') {
        throw 'Unexpected FFmpeg.'
    }
    if (!$Offline) { & (Join-Path $PSScriptRoot 'engine-prepare.ps1') -WithFfmpeg:$runChecks }
    if ($Offline) { & python -B tools/whisper-prepare.py --offline }
    else { & python -B tools/whisper-prepare.py }
    if ($LASTEXITCODE -ne 0) { throw 'Failed to verify local speech model.' }
    if ($Offline) { & python -B tools/translation-prepare.py --offline }
    else { & python -B tools/translation-prepare.py }
    if ($LASTEXITCODE -ne 0) { throw 'Failed to verify offline translation files.' }
    $flags=@('-c','Release','-m:2','--nologo','-v:quiet')
    if ($Offline) { $flags+=@('--source',$packages,'-p:NuGetAudit=false') }
    if ($runChecks) {
        $testRoot=Join-Path $root 'artifacts/solution'
        & $sdk build Togata.slnx @flags --artifacts-path $testRoot
        if ($LASTEXITCODE -ne 0) { throw 'Solution failed to build.' }
        $env:FFMPEG=$ffmpeg
        foreach ($name in 'Togata.Specs','Togata.Providers.Specs','Togata.Artwork.Specs','Togata.Scrub.Specs','Togata.Streaming.Specs','Togata.Caption.Specs','Togata.Translation.Specs','Togata.Speech.Specs','Togata.Torrent.Specs') {
            $program=Join-Path $testRoot "bin/$name/release/$name.dll"
            if (!(Test-Path -LiteralPath $program)) { throw "Missing test $program" }
            & $sdk $program | Tee-Object -FilePath (Join-Path $testRoot "$name.log")
            if ($LASTEXITCODE -ne 0) { throw "$name failed." }
        }
        & python -B tools/discover-check.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid film index.' }
        & python -B tools/site-index.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid station search index.' }
        & python -B tools/site-index-check.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid cross-category film directory.' }
        & python -B tools/nasa-check.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid NASA station.' }
        & python -B tools/world-check.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid archive subtitle station.' }
        & python -B tools/documentaries.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid documentary station.' }
        foreach ($list in 'recent-archive','recent-world','recent-docs') {
            & python -B -X utf8 "tools/$list.py"
            if ($LASTEXITCODE -ne 0) { throw "Invalid $list station." }
        }
        & python -B tools/films-check.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid bundled film.' }
        & python -B tools/classics-check.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid archive film manifest.' }
        & python -B tools/modern-check.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid modern film manifest.' }
        & python -B tools/commons-check.py
        if ($LASTEXITCODE -ne 0) { throw 'Invalid international film manifest.' }
    }
    if (!$OnlyTest) {
        $dest=Join-Path $root "outputs/$Folder"
        if ((Test-Path -LiteralPath $dest) -and ((Get-Item -LiteralPath $dest).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing a linked output directory $dest"
        }
        $r2r=$ReadyToRun.IsPresent.ToString().ToLowerInvariant()
        & $sdk publish src/Togata.App @flags -r win-x64 --self-contained true -o $dest --artifacts-path artifacts/publish "-p:PublishReadyToRun=$r2r" -p:DebugType=embedded -p:DebugSymbols=false
        if ($LASTEXITCODE -ne 0) { throw 'Windows publish failed.' }
        $config=Get-Content -LiteralPath (Join-Path $dest 'Togata.runtimeconfig.json') -Raw | ConvertFrom-Json
        foreach ($framework in $config.runtimeOptions.includedFrameworks) {
            $runtime=$framework.name.ToLowerInvariant()+'.runtime.win-x64'
            $packageDir=Join-Path $packages "$runtime/$($framework.version)"
            $notices=Join-Path $dest "licenses/$($framework.name)"
            New-Item -Path $notices -ItemType Directory -Force | Out-Null
            $terms=Get-ChildItem -LiteralPath $packageDir -File | Where-Object { $_.Name -in 'LICENSE','LICENSE.TXT','THIRD-PARTY-NOTICES.TXT' }
            if (!$terms) { throw "Missing license in $packageDir" }
            foreach ($item in $terms) {
                $name=if ($item.Name -eq 'LICENSE') {'LICENSE.txt'} else {$item.Name}
                Copy-Item -LiteralPath $item.FullName -Destination (Join-Path $notices $name)
            }
        }
        Copy-Item -LiteralPath LICENSE -Destination (Join-Path $dest 'licenses/Togata-MIT.txt')
        if (Test-Path -LiteralPath docs/使用说明.md) {
            $guide=Get-Content -LiteralPath docs/使用说明.md -Raw -Encoding utf8
            $guide.Replace('(../content/','(content/').Replace('(../native/win-x64/licenses/','(licenses/') |
                Set-Content -LiteralPath (Join-Path $dest '使用说明.md') -Encoding utf8NoBOM -NoNewline
        }
        foreach ($file in 'Togata.exe','Togata.dll','Togata.Playback.dll','Togata.Streaming.dll','Togata.Translation.dll','Togata.Speech.dll','Togata.Torrent.dll','MonoTorrent.Client.dll','Whisper.net.dll','NAudio.Wasapi.dll','libmpv-2.dll','bergamot.dll') {
            $hash=(Get-FileHash -LiteralPath (Join-Path $dest $file)).Hash
            Write-Output "$hash  $file"
        }
        # This is deliberately last. Tests and incomplete publishes never redirect the desktop.
        $preference=Join-Path $root 'Togata.Desktop.local.json'
        if (!$SkipDesktopShortcut -and (Test-Path -LiteralPath $preference -PathType Leaf)) {
            $options=Get-Content -LiteralPath $preference -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
            if ($options['followWindowsBuilds'] -is [bool] -and $options['followWindowsBuilds']) {
                & (Join-Path $PSScriptRoot 'Sync-DesktopShortcut.ps1') -AppDirectory $dest
            }
        }
    }
}
finally { Pop-Location }
