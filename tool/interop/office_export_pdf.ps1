<#
.SYNOPSIS
  R3/D1 互开证据：在独立子进程里用真实 Office 把样件副本导出为 PDF（带超时）。
.DESCRIPTION
  Word 的 ExportAsFixedFormat 在本机会挂起（主流程曾被阻塞十余分钟），因此导出放到子进程并加超时，
  超时即杀进程并如实记录 timedOut=true；主流程不再被 PDF 导出阻塞。
#>
param(
  [Parameter(Mandatory = $true)][ValidateSet('word', 'excel', 'powerpoint')][string]$Format,
  [Parameter(Mandatory = $true)][string]$Path,
  [Parameter(Mandatory = $true)][string]$OutPdf,
  [Parameter(Mandatory = $true)][string]$OutJson
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'win32.ps1')

$result = [ordered]@{
  format    = $Format
  path      = $Path
  outPdf    = $OutPdf
  ok        = $false
  error     = $null
  bytes     = 0
  method    = $null
  timestamp = (Get-Date).ToString('o')
}

$procName = switch ($Format) { 'word' { 'WINWORD' } 'excel' { 'EXCEL' } 'powerpoint' { 'POWERPNT' } }
$before = @((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id)
$app = $null
$doc = $null
try {
  switch ($Format) {
    'word' {
      $app = New-Object -ComObject Word.Application
      $app.Visible = $false
      $app.DisplayAlerts = 0
      $app.AutomationSecurity = 3
      $doc = $app.Documents.Open($Path, $false, $true, $false)
      $result.method = 'Word ExportAsFixedFormat(wdExportFormatPDF=17)'
      $doc.ExportAsFixedFormat($OutPdf, 17)
    }
    'excel' {
      $app = New-Object -ComObject Excel.Application
      $app.Visible = $false
      $app.DisplayAlerts = $false
      $app.AutomationSecurity = 3
      $doc = $app.Workbooks.Open($Path, 0, $true)
      $result.method = 'Excel ExportAsFixedFormat(xlTypePDF=0)'
      $doc.ExportAsFixedFormat(0, $OutPdf)
    }
    'powerpoint' {
      $app = New-Object -ComObject PowerPoint.Application
      $app.Visible = -1
      $app.DisplayAlerts = 1   # ppAlertsNone
      $doc = $app.Presentations.Open($Path, -1, 0, 0)
      $result.method = 'PowerPoint SaveAs(ppSaveAsPDF=32)'
      $doc.SaveAs($OutPdf, 32)
    }
  }
  if (Test-Path $OutPdf) {
    $result.ok = $true
    $result.bytes = (Get-Item $OutPdf).Length
  } else {
    $result.error = '导出调用返回但文件不存在'
  }
} catch {
  $result.error = $_.Exception.Message
} finally {
  try { if ($doc) { if ($Format -eq 'powerpoint') { $doc.Close() } else { $doc.Close(0) } } } catch {}
  try { if ($app) { $app.Quit() } } catch {}
  # 只结束本子进程自己拉起的应用实例，避免误杀主流程的实例
  $after = @((Get-Process -Name $procName -ErrorAction SilentlyContinue).Id)
  foreach ($id in $after) {
    if ($before -notcontains $id) { Get-Process -Id $id -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
  }
}

Write-JsonFile -Path $OutJson -Value $result -Depth 6
