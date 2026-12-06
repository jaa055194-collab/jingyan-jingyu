#requires -Version 5.1
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$Scenario,
  [ValidateRange(1, 3600)]
  [int]$DurationSeconds = 60,
  [string]$Package = 'com.jingyu.client_flutter',
  [string]$Commit,
  [string]$ApkPath,
  [string]$OutRoot = (Join-Path $env:TEMP 'jingyu-perf'),
  [string]$Adb = 'adb',
  [string]$Python = 'python',
  [string]$WebStatsPath
)

$ErrorActionPreference = 'Stop'
# adb emits UTF-8 on Android. Fix the PS 5.1 console decoder and code page
# before the first native call; Out-File cannot repair text decoded incorrectly.
& chcp.com 65001 | Out-Null
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$scriptVersion = 1

if ([string]::IsNullOrWhiteSpace($Scenario)) { throw 'Scenario is required.' }
if ($Scenario -notmatch '^[a-z0-9][a-z0-9-]*$') {
  throw 'Scenario must be a lowercase kebab-case identifier.'
}

if ([string]::IsNullOrWhiteSpace($Commit)) {
  $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
  Push-Location $repoRoot
  try {
    $Commit = (& git rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'git rev-parse HEAD failed.' }
  } finally {
    Pop-Location
  }
}
if ($Commit -notmatch '^[0-9a-fA-F]{40}$') { throw 'Commit must be a full SHA.' }
$Commit = $Commit.ToLowerInvariant()

$apkSha256 = $null
if (-not [string]::IsNullOrWhiteSpace($ApkPath)) {
  $resolvedApk = Resolve-Path -LiteralPath $ApkPath
  if (-not (Test-Path -LiteralPath $resolvedApk -PathType Leaf)) { throw 'ApkPath is not a file.' }
  $apkSha256 = (Get-FileHash -LiteralPath $resolvedApk -Algorithm SHA256).Hash.ToLowerInvariant()
}

$null = New-Item -ItemType Directory -Force -Path $OutRoot
$stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ')
$out = Join-Path $OutRoot ($Scenario + '-' + $Commit.Substring(0, 8) + '-' + $stamp)
if (Test-Path -LiteralPath $out) { throw "Output already exists: $out" }
$null = New-Item -ItemType Directory -Path $out
Write-Host "CAPTURE_DIR=$out"

function Invoke-AdbToFile {
  param(
    [Parameter(Mandatory = $true)][string[]]$Arguments,
    [Parameter(Mandatory = $true)][string]$Name,
    [switch]$Append
  )
  $destination = Join-Path $out $Name
  if ($Append) {
    & $Adb @Arguments | Out-File -LiteralPath $destination -Encoding utf8 -Append
  } else {
    & $Adb @Arguments | Out-File -LiteralPath $destination -Encoding utf8
  }
  if ($LASTEXITCODE -ne 0) { throw "adb failed ($($Arguments -join ' ')); raw capture remains at $out" }
}

& $Adb get-state | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'No usable adb device; no performance result was generated.' }

Invoke-AdbToFile -Arguments @('shell', 'getprop', 'ro.product.model') -Name 'device.txt'
Invoke-AdbToFile -Arguments @('shell', 'getprop', 'ro.build.version.release') -Name 'device.txt' -Append
Invoke-AdbToFile -Arguments @('shell', 'getprop', 'ro.product.cpu.abi') -Name 'device.txt' -Append
Invoke-AdbToFile -Arguments @('shell', 'wm', 'size') -Name 'device.txt' -Append
Invoke-AdbToFile -Arguments @('shell', 'wm', 'density') -Name 'device.txt' -Append
Invoke-AdbToFile -Arguments @('shell', 'settings', 'get', 'system', 'font_scale') -Name 'device.txt' -Append
Invoke-AdbToFile -Arguments @('shell', 'settings', 'get', 'system', 'screen_refresh_rate') -Name 'device.txt' -Append
Invoke-AdbToFile -Arguments @('shell', 'dumpsys', 'webviewupdate') -Name 'webview.txt'

# Reset once before the measured scenario, never during it.
Invoke-AdbToFile -Arguments @('shell', 'dumpsys', 'gfxinfo', $Package, 'reset') -Name 'gfx-reset.txt'

if ($Scenario -eq 'cold-start') {
  Invoke-AdbToFile -Arguments @('shell', 'am', 'force-stop', $Package) -Name 'cold-start-am.txt'
  Invoke-AdbToFile -Arguments @('shell', 'am', 'start', '-W', '-n', ($Package + '/.MainActivity')) -Name 'cold-start-am.txt' -Append
}

Write-Host "MEASURING scenario=$Scenario duration=${DurationSeconds}s. Use the fixed scenario driver now; this script does not assert UI readiness or gestures."
$watch = [System.Diagnostics.Stopwatch]::StartNew()
Start-Sleep -Seconds $DurationSeconds
$watch.Stop()

Invoke-AdbToFile -Arguments @('shell', 'dumpsys', 'gfxinfo', $Package, 'framestats') -Name 'gfx-framestats.txt'
Invoke-AdbToFile -Arguments @('shell', 'dumpsys', 'gfxinfo', $Package) -Name 'gfxinfo.txt'
Invoke-AdbToFile -Arguments @('shell', 'dumpsys', 'meminfo', $Package) -Name 'meminfo.txt'
Invoke-AdbToFile -Arguments @('shell', 'dumpsys', 'activity', 'processes', $Package) -Name 'process.txt'
Invoke-AdbToFile -Arguments @('logcat', '-b', 'crash', '-d') -Name 'crash.txt'

if (-not [string]::IsNullOrWhiteSpace($WebStatsPath)) {
  $stats = Resolve-Path -LiteralPath $WebStatsPath
  if (-not (Test-Path -LiteralPath $stats -PathType Leaf)) { throw 'WebStatsPath is not a file.' }
  Copy-Item -LiteralPath $stats -Destination (Join-Path $out 'web_stats.json')
}

$metadata = [ordered]@{
  schemaVersion = $scriptVersion
  commit = $Commit
  apkSha256 = $apkSha256
  scenario = $Scenario
  durationSeconds = [Math]::Round($watch.Elapsed.TotalSeconds, 3)
  device = 'see device.txt'
  webView = 'see webview.txt'
  # am start -W is raw Android timing only. Usable-UI samples must be supplied by
  # an explicit UI assertion and aggregation driver before this target can pass.
  coldStartSeconds = @()
  package = $Package
}
$metadata | ConvertTo-Json | Out-File -LiteralPath (Join-Path $out 'capture.json') -Encoding utf8

& $Python -X utf8 (Join-Path $PSScriptRoot 'parse_android_perf.py') $out | Out-Null
$parseExit = $LASTEXITCODE
Write-Host "REPORT=$out\summary.md"
if ($parseExit -ne 0) { Write-Error "Performance target failed or capture was invalid (exit $parseExit). Raw evidence remains at $out" }
exit $parseExit
