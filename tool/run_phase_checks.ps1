# 阶段五（人格 v2.1）全局检查复跑脚本（W6）。
#
# 用法：
#   pwsh -File tool/run_phase_checks.ps1 -RepoDir <仓库绝对路径>
#
# 依次执行（每步日志与退出码都落到 evidence/phase-persona-v21/checks/run-<时间戳>/）：
#   * packages/jingyu_core、jingyu_protocol、jingyu_host_kit、jingyu_client_kit、
#     jingyu_plugin_runtime、apps/host：dart pub get --offline、dart analyze --fatal-infos、dart test
#   * apps/client_flutter：flutter pub get --offline、flutter analyze、flutter test
# 任一步失败不会中断后续步骤；最后打印汇总并以非 0 退出（有失败时）。
param(
  [Parameter(Mandatory = $true)][string]$RepoDir,
  [string]$EvidenceDir = ''
)

$ErrorActionPreference = 'Continue'
$RepoDir = (Resolve-Path -LiteralPath $RepoDir).Path
if (-not $EvidenceDir) {
  $EvidenceDir = Join-Path $RepoDir 'apps/client_flutter/evidence/phase-persona-v21/checks'
}
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logDir = Join-Path $EvidenceDir "run-$stamp"
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

function Resolve-Dart {
  $cmd = Get-Command dart -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $fallback = Join-Path $env:LOCALAPPDATA 'Programs\Flutter\flutter\bin\cache\dart-sdk\bin\dart.exe'
  if (Test-Path -LiteralPath $fallback) { return $fallback }
  throw '找不到 dart'
}

$dart = Resolve-Dart
$flutter = (Get-Command flutter -ErrorAction Stop).Source
$summary = New-Object System.Collections.ArrayList

function Invoke-Logged {
  param(
    [string]$Name,
    [string]$Dir,
    [string]$Exe,
    [string[]]$Arguments,
    [int]$TimeoutSec = 3600
  )
  $log = Join-Path $logDir "$Name.log"
  $started = Get-Date
  Write-Host "=== $Name : $Exe $($Arguments -join ' ') ==="
  # 直接调用（dart.bat/flutter.bat 由 cmd 承载），用 $LASTEXITCODE 取真实退出码；
  # Start-Process 对 .bat 的 ExitCode 不可靠（曾把全部通过的步骤误记为 FAIL）。
  Push-Location $Dir
  $code = $null
  try {
    & $Exe @Arguments 2>&1 | Tee-Object -FilePath $log | Out-Null
    $code = $LASTEXITCODE
  } catch {
    Add-Content -LiteralPath $log -Value ("EXCEPTION: " + $_.Exception.Message)
    $code = -1
  } finally {
    Pop-Location
  }
  if ($null -eq $code) { $code = -1 }
  $elapsed = ((Get-Date) - $started).TotalSeconds
  $status = if ($code -eq 0) { 'PASS' } else { 'FAIL' }
  [void]$summary.Add([pscustomobject]@{
    Step = $Name; Dir = $Dir; ExitCode = $code; Seconds = [math]::Round($elapsed, 1); Status = $status
  })
  Write-Host ("--- $Name : exit=$code $status ({0:n1}s)" -f $elapsed)
}

Write-Host "repo = $RepoDir"
Write-Host "logs = $logDir"

# 环境快照
$envLog = Join-Path $logDir 'environment.txt'
$lines = @()
$lines += "collectedAt=$(Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz')"
$lines += "repoHead=$(git -C $RepoDir rev-parse HEAD)"
$lines += "flutter=$(& $flutter --version 2>&1 | Select-Object -First 1)"
$lines += "dart=$(& $dart --version 2>&1 | Select-Object -First 1)"
$lines += "status:"
$lines += (git -C $RepoDir status --short)
$lines | Set-Content -LiteralPath $envLog -Encoding UTF8

$packages = @(
  'packages/jingyu_core',
  'packages/jingyu_protocol',
  'packages/jingyu_host_kit',
  'packages/jingyu_client_kit',
  'packages/jingyu_plugin_runtime',
  'apps/host'
)
foreach ($p in $packages) {
  $dir = Join-Path $RepoDir $p
  $slug = $p -replace '[\\/]', '-'
  Invoke-Logged -Name "$slug-pubget" -Dir $dir -Exe $dart -Arguments @('pub', 'get', '--offline') -TimeoutSec 600
  Invoke-Logged -Name "$slug-analyze" -Dir $dir -Exe $dart -Arguments @('analyze', '--fatal-infos') -TimeoutSec 1800
  Invoke-Logged -Name "$slug-test" -Dir $dir -Exe $dart -Arguments @('test') -TimeoutSec 3600
}

$clientDir = Join-Path $RepoDir 'apps/client_flutter'
Invoke-Logged -Name 'client-pubget' -Dir $clientDir -Exe $flutter -Arguments @('pub', 'get', '--offline') -TimeoutSec 600
Invoke-Logged -Name 'client-analyze' -Dir $clientDir -Exe $flutter -Arguments @('analyze') -TimeoutSec 1800
Invoke-Logged -Name 'client-test' -Dir $clientDir -Exe $flutter -Arguments @('test') -TimeoutSec 5400

$summaryPath = Join-Path $logDir 'summary.csv'
$summary | Export-Csv -LiteralPath $summaryPath -NoTypeInformation -Encoding UTF8
$summary | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
Write-Host "summary = $summaryPath"

$failed = @($summary | Where-Object { $_.ExitCode -ne 0 })
if ($failed.Count -gt 0) {
  Write-Host ("FAILED STEPS: " + (($failed | ForEach-Object { "$($_.Step)=$($_.ExitCode)" }) -join ', '))
  exit 1
}
Write-Host 'ALL CHECKS PASSED'
exit 0