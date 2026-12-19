<#
.SYNOPSIS
  R3/D1 (3/3) 互开证据驱动：真实 Microsoft Word / Excel / PowerPoint 打开 D1 样件副本、
  核验语义、窗口截图、导出 PDF、修改再保存并重开读回。
.DESCRIPTION
  每个应用、每个阶段都在独立子进程里执行（office_app.ps1），并带超时：
    open   —— 打开样件副本（不保存）、读回语义、PrintWindow 窗口截图；
    pdf    —— office_export_pdf.ps1 导出 PDF（Word 导出在本机曾挂起，故带 120 s 超时）；
    modify —— 从原始样件重新拷贝，做一处真实修改，另存到 office/，再重开读回；
    probe  —— office_dialog_probe.ps1 以 DisplayAlerts=ON 复核是否有修复/模态提示。
  窗口截图使用 PrintWindow(PW_RENDERFULLCONTENT) 抓取真实应用窗口自身渲染（非 mockup）。
  只写 office/ 与 screenshots/ 下新增文件，不修改 samples/、inputs/ 与生成器代码。
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/office_interop.ps1
#>
param(
  [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
  [string]$TempDir = (Join-Path $env:TEMP 'r3d1-interop'),
  [switch]$SkipDialogProbe,
  [switch]$SkipPdfExport,
  [int]$PhaseTimeoutSec = 420,
  # 只重跑指定应用（逗号分隔，-File 模式下数组参数不会自动拆分）；未指定的应用沿用上一次 office-raw.json 里已采集的段落
  [string]$OnlyCsv = 'word,excel,powerpoint'
)
$Only = @($OnlyCsv -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'win32.ps1')

$evidence = Join-Path $RepoRoot 'apps\client_flutter\evidence\r3\batch1\D1'
$samples = Join-Path $evidence 'samples'
$officeDir = Join-Path $evidence 'office'
$shotDir = Join-Path $evidence 'screenshots'
foreach ($d in @($officeDir, $shotDir, $TempDir)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

$shell = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $shell) { $shell = (Get-Process -Id $PID).Path }
if (-not $shell) { $shell = 'powershell.exe' }

function Clear-StaleOwnerFiles {
  <# 被强杀的 Office 实例会留下 ~$xxx owner 文件，残留会让后续另存挂起。 #>
  foreach ($dir in @($TempDir, $officeDir)) {
    if (-not (Test-Path $dir)) { continue }
    Get-ChildItem -Path $dir -Force -Filter '~$*' -ErrorAction SilentlyContinue | ForEach-Object {
      try { Remove-Item $_.FullName -Force } catch {}
    }
  }
}

function Invoke-ChildScript {
  <# 以子进程 + 超时运行一个脚本；超时则杀子进程并如实记录；子进程输出重定向到日志文件。 #>
  param(
    [string]$Script,
    [string[]]$Arguments,
    [int]$TimeoutSec,
    [string[]]$KillProcessNames = @(),
    [string]$Tag = 'child'
  )
  Clear-StaleOwnerFiles
  $argString = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $Script, ($Arguments -join ' ')
  $outLog = Join-Path $TempDir ("{0}.out.log" -f $Tag)
  $errLog = Join-Path $TempDir ("{0}.err.log" -f $Tag)
  foreach ($f in @($outLog, $errLog)) { if (Test-Path $f) { Remove-Item $f -Force } }
  $proc = Start-Process -FilePath $shell -ArgumentList $argString -PassThru -WindowStyle Minimized `
    -RedirectStandardOutput $outLog -RedirectStandardError $errLog
  $exited = $proc.WaitForExit($TimeoutSec * 1000)
  $res = [ordered]@{
    command    = "$([System.IO.Path]::GetFileName($shell)) -NoProfile -ExecutionPolicy Bypass -File $(Split-Path $Script -Leaf) $($Arguments -join ' ')"
    exitCode   = if ($exited) { $proc.ExitCode } else { $null }
    timedOut   = -not $exited
    timeoutSec = $TimeoutSec
  }
  if (Test-Path $outLog) { $res['stdout'] = @(Get-Content $outLog -Encoding utf8) }
  if (Test-Path $errLog) { $res['stderr'] = @(Get-Content $errLog -Encoding utf8) }
  if (-not $exited) {
    $res['note'] = "超过 $TimeoutSec 秒未返回，已结束子进程"
    foreach ($name in $KillProcessNames) {
      Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    try { $proc.Kill() } catch {}
  }
  return $res
}

function Read-JsonIfExists {
  param([string]$Path)
  if (-not (Test-Path $Path)) { return $null }
  try { return (Get-Content $Path -Raw -Encoding utf8 | ConvertFrom-Json) } catch { return [ordered]@{ parseError = $_.Exception.Message } }
}

function Invoke-AppPhase {
  param([string]$App, [string]$Phase)
  $json = Join-Path $TempDir ("app-{0}-{1}.json" -f $App, $Phase)
  if (Test-Path $json) { Remove-Item $json -Force }
  $procName = switch ($App) { 'word' { 'WINWORD' } 'excel' { 'EXCEL' } 'powerpoint' { 'POWERPNT' } }
  # Word/Excel/PowerPoint 的 COM 是单实例服务器：残留实例会让新阶段挂到坏状态上，先清干净
  Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 2
  $run = Invoke-ChildScript -Script (Join-Path $PSScriptRoot 'office_app.ps1') -Arguments @(
    '-App', $App, '-Phase', $Phase,
    '-RepoRoot', "`"$RepoRoot`"",
    '-TempDir', "`"$TempDir`"",
    '-OutJson', "`"$json`""
  ) -TimeoutSec $PhaseTimeoutSec -KillProcessNames @($procName) -Tag ("app-{0}-{1}" -f $App, $Phase)
  $payload = Read-JsonIfExists -Path $json
  return [ordered]@{ run = $run; payload = $payload }
}

