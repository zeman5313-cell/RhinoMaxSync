param(
    [string]$MaxInstallRoot = "$env:ProgramFiles\Autodesk\3ds Max 2025",
    [string[]]$MaxUserLocales = @("CHS", "CHS\zh-CN", "ENU"),
    [switch]$SkipProgramFiles
)

$ErrorActionPreference = "Stop"

if (Get-Process -Name Rhino,3dsmax,3dsmaxbatch -ErrorAction SilentlyContinue) {
    throw "Save your work and close Rhino and 3ds Max before installing."
}

function Write-Step($message) {
    Write-Host "[RhinoMaxSync] $message"
}

function New-Directory($path) {
    if (-not (Test-Path -LiteralPath $path)) {
        New-Item -ItemType Directory -Path $path -Force | Out-Null
    }
}

function Write-Utf8Bom($path, $content) {
    $encoding = [System.Text.UTF8Encoding]::new($true)
    [System.IO.File]::WriteAllText($path, $content, $encoding)
}

function Get-MaxRawPath($path) {
    '@"' + $path + '"'
}

$packageRoot = Split-Path -Parent $PSScriptRoot
$bridgeSource = Join-Path $packageRoot "source\max\RhinoMaxBridge.ms"
$macroSource = Join-Path $packageRoot "source\max\RhinoMaxSyncTarget.mcr"
$iconSource = Join-Path $packageRoot "source\max\RhinoMaxSync.svg"
$rhinoPlugin = Join-Path $packageRoot "plugin\RhinoMaxSync.rhp"

foreach ($required in @($bridgeSource, $macroSource, $iconSource, $rhinoPlugin)) {
    if (-not (Test-Path -LiteralPath $required)) {
        throw "Missing package file: $required"
    }
}

$bridgeTargets = New-Object System.Collections.Generic.List[string]
$startupTargets = New-Object System.Collections.Generic.List[string]

if (-not $SkipProgramFiles) {
    $bridgeTargets.Add((Join-Path $MaxInstallRoot "scripts\RhinoMaxSync\RhinoMaxBridge.ms"))
    $startupTargets.Add((Join-Path $MaxInstallRoot "scripts\Startup\RhinoMaxBridge_autostart.ms"))
}

$maxUserRoot = Join-Path $env:LOCALAPPDATA "Autodesk\3dsMax\2025 - 64bit"
foreach ($locale in $MaxUserLocales) {
    $localeRoot = Join-Path $maxUserRoot $locale
    $bridgeTargets.Add((Join-Path $localeRoot "scripts\RhinoMaxSync\RhinoMaxBridge.ms"))
    $startupTargets.Add((Join-Path $localeRoot "scripts\startup\RhinoMaxBridge_autostart.ms"))
}

$installedBridges = New-Object System.Collections.Generic.List[string]
foreach ($target in $bridgeTargets) {
    try {
        New-Directory (Split-Path -Parent $target)
        $fastDll = Join-Path (Split-Path -Parent $target) "RmsFast020.dll"
        Copy-Item -LiteralPath (Join-Path $packageRoot "source\max\RmsFast020.dll") -Destination $fastDll -Force
        Unblock-File -LiteralPath $fastDll
        Write-Utf8Bom $target (Get-Content -LiteralPath $bridgeSource -Raw -Encoding UTF8)
        $installedBridges.Add($target)
        Write-Step "Installed bridge: $target"
    }
    catch {
        Write-Warning "Could not install bridge to $target. $($_.Exception.Message)"
    }
}

if ($installedBridges.Count -eq 0) {
    throw "No RhinoMaxBridge.ms target was installed."
}

$bridgePathLines = ($installedBridges | ForEach-Object { "        " + (Get-MaxRawPath $_) }) -join ",`r`n"
$autostart = @"
/* RhinoMaxSync autostart bootstrap for 3ds Max 2025. */
try
(
    local bridgePaths = #(
$bridgePathLines
    )
    local loaded = false
    for p in bridgePaths do
    (
        if loaded == false do
        (
            if doesFileExist p do
            (
                format "RhinoMaxSync autostart loading: %\n" p
                fileIn p
                loaded = true
            )
        )
    )
    if loaded == false do format "RhinoMaxSync autostart: bridge file was not found.\n"
)
catch
(
    format "RhinoMaxSync autostart failed: %\n" (getCurrentException())
)
"@

foreach ($target in $startupTargets) {
    try {
        New-Directory (Split-Path -Parent $target)
        Write-Utf8Bom $target $autostart
        Write-Step "Installed autostart: $target"
    }
    catch {
        Write-Warning "Could not install autostart to $target. $($_.Exception.Message)"
    }
}

$macroRaw = Get-Content -LiteralPath $macroSource -Raw -Encoding UTF8
foreach ($locale in $MaxUserLocales) {
    $localeRoot = Join-Path $maxUserRoot $locale
    $macroDir = Join-Path $localeRoot "usermacros"
    $iconDir = Join-Path $localeRoot "usericons"
    $macroTarget = Join-Path $macroDir "RhinoMaxSync-SelectTarget.mcr"
    $iconTarget = Join-Path $iconDir "RhinoMaxSync.svg"

    New-Directory $macroDir
    New-Directory $iconDir
    Copy-Item -LiteralPath $iconSource -Destination $iconTarget -Force

    $iconPathForMax = $iconTarget.Replace("\", "/")
    $macroForTarget = $macroRaw -replace 'iconName:"[^"]*"', ('iconName:"' + $iconPathForMax + '"')
    Write-Utf8Bom $macroTarget $macroForTarget

    Write-Step "Installed toolbar macro: $macroTarget"
    Write-Step "Installed toolbar icon:  $iconTarget"
}

Write-Host ""
Write-Step "Done. Restart 3ds Max 2025, then check listener ports with:"
Write-Host "  Get-NetTCPConnection -State Listen | Where-Object { `$_.LocalPort -ge 5025 -and `$_.LocalPort -le 5040 }"
Write-Host ""
Write-Step "Rhino plugin file:"
Write-Host "  $rhinoPlugin"
Write-Step "Install it via Rhino PluginManager. Review README.md before upgrading an existing copy."
