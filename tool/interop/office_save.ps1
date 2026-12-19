<#
.SYNOPSIS
  R3/D1 (3/3) 互开证据：在真实 Microsoft Office 里对样件副本做一处修改并另存为 OOXML。
.DESCRIPTION
  刻意保持最小实现（不点源 win32.ps1、不做截图、不访问集合计数），因为在同一进程里
  叠加窗口捕获/枚举辅助后 Word 的 SaveAs2 在本机会挂起；截图与读回由 office_app.ps1 的 reopen 阶段完成。
  只写 --out-json 与 office/ 下的另存文件，不改样件。
#>
param(
  [Parameter(Mandatory = $true)][ValidateSet('word', 'excel', 'powerpoint')][string]$App,
  [Parameter(Mandatory = $true)][string]$SourceSample,
  [Parameter(Mandatory = $true)][string]$Target,
  [Parameter(Mandatory = $true)][string]$TempDir,
  [Parameter(Mandatory = $true)][string]$OutJson
)
$ErrorActionPreference = 'Stop'

function Log-Step([string]$Message) {
  Add-Content -Path $logFile -Value ("{0} [{1}/save] {2}" -f (Get-Date -Format 'HH:mm:ss'), $App, $Message)
}
New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
$logFile = Join-Path $TempDir ("office-save-{0}.log" -f $App)
Remove-Item $logFile -ErrorAction SilentlyContinue
Log-Step 'start'

