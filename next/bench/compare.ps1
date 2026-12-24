# Build the two Release packages first (see ../README.md). Run from PowerShell 7.
# For a separate 2.0 checkout, pass -LegacyRoot <path>. It must contain the 2.0
# source, outputs/Togata-Baseline and artifacts/solution benchmark builds.
[CmdletBinding()]
param(
    [ValidateSet('Build', 'Catalog', 'Control', 'Seek', 'Stall', 'Window')]
    [string[]]$Stage = @('Build','Catalog','Control','Seek','Stall','Window'),
    [ValidateRange(2,40)][int]$Rounds = 12,
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]+$')][string]$Run = (Get-Date -Format 'yyyyMMdd-HHmmss'),
    [string]$LegacyRoot,
    [switch]$Offline,
    [switch]$Generate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($Rounds % 2) { throw 'Use an even round count for AB/BA.' }
$repo = (Resolve-Path "$PSScriptRoot/../..").Path
if (!$LegacyRoot) { $LegacyRoot = $repo }
$LegacyRoot = (Resolve-Path -LiteralPath $LegacyRoot).Path
$app = Join-Path $repo 'outputs/Togata-Next'
$old = Join-Path $LegacyRoot 'outputs/Togata-Baseline'
$out = Join-Path $repo "outputs/Togata-AB/$Run"
$work = Join-Path $repo '_work/win3/seek-samples'
$clips = Join-Path $work 'artifacts/seek/samples'
$binaries = Join-Path $repo 'artifacts/win3-runner'
$control = Join-Path $repo 'artifacts/win3-control/bin/Control/release/Control.dll'
$stream = Join-Path $repo 'artifacts/win3-measure'
$fixture = Join-Path $stream 'x86_64-pc-windows-msvc/release/togata-stream.exe'
$original = Join-Path $LegacyRoot 'artifacts/solution/bin'
$catalog = Join-Path $original 'Togata.Catalog.Bench/release/Togata.Catalog.Bench.dll'
$seek = Join-Path $original 'Togata.Seek.Bench/release/Togata.Seek.Bench.dll'
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
$env:DOTNET_NOLOGO = '1'
$env:DOTNET_CLI_HOME = Join-Path $repo '.tools/dotnet-home'
$env:NUGET_PACKAGES = Join-Path $repo '.tools/packages'
$env:PUB_CACHE = Join-Path $repo '.tools/pub-cache'
$env:CI = 'true'
$env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
$env:DART_SUPPRESS_ANALYTICS = 'true'
if (Test-Path "$repo/.tools/dotnet/dotnet.exe") {
    $env:DOTNET_ROOT = Join-Path $repo '.tools/dotnet'
    $env:Path = "$env:DOTNET_ROOT;$env:Path"
}
if (Test-Path "$repo/.tools/flutter/bin/cache/dart-sdk/bin/dart.exe") {
    $env:Path = "$repo/.tools/flutter/bin/cache/dart-sdk/bin;$env:Path"
}

function Invoke-Checked([string]$Program, [string[]]$Options) {
    & $Program @Options
    if ($LASTEXITCODE -ne 0) { throw "$Program exited with $LASTEXITCODE, arguments: $Options" }
}

function Get-Order([int]$Pair) {
    if ($Pair % 2) { return 'old','new' }
    return 'new','old'
}

