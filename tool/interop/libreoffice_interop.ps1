<#
.SYNOPSIS
  R3/D1 (3/3) 互开证据：真实 LibreOffice Writer / Calc / Impress 打开 D1 样件副本、
  窗口截图、UNO 读回语义、导出 PDF、修改再保存并重开读回。
.DESCRIPTION
  - LibreOffice 为官方 MSI 解包组装（未写注册表），路径由 -LoProgram 指定。
  - 每个格式起一个带 socket 监听的 soffice GUI 实例（独立 profile），用 UNO 载入副本并保持窗口可见，
    由本脚本用 PrintWindow 抓取真实窗口；随后 UNO 做修改并另存为 OOXML，再重新载入读回。
  - 另外单独跑一次 headless --convert-to pdf，如实记录成功/失败。
  - 只写 libreoffice/ 与 screenshots/ 下新增文件，不改 samples/、inputs/ 与生成器代码。
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/libreoffice_interop.ps1
#>
param(
  [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
  [string]$LoProgram = 'C:\Users\hu888\Documents\deepseek-harness\default-workspace\tools\libreoffice\LibreOffice\program',
  [string]$ProfileRoot = 'C:\Users\hu888\Documents\deepseek-harness\default-workspace\tools',
  [int]$Port = 2002,
  [string]$TempDir = (Join-Path $env:TEMP 'r3d1-interop-lo'),
  [switch]$SkipHeadlessConvert
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'win32.ps1')

$evidence = Join-Path $RepoRoot 'apps\client_flutter\evidence\r3\batch1\D1'
$samples = Join-Path $evidence 'samples'
$loDir = Join-Path $evidence 'libreoffice'
$shotDir = Join-Path $evidence 'screenshots'
foreach ($d in @($loDir, $shotDir, $TempDir)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

$soffice = Join-Path $LoProgram 'soffice.exe'
$sofficeCom = Join-Path $LoProgram 'soffice.com'
$loPython = Join-Path $LoProgram 'python.exe'
$worker = Join-Path $PSScriptRoot 'libreoffice_interop.py'
if (-not (Test-Path $soffice)) { throw "soffice.exe 不存在: $soffice" }
if (-not (Test-Path $loPython)) { throw "LibreOffice 自带 python.exe 不存在: $loPython" }

function Get-ProfileUrl {
  param([string]$Name)
  $dir = Join-Path $ProfileRoot $Name
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  return 'file:///' + ($dir -replace '\\', '/')
}

function Stop-Soffice {
  Get-Process -Name 'soffice', 'soffice.bin' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 2
}

function Wait-DocWindow {
  param([string]$TitleLike, [int]$TimeoutSec = 90)
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    $pids = @((Get-Process -Name 'soffice', 'soffice.bin' -ErrorAction SilentlyContinue).Id)
    foreach ($pidItem in $pids) {
      $wins = @(Get-AppWindows -ProcessId $pidItem | Where-Object { $_.visible -and $_.title })
      $hit = $wins | Where-Object { $_.title -like "*$TitleLike*" } | Select-Object -First 1
      if ($hit) { return $hit }
    }
    Start-Sleep -Milliseconds 1000
  }
  return $null
}

function Invoke-Worker {
  param([string[]]$Arguments)
  # 子进程（LibreOffice 自带 python）的 stderr 不能让驱动整体中止：记录退出码与输出后继续
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $code = $null
  $out = @()
  try {
    $out = & $loPython $worker @Arguments 2>&1
    $code = $LASTEXITCODE
  } catch {
    $out = @("driver caught: " + $_.Exception.Message)
    $code = -1
  } finally {
    $ErrorActionPreference = $prev
  }
  return [pscustomobject]@{
    exitCode = $code
    output   = @($out | ForEach-Object { [string]$_ })
  }
}

$startedAt = (Get-Date).ToString('o')
$report = [ordered]@{
  unit        = 'R3/D1'
  scope       = 'Real LibreOffice Writer/Calc/Impress open + modify + resave evidence for D1 samples.'
  startedAt   = $startedAt
  finishedAt  = $null
  install     = [ordered]@{
    kind        = '官方 LibreOffice MSI 由 Lead 解包组装（未执行 msiexec 安装、未写注册表）'
    program     = $LoProgram
    soffice     = $soffice
    python      = $loPython
    versionCmd  = "$sofficeCom --headless --version"
  }
  commands    = @(
    'powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/libreoffice_interop.ps1',
    '<LO>/program/python.exe tool/interop/libreoffice_interop.py --mode open|modify|terminate --format writer|calc|impress --source <copy> --pdf <pdf> --modified <file> --json <json> --port 2002'
  )
  formats     = [ordered]@{}
  headlessConvert = $null
}

# 版本（headless，避免与 GUI 实例抢 profile；与后续 --convert-to 复用同一 CLI profile，减少首次启动开销）
$cliProfile = Get-ProfileUrl -Name 'lo_profile_interop_cli'
$verOut = & $sofficeCom "-env:UserInstallation=$cliProfile" --headless --version 2>&1
$report.install.versionOutput = @($verOut | ForEach-Object { [string]$_ })

$formats = @(
  [pscustomobject]@{ name = 'writer';  ext = 'docx'; sample = 'sample.docx'; modified = 'writer-mod.docx';  title = 'LibreOffice Writer' },
  [pscustomobject]@{ name = 'calc';    ext = 'xlsx'; sample = 'sample.xlsx'; modified = 'calc-mod.xlsx';    title = 'LibreOffice Calc' },
  [pscustomobject]@{ name = 'impress'; ext = 'pptx'; sample = 'sample.pptx'; modified = 'impress-mod.pptx'; title = 'LibreOffice Impress' }
)

# 预热 GUI profile（新 profile 首次启动很慢），避免第一个格式的 socket 连接超时
Stop-Soffice
$warmProfile = Get-ProfileUrl -Name 'lo_profile_interop'
$warmOut = & $sofficeCom "-env:UserInstallation=$warmProfile" --headless --terminate_after_init 2>&1
$report.install.profileWarmup = [ordered]@{
  command  = "$sofficeCom -env:UserInstallation=<gui profile> --headless --terminate_after_init"
  exitCode = $LASTEXITCODE
  output   = @($warmOut | ForEach-Object { [string]$_ })
}
Stop-Soffice

foreach ($fmt in $formats) {
  $entry = [ordered]@{ app = $fmt.title }
  try {
    $copy = Join-Path $TempDir ("lo-{0}-source.{1}" -f $fmt.name, $fmt.ext)
    Copy-Item (Join-Path $samples $fmt.sample) $copy -Force
    $pdf = Join-Path $loDir ("{0}-open.pdf" -f $fmt.name)
    $modified = Join-Path $loDir $fmt.modified
    if (Test-Path $pdf) { Remove-Item $pdf -Force }
    if (Test-Path $modified) { Remove-Item $modified -Force }
    $openJson = Join-Path $TempDir ("lo-{0}-open.json" -f $fmt.name)
    $modJson = Join-Path $TempDir ("lo-{0}-modify.json" -f $fmt.name)
    foreach ($j in @($openJson, $modJson)) { if (Test-Path $j) { Remove-Item $j -Force } }

    Stop-Soffice
    $profileUrl = Get-ProfileUrl -Name 'lo_profile_interop'
    $accept = "--accept=socket,host=127.0.0.1,port=$Port;urp;StarOffice.ServiceManager"
    $argString = "-env:UserInstallation=$profileUrl --norestore --nologo --nodefault --nofirststartwizard $accept"
    $proc = Start-Process -FilePath $soffice -ArgumentList $argString -PassThru
    $entry['sofficeCommand'] = "$soffice $argString"

    $openRun = Invoke-Worker -Arguments @('--mode', 'open', '--format', $fmt.name, '--source', $copy, '--pdf', $pdf, '--json', $openJson, '--port', "$Port")
    $entry['openWorker'] = [ordered]@{ exitCode = $openRun.exitCode; output = $openRun.output }
    if (Test-Path $openJson) {
      $entry['open'] = Get-Content $openJson -Raw -Encoding utf8 | ConvertFrom-Json
    }

    $leaf = Split-Path $copy -Leaf
    $win = Wait-DocWindow -TitleLike $leaf -TimeoutSec 90
    if ($win) {
      $entry['window'] = [ordered]@{ hwnd = $win.hwnd; title = $win.title; class = $win.class }
      Show-AppWindow -Hwnd ([IntPtr]$win.hwnd) -X 40 -Y 30 -Width 1500 -Height 950
      $entry['screenshot'] = Capture-AppWindow -Hwnd ([IntPtr]$win.hwnd) -OutFile (Join-Path $shotDir ("libreoffice-{0}-open.png" -f $fmt.name))
    } else {
      $entry['screenshot'] = $null
      $entry['screenshotError'] = "未找到标题含 $leaf 的可见窗口"
    }

    $modRun = Invoke-Worker -Arguments @('--mode', 'modify', '--format', $fmt.name, '--source', $copy, '--modified', $modified, '--json', $modJson, '--port', "$Port")
    $entry['modifyWorker'] = [ordered]@{ exitCode = $modRun.exitCode; output = $modRun.output }
    if (Test-Path $modJson) {
      $entry['modify'] = Get-Content $modJson -Raw -Encoding utf8 | ConvertFrom-Json
    }

    $termRun = Invoke-Worker -Arguments @('--mode', 'terminate', '--port', "$Port")
    $entry['terminateWorker'] = [ordered]@{ exitCode = $termRun.exitCode; output = $termRun.output }
  } catch {
    $entry['driverError'] = $_.Exception.Message
  } finally {
    Stop-Soffice
  }
  $report.formats[$fmt.name] = $entry
}

if (-not $SkipHeadlessConvert) {
  # headless 复核：LibreOffice 能否无错打开样件并另存为 OOXML（打开→再保存，不做修改）；
  # 同时如实记录 --convert-to pdf 的结果（该解包环境缺 PDF 导出过滤器时为失败）。
  # soffice.com 的 stderr（PDF 导出失败会写 stderr）不能让驱动整体中止。
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $convert = [ordered]@{}
  $filterByFormat = @{ 'writer' = 'docx:MS Word 2007 XML'; 'calc' = 'xlsx:Calc MS Excel 2007 XML'; 'impress' = 'pptx:Impress MS PowerPoint 2007 XML' }
  foreach ($fmt in $formats) {
    $src = Join-Path $samples $fmt.sample
    $item = [ordered]@{}
    foreach ($target in @('pdf', $fmt.ext)) {
      $outDir = Join-Path $TempDir ("lo-convert-{0}-{1}" -f $fmt.name, $target)
      New-Item -ItemType Directory -Path $outDir -Force | Out-Null
      $convertTo = if ($target -eq 'pdf') { 'pdf' } else { $filterByFormat[$fmt.name] }
      $cmdOut = & $sofficeCom "-env:UserInstallation=$cliProfile" --headless --norestore --convert-to $convertTo --outdir $outDir $src 2>&1
      $produced = Join-Path $outDir ([System.IO.Path]::GetFileNameWithoutExtension($src) + '.' + $target)
      $bytes = 0
      if (Test-Path $produced) { $bytes = (Get-Item $produced).Length }
      $item[$target] = [ordered]@{
        command   = "$sofficeCom -env:UserInstallation=<cli profile> --headless --norestore --convert-to $convertTo --outdir <dir> $src"
        exitCode  = $LASTEXITCODE
        output    = @($cmdOut | ForEach-Object { [string]$_ })
        produced  = $produced
        exists    = (Test-Path $produced)
        bytes     = $bytes
      }
    }
    $convert[$fmt.name] = $item
  }
  $report.headlessConvert = $convert
  $ErrorActionPreference = $prevEap
}

$report.finishedAt = (Get-Date).ToString('o')
$rawPath = Join-Path $loDir 'libreoffice-raw.json'
Write-JsonFile -Path $rawPath -Value $report -Depth 14

# 清理被强杀的 soffice 留下的锁文件（.~lock.*），避免它们混进证据目录
Get-ChildItem -Path $loDir -Force -Filter '.~lock.*' -ErrorAction SilentlyContinue | ForEach-Object {
  try { Remove-Item $_.FullName -Force } catch {}
}
"wrote $rawPath"