function Invoke-PdfExport {
  param([string]$Format, [string]$SourceSample, [string]$OutPdf)
  if ($SkipPdfExport) { return [ordered]@{ skipped = $true } }
  $script = Join-Path $PSScriptRoot 'office_export_pdf.ps1'
  $json = Join-Path $TempDir "pdf-$Format.json"
  $copy = Join-Path $TempDir ("pdf-{0}-{1}{2}" -f $Format, (Get-Date -Format 'yyyyMMddHHmmss'), [System.IO.Path]::GetExtension($SourceSample))
  Copy-Item $SourceSample $copy -Force
  if (Test-Path $OutPdf) { Remove-Item $OutPdf -Force }
  if (Test-Path $json) { Remove-Item $json -Force }
  $procName = switch ($Format) { 'word' { 'WINWORD' } 'excel' { 'EXCEL' } 'powerpoint' { 'POWERPNT' } }
  Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 2
  $run = Invoke-ChildScript -Script $script -Arguments @(
    '-Format', $Format, '-Path', "`"$copy`"", '-OutPdf', "`"$OutPdf`"", '-OutJson', "`"$json`""
  ) -TimeoutSec 120 -KillProcessNames @($procName) -Tag ("pdf-{0}" -f $Format)
  $res = [ordered]@{
    run    = $run
    outPdf = $OutPdf
    exists = (Test-Path $OutPdf)
    bytes  = if (Test-Path $OutPdf) { (Get-Item $OutPdf).Length } else { 0 }
    result = (Read-JsonIfExists -Path $json)
  }
  return $res
}

