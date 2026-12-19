<#
.SYNOPSIS
  R3/D1 (3/3) 互开证据：单个 Microsoft Office 应用、单个阶段（open / reopen）的执行器。
.DESCRIPTION
  由 office_interop.ps1 以子进程 + 超时方式调用：每个阶段都用全新的应用实例。
  - open   ：打开样件副本（不保存），读回语义，PrintWindow 抓真实窗口截图。
  - reopen ：打开 office_save.ps1 另存出来的文件（只读），读回语义并抓「修改后」窗口截图。
  「修改并另存」本身在 office_save.ps1（最小脚本）里做：在本机把窗口捕获/枚举辅助与
  SaveAs2 放在同一进程时，Word 的另存会挂起。
  每一步都写入 <TempDir>/office-app-<app>-<phase>.log。
  只写 --out-json 指定的 JSON 与 screenshots/ 下新增 PNG，不改样件。
#>
param(
  [Parameter(Mandatory = $true)][ValidateSet('word', 'excel', 'powerpoint')][string]$App,
  [Parameter(Mandatory = $true)][ValidateSet('open', 'reopen')][string]$Phase,
  [Parameter(Mandatory = $true)][string]$RepoRoot,
  [Parameter(Mandatory = $true)][string]$TempDir,
  [Parameter(Mandatory = $true)][string]$OutJson
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'win32.ps1')

