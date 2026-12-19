<#
.SYNOPSIS
  R3/D1 互开证据：带提示框（DisplayAlerts=ON）打开样件副本，探测真实 Office 是否弹出对话框/修复提示。
.DESCRIPTION
  主流程用 DisplayAlerts=OFF 打开，理论上会吞掉修复提示；本脚本专门用 DisplayAlerts=ON 复核。
  由 office_interop.ps1 以子进程方式启动并带超时运行：若打开被模态框阻塞，子进程不会退出，
  父脚本读取已写出的部分 JSON、枚举对话框并截图后强制结束应用。
#>
param(
  [Parameter(Mandatory = $true)][ValidateSet('word', 'excel', 'powerpoint')][string]$Format,
  [Parameter(Mandatory = $true)][string]$Path,
  [Parameter(Mandatory = $true)][string]$OutJson,
  [int]$Seconds = 12
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'win32.ps1')

function Write-ProbeState {
  param([string]$State, [hashtable]$Extra = @{})
  $obj = [ordered]@{
    format      = $Format
    path        = $Path
    state       = $State
    appPid      = $script:AppPid
    appVersion  = $script:AppVersion
    appBuild    = $script:AppBuild
    dialogs     = $script:Dialogs
    allWindows  = $script:AllWindows
    error       = $script:ErrorText
    timestamp   = (Get-Date).ToString('o')
  }
  if ($script:DocName) { $obj['documentName'] = $script:DocName }
  if ($script:Opened) { $obj['openedOk'] = $true }
  foreach ($k in $Extra.Keys) { $obj[$k] = $Extra[$k] }
  Write-JsonFile -Path $OutJson -Value $obj -Depth 8
}

$script:AppPid = $null
$script:AppVersion = $null
$script:AppBuild = $null
$script:Dialogs = @()
$script:AllWindows = @()
$script:ErrorText = $null
$script:DocName = $null
$script:Opened = $false

$procName = switch ($Format) { 'word' { 'WINWORD' } 'excel' { 'EXCEL' } 'powerpoint' { 'POWERPNT' } }
$before = @((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id)
$app = $null
$doc = $null
try {
  switch ($Format) {
    'word' {
      $app = New-Object -ComObject Word.Application
      $script:AppPid = (@((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id) | Where-Object { $before -notcontains $_ } | Select-Object -First 1)
      $app.Visible = $true
      $app.DisplayAlerts = -1   # wdAlertsAll
      $app.AutomationSecurity = 3
      $script:AppVersion = $app.Version
      $script:AppBuild = $app.Build
      Write-ProbeState -State 'app-started'
      # 只用前 4 个位置参数（FileName, ConfirmConversions, ReadOnly, AddToRecentFiles）；
      # 传 bool 给 Visible/NoEncodingDialog 这类 Object 参数会在 PowerShell 后期绑定下报错。
      $doc = $app.Documents.Open($Path, $false, $false, $false)
    }
    'excel' {
      $app = New-Object -ComObject Excel.Application
      $script:AppPid = (@((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id) | Where-Object { $before -notcontains $_ } | Select-Object -First 1)
      $app.Visible = $true
      $app.DisplayAlerts = $true
      $app.AskToUpdateLinks = $true
      $app.AutomationSecurity = 3
      $script:AppVersion = $app.Version
      $script:AppBuild = $app.Build
      Write-ProbeState -State 'app-started'
      # FileName, UpdateLinks, ReadOnly（CorruptLoad 缺省即 xlNormalLoad）
      $doc = $app.Workbooks.Open($Path, 0, $false)
    }
    'powerpoint' {
      $app = New-Object -ComObject PowerPoint.Application
      $script:AppPid = (@((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id) | Where-Object { $before -notcontains $_ } | Select-Object -First 1)
      $app.Visible = -1
      $app.DisplayAlerts = 2    # ppAlertsAll
      $script:AppVersion = $app.Version
      $script:AppBuild = $app.Build
      Write-ProbeState -State 'app-started'
      # FileName, ReadOnly, Untitled, WithWindow
      $doc = $app.Presentations.Open($Path, 0, 0, -1)
    }
  }
  $script:DocName = $doc.Name
  $script:Opened = $true
  Write-ProbeState -State 'opened' -Extra @{
    note = 'DisplayAlerts=ON 下 Open 调用已返回，未被模态对话框阻塞'
  }
} catch {
  $script:ErrorText = $_.Exception.Message
  Write-ProbeState -State 'open-failed'
}

$deadline = (Get-Date).AddSeconds($Seconds)
$seen = @{}
while ((Get-Date) -lt $deadline) {
  if ($script:AppPid) {
    foreach ($w in (Get-AppWindows -ProcessId $script:AppPid)) {
      if ($w.class -eq '#32770' -and $w.visible -and -not $seen.ContainsKey($w.hwnd)) {
        $seen[$w.hwnd] = $true
        $script:Dialogs += [pscustomobject]@{ hwnd = $w.hwnd; title = $w.title; class = $w.class; seenAt = (Get-Date).ToString('o') }
      }
      $script:AllWindows = @(Get-AppWindows -ProcessId $script:AppPid)
    }
  }
  Start-Sleep -Milliseconds 700
}
Write-ProbeState -State 'observed' -Extra @{
  dialogCount = $script:Dialogs.Count
}

try {
  if ($doc) {
    if ($Format -eq 'powerpoint') { $doc.Close() } else { $doc.Close(0) }
  }
} catch {}
try { if ($app) { $app.Quit() } } catch {}
Write-ProbeState -State 'done' -Extra @{ dialogCount = $script:Dialogs.Count }