function Invoke-Save {
  <# 用最小脚本 office_save.ps1 做「修改并另存」；超时即如实记录。 #>
  param([string]$App, [string]$SourceSample, [string]$Target)
  $script = Join-Path $PSScriptRoot 'office_save.ps1'
  $json = Join-Path $TempDir ("save-{0}.json" -f $App)
  if (Test-Path $json) { Remove-Item $json -Force }
  $procName = switch ($App) { 'word' { 'WINWORD' } 'excel' { 'EXCEL' } 'powerpoint' { 'POWERPNT' } }
  Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 2
  $run = Invoke-ChildScript -Script $script -Arguments @(
    '-App', $App,
    '-SourceSample', "`"$SourceSample`"",
    '-Target', "`"$Target`"",
    '-TempDir', "`"$TempDir`"",
    '-OutJson', "`"$json`""
  ) -TimeoutSec 240 -KillProcessNames @($procName) -Tag ("save-{0}" -f $App)
  $res = [ordered]@{
    run      = $run
    target   = $Target
    exists   = (Test-Path $Target)
    bytes    = if (Test-Path $Target) { (Get-Item $Target).Length } else { 0 }
    result   = (Read-JsonIfExists -Path $json)
  }
  return $res
}

function Invoke-DialogProbe {
  param([string]$Format, [string]$SourceSample)
  if ($SkipDialogProbe) { return [ordered]@{ skipped = $true } }
  $script = Join-Path $PSScriptRoot 'office_dialog_probe.ps1'
  $json = Join-Path $TempDir "dialog-$Format.json"
  $copy = Join-Path $TempDir ("probe-{0}-{1}{2}" -f $Format, (Get-Date -Format 'yyyyMMddHHmmss'), [System.IO.Path]::GetExtension($SourceSample))
  Copy-Item $SourceSample $copy -Force
  if (Test-Path $json) { Remove-Item $json -Force }
  $procName = switch ($Format) { 'word' { 'WINWORD' } 'excel' { 'EXCEL' } 'powerpoint' { 'POWERPNT' } }
  Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 2
  $run = Invoke-ChildScript -Script $script -Arguments @(
    '-Format', $Format, '-Path', "`"$copy`"", '-OutJson', "`"$json`"", '-Seconds', '12'
  ) -TimeoutSec 75 -KillProcessNames @($procName) -Tag ("dialog-{0}" -f $Format)
  $payload = Read-JsonIfExists -Path $json
  $res = [ordered]@{ run = $run }
  if ($payload) {
    $res['state'] = $payload.state
    $res['appPid'] = $payload.appPid
    $res['appVersion'] = $payload.appVersion
    $res['dialogCount'] = @($payload.dialogs).Count
    $res['dialogs'] = @($payload.dialogs)
    $res['openError'] = $payload.error
    $res['documentName'] = $payload.documentName
    $res['openedOk'] = [bool]$payload.openedOk
    # 打开既没成功也没有报错 => 被模态对话框阻塞（探测脚本会一直停在 app-started）
    $res['blockedByModalDialog'] = (-not $payload.openedOk) -and ($null -eq $payload.error)
  }
  return $res
}

$startedAt = (Get-Date).ToString('o')
$report = [ordered]@{
  unit        = 'R3/D1'
  scope       = 'Real Microsoft Office (Word/Excel/PowerPoint) open + modify + resave evidence for D1 samples.'
  startedAt   = $startedAt
  finishedAt  = $null
  host        = [ordered]@{
    os         = (Get-CimInstance Win32_OperatingSystem).Caption
    osVersion  = [System.Environment]::OSVersion.VersionString
    user       = [System.Environment]::UserName
    powershell = $PSVersionTable.PSVersion.ToString()
    shell      = $shell
  }
  commands    = @(
    'powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/office_interop.ps1',
    'powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/office_app.ps1 -App <word|excel|powerpoint> -Phase <open|reopen> -RepoRoot <repo> -TempDir <tmp> -OutJson <json>',
    'powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/office_save.ps1 -App <word|excel|powerpoint> -SourceSample <sample> -Target <file> -TempDir <tmp> -OutJson <json>',
    'powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/office_dialog_probe.ps1 -Format <word|excel|powerpoint> -Path <temp copy> -OutJson <json>',
    'powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/office_export_pdf.ps1 -Format <word|excel|powerpoint> -Path <temp copy> -OutPdf <pdf> -OutJson <json>'
  )
  sampleSha256 = [ordered]@{}
  word        = $null
  excel       = $null
  powerpoint  = $null
}