$procName = switch ($App) { 'word' { 'WINWORD' } 'excel' { 'EXCEL' } 'powerpoint' { 'POWERPNT' } }
$before = @((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id)
$ext = [System.IO.Path]::GetExtension($SourceSample)
$stamp = (Get-Date -Format 'yyyyMMddHHmmss') + '-' + (Get-Random -Maximum 100000)
$copy = Join-Path $TempDir ("{0}-save-source-{1}{2}" -f $App, $stamp, $ext)
Copy-Item $SourceSample $copy -Force
Log-Step ("copy=" + $copy)

$result = [ordered]@{
  app        = $App
  sourceSample = $SourceSample
  target     = $Target
  changes    = @()
  appVersion = $null
  appBuild   = $null
  error      = $null
  startedAt  = (Get-Date).ToString('o')
}

$comApp = $null
$doc = $null
try {
  switch ($App) {
    'word' {
      $comApp = New-Object -ComObject Word.Application
      $comApp.Visible = $true
      $comApp.DisplayAlerts = 0
      $comApp.AutomationSecurity = 3
      $result.appVersion = $comApp.Version
      $result.appBuild = $comApp.Build
      Log-Step 'app ready'
      $doc = $comApp.Documents.Open($copy, $false, $false, $false)
      Log-Step 'opened'
      $appendText = '【Word 互开修改】本段由 Microsoft Word 追加，用于验证修改再保存。'
      # 注意：Paragraphs.Add() 在本机会把文本插到最后一个已有段落里；改用 Content.InsertParagraphAfter()
      # 再对新的最后一段 InsertBefore，才能得到「文档末尾追加一个新段落」。
      $doc.Content.InsertParagraphAfter()
      $para = $doc.Paragraphs.Item($doc.Paragraphs.Count)
      $para.Range.InsertBefore($appendText)
      $para = $null
      Log-Step 'modified'
      $result.changes += [ordered]@{ op = 'append paragraph'; text = $appendText }
      if (Test-Path $Target) { Remove-Item $Target -Force }
      $doc.SaveAs2($Target, 16)
      Log-Step 'saved'
    }
    'excel' {
      $comApp = New-Object -ComObject Excel.Application
      $comApp.Visible = $true
      $comApp.DisplayAlerts = $false
      $comApp.AskToUpdateLinks = $false
      $comApp.AutomationSecurity = 3
      $result.appVersion = $comApp.Version
      $result.appBuild = $comApp.Build
      Log-Step 'app ready'
      $doc = $comApp.Workbooks.Open($copy, 0, $false)
      Log-Step 'opened'
      $comApp.CalculateFullRebuild()
      $wsDetail = $doc.Worksheets.Item('明细')
      $wsReport = $doc.Worksheets.Item('周报')
      $b2 = $wsDetail.Cells.Item(2, 2)
      $d2 = $wsDetail.Cells.Item(2, 4)
      $b2Before = [string]$b2.Value2
      $d2Before = [string]$d2.Value2
      $b2.Value2 = 4
      $comApp.CalculateFullRebuild()
      $result.changes += [ordered]@{ op = 'set value'; sheet = '明细'; address = 'B2'; before = $b2Before; after = [string]$b2.Value2; dependent = 'D2=B2*C2'; dependentBefore = $d2Before; dependentAfter = [string]$d2.Value2 }
      $c2 = $wsReport.Cells.Item(2, 3)
      $c5 = $wsReport.Cells.Item(5, 3)
      $c2Before = [string]$c2.Value2
      $c5Before = [string]$c5.Value2
      $c2.Value2 = 0.9
      $comApp.CalculateFullRebuild()
      $result.changes += [ordered]@{ op = 'set value'; sheet = '周报'; address = 'C2'; before = $c2Before; after = [string]$c2.Value2; dependent = 'C5=SUM(C2:C4)'; dependentBefore = $c5Before; dependentAfter = [string]$c5.Value2 }
      Log-Step 'modified'
      if (Test-Path $Target) { Remove-Item $Target -Force }
      $doc.SaveAs($Target, 51)
      Log-Step 'saved'
    }
    'powerpoint' {
      $comApp = New-Object -ComObject PowerPoint.Application
      $comApp.Visible = -1
      $comApp.DisplayAlerts = 1   # ppAlertsNone
      $result.appVersion = $comApp.Version
      try { $result.appBuild = $comApp.Build } catch { $result.appBuild = $null }
      Log-Step 'app ready'
      $doc = $comApp.Presentations.Open($copy, 0, 0, -1)
      Log-Step 'opened'
      $slide1 = $doc.Slides.Item(1)
      $titleShape = $null
      for ($j = 1; $j -le $slide1.Shapes.Count; $j++) {
        $sh = $slide1.Shapes.Item($j)
        if ($sh.Name -like 'Title*') { $titleShape = $sh; break }
      }
      if (-not $titleShape) { $titleShape = $slide1.Shapes.Item(1) }
      $beforeText = $titleShape.TextFrame.TextRange.Text
      $newTitle = '鲸言鲸语 R3 D1 文档引擎样件（PowerPoint 互开修改）'
      $titleShape.TextFrame.TextRange.Text = $newTitle
      Log-Step 'modified'
      $result.changes += [ordered]@{ op = 'set title text'; shape = $titleShape.Name; before = $beforeText; after = $newTitle }
      if (Test-Path $Target) { Remove-Item $Target -Force }
      $doc.SaveAs($Target, 24)
      Log-Step 'saved'
    }
  }
  $result.targetExists = (Test-Path $Target)
  if ($result.targetExists) { $result.targetBytes = (Get-Item $Target).Length }
} catch {
  $result.error = $_.Exception.Message
  Log-Step ("ERROR: " + $_.Exception.Message)
} finally {
  try {
    if ($doc) {
      switch ($App) {
        'word' { $doc.Close(0) }
        'excel' { $doc.Close($false) }
        'powerpoint' { $doc.Close() }
      }
    }
  } catch {}
  try { if ($comApp) { $comApp.Quit() } } catch {}
  Log-Step 'app quit'
  $after = @((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id)
  foreach ($id in $after) {
    if ($before -notcontains $id) { Get-Process -Id $id -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
  }
  $result.finishedAt = (Get-Date).ToString('o')
  $json = $result | ConvertTo-Json -Depth 8
  [System.IO.File]::WriteAllText($OutJson, $json, (New-Object System.Text.UTF8Encoding($false)))
  Log-Step 'json written'
}