$evidence = Join-Path $RepoRoot 'apps\client_flutter\evidence\r3\batch1\D1'
$samples = Join-Path $evidence 'samples'
$officeDir = Join-Path $evidence 'office'
$shotDir = Join-Path $evidence 'screenshots'
foreach ($d in @($officeDir, $shotDir, $TempDir)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

$logFile = Join-Path $TempDir ("office-app-{0}-{1}.log" -f $App, $Phase)
function Log-Step([string]$Message) {
  Add-Content -Path $logFile -Value ("{0} [{1}/{2}] {3}" -f (Get-Date -Format 'HH:mm:ss'), $App, $Phase, $Message)
}
Remove-Item $logFile -ErrorAction SilentlyContinue
Log-Step 'start'
$runStamp = (Get-Date -Format 'yyyyMMddHHmmss') + '-' + (Get-Random -Maximum 100000)
Log-Step ("runStamp=$runStamp")

foreach ($dir in @($TempDir, $officeDir)) {
  Get-ChildItem -Path $dir -Force -Filter '~$*' -ErrorAction SilentlyContinue | ForEach-Object {
    try { Remove-Item $_.FullName -Force; Log-Step ("removed stale owner file " + $_.Name) } catch { Log-Step ("owner file remove failed: " + $_.Exception.Message) }
  }
}

$procName = switch ($App) { 'word' { 'WINWORD' } 'excel' { 'EXCEL' } 'powerpoint' { 'POWERPNT' } }
$before = @((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id)
$comApp = $null
$out = [ordered]@{
  app       = $App
  phase     = $Phase
  startedAt = (Get-Date).ToString('o')
  appInfo   = $null
  data      = $null
  error     = $null
}

function Get-NewPid {
  $after = @((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id)
  $new = @($after | Where-Object { $before -notcontains $_ })
  if ($new.Count -gt 0) { return [int]$new[0] }
  return 0
}

function Get-ExeVersion {
  param([string]$Dir, [string]$Exe)
  $p = Join-Path $Dir $Exe
  if (Test-Path $p) {
    $vi = (Get-Item $p).VersionInfo
    return [pscustomobject]@{ path = $p; productVersion = $vi.ProductVersion; fileVersion = $vi.FileVersion }
  }
  return [pscustomobject]@{ path = $p; productVersion = $null; fileVersion = $null }
}

function Get-DialogsForApp {
  param([int]$ProcessId)
  if ($ProcessId -le 0) { return @() }
  return @(Get-AppDialogs -ProcessId $ProcessId)
}

function Resolve-MainWindow {
  param([int]$ProcessId, [string]$FallbackTitle)
  $wins = @(Get-AppWindows -ProcessId $ProcessId | Where-Object { $_.visible -and $_.title })
  if ($FallbackTitle) {
    $hit = $wins | Where-Object { $_.title -like "*$FallbackTitle*" } | Select-Object -First 1
    if ($hit) { return [IntPtr]$hit.hwnd }
  }
  if ($wins.Count -gt 0) { return [IntPtr]$wins[0].hwnd }
  return [IntPtr]::Zero
}

try {
  switch ($App) {
    'word' {
      $comApp = New-Object -ComObject Word.Application
      $appPid = Get-NewPid
      $comApp.Visible = $true
      $comApp.DisplayAlerts = 0
      $comApp.AutomationSecurity = 3
      $info = [ordered]@{
        name = 'Microsoft Word'; version = $comApp.Version; build = $comApp.Build
        exe = (Get-ExeVersion -Dir $comApp.Path -Exe 'WINWORD.EXE'); pid = $appPid
      }
      try { $info['language'] = $comApp.Language } catch { $info['language'] = $null }
      $out['appInfo'] = $info
      Log-Step "app started pid=$appPid version=$($comApp.Version)"

      if ($Phase -eq 'open') {
        $copy = Join-Path $TempDir ('word-open-' + $runStamp + '.docx')
        Copy-Item (Join-Path $samples 'sample.docx') $copy -Force
        $doc = $comApp.Documents.Open($copy, $false, $false, $false)
        $shotName = 'office-word-open.png'
      } else {
        $copy = Join-Path $officeDir 'word-mod.docx'
        $doc = $comApp.Documents.Open($copy, $false, $true)
        $shotName = 'office-word-modified.png'
      }
      Log-Step "document opened ($copy)"
      $view = $doc.ActiveWindow.View
      $view.Type = 3
      $view.Zoom.Percentage = 100
      $hwnd = [IntPtr]$comApp.ActiveWindow.Hwnd
      Show-AppWindow -Hwnd $hwnd
      Log-Step 'window placed'
      $paras = @()
      for ($i = 1; $i -le $doc.Paragraphs.Count; $i++) {
        $p = $doc.Paragraphs.Item($i)
        $t = $p.Range.Text
        $paras += [pscustomobject]@{
          index            = $i
          styleNameLocal   = $p.Style.NameLocal
          outlineLevel     = [int]$p.OutlineLevel
          listType         = [int]$p.Range.ListFormat.ListType
          listString       = $p.Range.ListFormat.ListString
          length           = $t.Length
          verticalTabCount = ([regex]::Matches($t, "`v")).Count
          textEscaped      = (Escape-WordText $t)
        }
      }
      Log-Step "paragraphs dumped ($($paras.Count))"
      $data = [ordered]@{
        documentName   = $doc.Name
        documentPath   = $copy
        readOnly       = ($Phase -eq 'reopen')
        paragraphCount = $doc.Paragraphs.Count
        sectionCount   = $doc.Sections.Count
        wordCount      = $doc.Words.Count
        contentLength  = $doc.Content.Text.Length
        paragraphs     = $paras
        dialogsVisible = @(Get-DialogsForApp -ProcessId $appPid)
      }
      $data['screenshot'] = Capture-AppWindow -Hwnd $hwnd -OutFile (Join-Path $shotDir $shotName)
      Log-Step 'screenshot captured'
      $out['data'] = $data
      $doc.Close(0)
      Log-Step 'document closed'
    }

    'excel' {
      $comApp = New-Object -ComObject Excel.Application
      $appPid = Get-NewPid
      $comApp.Visible = $true
      $comApp.DisplayAlerts = $false
      $comApp.AskToUpdateLinks = $false
      $comApp.AutomationSecurity = 3
      $out['appInfo'] = [ordered]@{
        name = 'Microsoft Excel'; version = $comApp.Version; build = $comApp.Build
        exe = (Get-ExeVersion -Dir $comApp.Path -Exe 'EXCEL.EXE'); pid = $appPid
      }
      Log-Step "app started pid=$appPid version=$($comApp.Version)"

      function Get-SheetDump {
        param($Worksheet)
        $ur = $Worksheet.UsedRange
        $rows = $ur.Rows.Count
        $cols = $ur.Columns.Count
        $firstRow = $ur.Row
        $firstCol = $ur.Column
        $cells = @()
        for ($r = 0; $r -lt $rows; $r++) {
          for ($c = 0; $c -lt $cols; $c++) {
            $cell = $Worksheet.Cells.Item($firstRow + $r, $firstCol + $c)
            $rawValue = $cell.Value2
            $valueText = $null
            if ($null -ne $rawValue) { $valueText = [string]$rawValue }
            $cells += [pscustomobject]@{
              address      = $cell.Address($false, $false)
              text         = $cell.Text
              value2       = $valueText
              formula      = $cell.Formula
              hasFormula   = [bool]$cell.HasFormula
              numberFormat = $cell.NumberFormat
            }
          }
        }
        return [ordered]@{
          name      = $Worksheet.Name
          usedRange = $ur.Address($false, $false)
          rows      = $rows
          columns   = $cols
          cells     = $cells
        }
      }

      if ($Phase -eq 'open') {
        $copy = Join-Path $TempDir ('excel-open-' + $runStamp + '.xlsx')
        Copy-Item (Join-Path $samples 'sample.xlsx') $copy -Force
        $wb = $comApp.Workbooks.Open($copy, 0, $false)
        $shotName = 'office-excel-open.png'
      } else {
        $copy = Join-Path $officeDir 'excel-mod.xlsx'
        $wb = $comApp.Workbooks.Open($copy, 0, $true)
        $shotName = 'office-excel-modified.png'
      }
      Log-Step "workbook opened ($copy)"
      $comApp.CalculateFullRebuild()
      Log-Step 'recalculated'
      $sheets = @()
      for ($i = 1; $i -le $wb.Worksheets.Count; $i++) {
        $ws = $wb.Worksheets.Item($i)
        $ws.Columns.AutoFit() | Out-Null
        $sheets += (Get-SheetDump -Worksheet $ws)
      }
      Log-Step "sheets dumped ($($sheets.Count))"
      $wb.Worksheets.Item(1).Activate()
      $comApp.ActiveWindow.Zoom = 100
      $wb.Application.Range('A1').Select() | Out-Null
      $hwnd = [IntPtr]$comApp.Hwnd
      if ($hwnd -eq [IntPtr]::Zero) { $hwnd = Resolve-MainWindow -ProcessId $appPid -FallbackTitle $wb.Name }
      Show-AppWindow -Hwnd $hwnd
      $data = [ordered]@{
        workbookName   = $wb.Name
        workbookPath   = $copy
        readOnly       = ($Phase -eq 'reopen')
        sheetCount     = $wb.Worksheets.Count
        calculation    = $comApp.Calculation
        sheets         = $sheets
        dialogsVisible = @(Get-DialogsForApp -ProcessId $appPid)
      }
      $data['screenshot'] = Capture-AppWindow -Hwnd $hwnd -OutFile (Join-Path $shotDir $shotName)
      Log-Step 'screenshot captured'
      $out['data'] = $data
      $wb.Close($false)
      Log-Step 'workbook closed'
    }

    'powerpoint' {
      $comApp = New-Object -ComObject PowerPoint.Application
      $appPid = Get-NewPid
      $comApp.Visible = -1
      $comApp.DisplayAlerts = 1   # ppAlertsNone（PowerPoint 的枚举不是 0）
      $ppInfo = [ordered]@{
        name = 'Microsoft PowerPoint'; version = $comApp.Version
        exe = (Get-ExeVersion -Dir $comApp.Path -Exe 'POWERPNT.EXE'); pid = $appPid
      }
      try { $ppInfo['build'] = $comApp.Build } catch { $ppInfo['build'] = $null }
      $out['appInfo'] = $ppInfo
      Log-Step "app started pid=$appPid version=$($comApp.Version)"

      function Get-PresentationDump {
        param($Presentation)
        $slides = @()
        for ($i = 1; $i -le $Presentation.Slides.Count; $i++) {
          $s = $Presentation.Slides.Item($i)
          $shapes = @()
          for ($j = 1; $j -le $s.Shapes.Count; $j++) {
            $sh = $s.Shapes.Item($j)
            $hasTextFrame = ([int]$sh.HasTextFrame -eq -1)
            $text = ''
            if ($hasTextFrame -and ([int]$sh.TextFrame.HasText -eq -1)) { $text = $sh.TextFrame.TextRange.Text }
            $shapes += [pscustomobject]@{
              index        = $j
              name         = $sh.Name
              type         = [int]$sh.Type
              hasTextFrame = $hasTextFrame
              textEscaped  = (Escape-WordText $text)
            }
          }
          $slides += [pscustomobject]@{ index = $i; shapeCount = $s.Shapes.Count; shapes = $shapes }
        }
        return [ordered]@{
          slideCount  = $Presentation.Slides.Count
          slideWidth  = $Presentation.PageSetup.SlideWidth
          slideHeight = $Presentation.PageSetup.SlideHeight
          slides      = $slides
        }
      }

      if ($Phase -eq 'open') {
        $copy = Join-Path $TempDir ('powerpoint-open-' + $runStamp + '.pptx')
        Copy-Item (Join-Path $samples 'sample.pptx') $copy -Force
        $pres = $comApp.Presentations.Open($copy, 0, 0, -1)
        $shotName = 'office-powerpoint-open.png'
      } else {
        $copy = Join-Path $officeDir 'powerpoint-mod.pptx'
        $pres = $comApp.Presentations.Open($copy, -1, 0, -1)
        $shotName = 'office-powerpoint-modified.png'
      }
      Log-Step "presentation opened ($copy)"
      $hwnd = [IntPtr]$comApp.HWND
      if ($hwnd -eq [IntPtr]::Zero) { $hwnd = Resolve-MainWindow -ProcessId $appPid -FallbackTitle $pres.Name }
      Show-AppWindow -Hwnd $hwnd
      $data = Get-PresentationDump -Presentation $pres
      $data['presentationName'] = $pres.Name
      $data['presentationPath'] = $copy
      $data['readOnly'] = ($Phase -eq 'reopen')
      $data['dialogsVisible'] = @(Get-DialogsForApp -ProcessId $appPid)
      Log-Step "slides dumped ($($data['slideCount']))"
      $data['screenshot'] = Capture-AppWindow -Hwnd $hwnd -OutFile (Join-Path $shotDir $shotName)
      Log-Step 'screenshot captured'
      $out['data'] = $data
      $pres.Close()
      Log-Step 'presentation closed'
    }
  }
} catch {
  $out['error'] = $_.Exception.Message
  Log-Step ("ERROR: " + $_.Exception.Message)
} finally {
  try {
    if ($comApp) {
      switch ($App) {
        'word' { $comApp.Quit(0) }
        'excel' { $comApp.Quit() }
        'powerpoint' { $comApp.Quit() }
      }
    }
  } catch {}
  Log-Step 'app quit'
  $after = @((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id)
  foreach ($id in $after) {
    if ($before -notcontains $id) { Get-Process -Id $id -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
  }
  $out['finishedAt'] = (Get-Date).ToString('o')
  Write-JsonFile -Path $OutJson -Value $out -Depth 14
  Log-Step 'json written'
}