$sampleFiles = @('sample.docx', 'sample.xlsx', 'sample.pptx', 'sample.html', 'sample.md')
foreach ($f in $sampleFiles) {
  $report.sampleSha256[$f] = (Get-FileHash -Path (Join-Path $samples $f) -Algorithm SHA256).Hash.ToLowerInvariant()
}

$rawPath = Join-Path $officeDir 'office-raw.json'

# 只重跑指定应用时，未指定的应用沿用上一次已采集的段落
$previous = Read-JsonIfExists -Path $rawPath
if ($previous) {
  foreach ($key in @('word', 'excel', 'powerpoint')) {
    if (($Only -notcontains $key) -and $previous.$key) { $report[$key] = $previous.$key }
  }
}

$targets = @(
  [pscustomobject]@{ key = 'word'; sample = 'sample.docx'; pdf = 'word-open.pdf'; modified = 'word-mod.docx' },
  [pscustomobject]@{ key = 'excel'; sample = 'sample.xlsx'; pdf = 'excel-open.pdf'; modified = 'excel-mod.xlsx' },
  [pscustomobject]@{ key = 'powerpoint'; sample = 'sample.pptx'; pdf = 'powerpoint-open.pdf'; modified = 'powerpoint-mod.pptx' }
)

foreach ($t in $targets) {
  if ($Only -notcontains $t.key) { Write-Output ("=== {0}: skipped (reuse previous)" -f $t.key); continue }
  Write-Output ("=== {0}: open" -f $t.key)
  $open = Invoke-AppPhase -App $t.key -Phase 'open'
  Write-Output ("=== {0}: pdf" -f $t.key)
  $pdf = Invoke-PdfExport -Format $t.key -SourceSample (Join-Path $samples $t.sample) -OutPdf (Join-Path $officeDir $t.pdf)
  Write-Output ("=== {0}: save (modify + resave)" -f $t.key)
  $save = Invoke-Save -App $t.key -SourceSample (Join-Path $samples $t.sample) -Target (Join-Path $officeDir $t.modified)
  Write-Output ("=== {0}: reopen saved file" -f $t.key)
  $reopen = Invoke-AppPhase -App $t.key -Phase 'reopen'
  Write-Output ("=== {0}: dialog probe" -f $t.key)
  $probe = Invoke-DialogProbe -Format $t.key -SourceSample (Join-Path $samples $t.sample)

  $section = [ordered]@{
    app          = if ($open.payload -and $open.payload.appInfo) { $open.payload.appInfo } elseif ($reopen.payload) { $reopen.payload.appInfo } else { $null }
    open         = if ($open.payload) { $open.payload.data } else { $null }
    openRun      = $open.run
    openError    = if ($open.payload) { $open.payload.error } else { 'no json' }
    pdf          = $pdf
    save         = $save
    reopen       = if ($reopen.payload) { $reopen.payload.data } else { $null }
    reopenRun    = $reopen.run
    reopenError  = if ($reopen.payload) { $reopen.payload.error } else { 'no json' }
    dialogProbe  = $probe
  }
  $report[$t.key] = $section
}

$report.finishedAt = (Get-Date).ToString('o')

# 样件必须保持原字节：复算 SHA-256 并与运行前比对
$after = [ordered]@{}
$unchanged = $true
foreach ($f in $sampleFiles) {
  $h = (Get-FileHash -Path (Join-Path $samples $f) -Algorithm SHA256).Hash.ToLowerInvariant()
  $after[$f] = $h
  if ($report.sampleSha256[$f] -ne $h) { $unchanged = $false }
}
$report.sampleSha256After = $after
$report.samplesUnchanged = $unchanged

$rawPath = Join-Path $officeDir 'office-raw.json'
Write-JsonFile -Path $rawPath -Value $report -Depth 16
Write-Output "wrote $rawPath"