New-Item -ItemType Directory -Force -Path $out,$binaries | Out-Null
Push-Location $repo
try {
    if ($Generate) { & "$PSScriptRoot/fixtures.ps1" -OutputRoot $work }
    if ('Build' -in $Stage) {
        $flags = @('build', 'next/bench/baseline/Control.csproj', '-c','Release',
                   '--artifacts-path','artifacts/win3-control',"-p:LegacyRoot=$LegacyRoot")
        if ($Offline) {
            $env:CARGO_NET_OFFLINE = 'true'
            $flags += @('--source',$env:NUGET_PACKAGES,'-p:NuGetAudit=false')
        }
        Invoke-Checked dotnet $flags
        Invoke-Checked "$PSScriptRoot/window.cmd" @()
        Invoke-Checked "$repo/next/windows/stream.cmd" @($stream,'fixture')
        Push-Location "$repo/next"
        try {
            foreach ($name in 'catalog','seek') {
                Invoke-Checked dart @('compile','exe',"bench/$name.dart",'-o',"$binaries/$name.exe")
            }
        } finally { Pop-Location }
    }
    if (@($Stage | Where-Object { $_ -ne 'Build' }).Count -eq 0) { return }
    $engines = Get-FileHash -LiteralPath "$old/libmpv-2.dll","$app/libmpv-2.dll","$repo/native/win-x64/libmpv-2.dll"
    if (@($engines.Hash | Select-Object -Unique).Count -ne 1) { throw 'Mismatched libmpv binaries' }
    $h264 = Join-Path $work 'artifacts/engine/1080p-h264.mp4'
    $hevc = Join-Path $work 'artifacts/engine/2160p-hevc10.mp4'
    $inputs = @($h264, $hevc, "$clips/long.mp4", "$clips/range.mp4", "$clips/stream.m3u8")
    $inputs += Get-ChildItem $clips -Filter '*.ts' | Sort-Object Name | Select-Object -ExpandProperty FullName
    $inputs += @("$old/Togata.exe","$old/Togata.dll","$old/Togata.Core.dll","$old/Togata.Playback.dll",
                 "$old/Togata.Streaming.dll","$old/Togata.Providers.dll","$old/libmpv-2.dll",
                 "$app/Togata.exe","$app/flutter_windows.dll","$app/data/app.so","$app/togata-stream.exe",
                 "$app/libmpv-2.dll",$fixture,"$binaries/WindowCheck.exe","$binaries/seek.exe",
                 "$binaries/catalog.exe",$control,$catalog,$seek)
    foreach ($file in Get-ChildItem -LiteralPath "$repo/content" -Filter '*.json' -Recurse -File | Sort-Object FullName) {
        $relative = [IO.Path]::GetRelativePath($repo, $file.FullName)
        $versions = Get-FileHash -LiteralPath $file.FullName,"$old/$relative","$app/$relative"
        if (@($versions.Hash | Select-Object -Unique).Count -ne 1) { throw "Catalogue mismatch: $relative" }
        $inputs += $file.FullName
    }
    $hashes = foreach ($inputPath in $inputs) {
        $digest = Get-FileHash -LiteralPath $inputPath
        [pscustomobject]@{file = [io.path]::GetRelativePath($repo,$digest.Path); sha256 = $digest.Hash}
    }
    if (Test-Path "$out/inputs.csv") {
        $prior = Import-Csv "$out/inputs.csv"
        if (Compare-Object $prior $hashes -Property file,sha256) {
            throw 'The test inputs or executables have changed. Choose a new run name.'
        }
    } else {
        $hashes | Export-Csv -NoTypeInformation -Path "$out/inputs.csv"
    }

    if ('Catalog' -in $Stage) {
        foreach ($round in 1..$Rounds) {
            foreach ($side in Get-Order $round) {
                $log = "$out/catalog-$side-$round"
                if ($side -eq 'old') {
                    Invoke-Checked dotnet @($catalog,'--verify') | Set-Content "$log.txt" -Encoding utf8
                } else {
                    Invoke-Checked "$binaries/catalog.exe" @("$repo/content","$log.json") | Set-Content "$log.txt" -Encoding utf8
                }
            }
            $baseline = Get-Content "$out/catalog-old-$round.txt"
            $snapshot = Get-Content "$out/catalog-new-$round.json" -Raw | ConvertFrom-Json
            if ($baseline -notcontains "BT full catalogue: matches=$($snapshot.matches) SHA256=$($snapshot.digest)") {
                throw "Mismatched route digest: $round"
            }
            foreach ($query in $snapshot.rows) {
                $expected = "$($query.name) results=$($query.results) rounds=21 "
                if (!$baseline.Where({ $_.StartsWith($expected) })) { throw "Mismatched count: $expected" }
            }
            Write-Host "Catalogue $round/${Rounds}: counts & full route digest OK"
        }
    }
    if ('Control' -in $Stage) {
        Invoke-Checked dotnet @($control,$fixture,$clips,"$out/control.json",$Rounds)
    }
    foreach ($mode in 'Seek','Stall') {
        if ($mode -notin $Stage) { continue }
        $flags = @()
        if ($mode -eq 'Stall') { $flags = @('--network','--stall') }
        foreach ($block in 1,2) {
            foreach ($side in Get-Order $block) {
                $label = "$($mode.ToLowerInvariant())-$side-$block"
                $result = "$out/$label.json"
                Write-Host "$label ($($Rounds / 2) rounds)"
                if ($side -eq 'old') {
                    Push-Location $work
                    try {
                        Invoke-Checked dotnet (@($seek,$label,($Rounds / 2)) + $flags) | Out-Host
                        Copy-Item -LiteralPath "artifacts/seek/$label.json" -Destination $result
                    } finally { Pop-Location }
                } else {
                    Invoke-Checked "$binaries/seek.exe" (@("$app/libmpv-2.dll",$fixture,$work,$result,($Rounds / 2)) + $flags) | Out-Host
                }
                $report = Get-Content $result -Raw | ConvertFrom-Json
                $actions = if ($mode -eq 'Stall') { 6 } else { 12 }
                if ($report.errors.Count -or $report.rows.Count -ne ($Rounds / 2) * $actions -or
                    $report.rows.Where({ $_.ErrorMs -gt 75 -or !$_.Hardware })) {
                    throw "Incomplete or incorrect hardware seek: $label"
                }
            }
        }
    }
    if ('Window' -in $Stage) {
        $windows = Join-Path $repo "_work/win3/windows-$Run"
        $seed = @{appearance='editorial'; selectedSites=@(); online=$false; useArchive=$false;
                  warmup=$false; muted=$true; volume=0; translateCaptions=$false} | ConvertTo-Json
        $sources = [ordered]@{home='home'; h264=$h264; hevc=$hevc}
        if (Test-Path $windows) { throw "Use a fresh run name for isolated profiles: $windows" }
        if (Test-Path "$out/window.jsonl") { throw "Window observations already exist for $Run." }
        function Measure-Window($side, $scene, $round, $attempt) {
            $instance = "$side-$scene-$round-$attempt"
            $profile = Join-Path $windows $instance
            New-Item -ItemType Directory -Path $profile | Out-Null
            Set-Content -LiteralPath "$profile/library.json" -Value $seed -Encoding utf8NoBOM
            $install = if ($side -eq 'old') { $old } else { $app }
            $line = Invoke-Checked "$binaries/WindowCheck.exe" @($install,$profile,$windows,$sources[$scene])
            $sample = $line | ConvertFrom-Json
            $log = Get-Content -Raw "$profile/timing.log"
            if ($sample.paintMs -le 0 -or $log -match 'UI error|Unhandled exception|uncaught') {
                throw "Invalid window measurement: $instance"
            }
            if ($side -eq 'new' -and $log -notmatch "flutter first frame dpi=$($sample.dpi)\b") {
                throw "DPI mismatch between Flutter and Windows: $instance"
            }
            if ($scene -ne 'home') {
                $resolution = if ($scene -eq 'h264') { '1920x1080' } else { '3840x2160' }
                if ($log -notmatch "$resolution (hw=)?d3d11va " -or
                    $log -notmatch 'exit playing=true finished=false pos=([0-9.]+) drop=(\d+)') {
                    throw "Video did not play with D3D11VA through measurement: $instance"
                }
                $position = [double]$Matches[1]
                $sample | Add-Member -NotePropertyMembers @{position=$position;dropped=[int]$Matches[2]}
                if ($position -lt 3.5) { Write-Warning "Playback behind at $position s: $instance" }
            }
            Copy-Item -LiteralPath "$profile/timing.log" -Destination "$out/$instance.log"
            $sample | Add-Member -NotePropertyMembers @{round=$round;scene=$scene;side=$side;attempt=$attempt}
            Write-Host "$instance painted $($sample.paintMs) ms at $($sample.dpi) DPI"
            return $sample
        }

        foreach ($round in 0..$Rounds) {
            foreach ($scene in $sources.Keys) {
                # Launching on different monitors changes the number of pixels rendered.
                # Keep both raw observations and repeat only mismatched pairs.
                foreach ($attempt in 1..3) {
                    $pair = foreach ($side in Get-Order $round) {
                        Measure-Window $side $scene $round $attempt
                    }
                    if ($pair[0].width -eq $pair[1].width -and $pair[0].height -eq $pair[1].height -and
                        $pair[0].dpi -eq $pair[1].dpi) {
                        $pair.ForEach({ $_ | ConvertTo-Json -Compress }) | Add-Content "$out/window.jsonl"
                        break
                    }
                    $pair.ForEach({ $_ | ConvertTo-Json -Compress }) | Add-Content "$out/display-mismatch.jsonl"
                    if ($attempt -eq 3) { throw "Display changed between launches: $scene #$round" }
                }
            }
        }
    }
    Write-Host "Measurements: $out"
} finally { Pop-Location }
