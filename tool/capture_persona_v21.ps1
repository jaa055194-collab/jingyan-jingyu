# 阶段五（人格 v2.1）Before/After UI 截图复跑脚本。
#
# 用法（在仓库任意位置执行，路径可为绝对/相对路径）：
#   pwsh -File tool/capture_persona_v21.ps1 -AppDir <apps/client_flutter 绝对路径> -Phase before -OutDir <绝对输出目录>
#
# AppDir 必须包含 evidence/phase-persona-v21/persona_v21_capture_test.dart
# （基线树需先把同一驱动原样复制进去；驱动只依赖基线已存在的组件）。
# 同一视口 390x844 / DPR 1 / 浅色主题 / 同一合成 fixture / 同一导航与锚点。
param(
  [Parameter(Mandatory = $true)][string]$AppDir,
  [Parameter(Mandatory = $true)][ValidateSet('before', 'after')][string]$Phase,
  [Parameter(Mandatory = $true)][string]$OutDir
)
$ErrorActionPreference = 'Stop'

$AppDir = (Resolve-Path -LiteralPath $AppDir).Path
$OutDir = [System.IO.Path]::GetFullPath($OutDir)
$driver = Join-Path $AppDir 'evidence/phase-persona-v21/persona_v21_capture_test.dart'
if (-not (Test-Path -LiteralPath $driver)) {
  throw "找不到驱动：$driver"
}

$cjk = 'C:/Windows/Fonts/simhei.ttf'
if (-not (Test-Path -LiteralPath $cjk)) { throw "找不到中文字体：$cjk" }
$flutter = (Get-Command flutter -ErrorAction Stop).Source
$flutterRoot = Split-Path -Parent (Split-Path -Parent $flutter)
$icons = Join-Path $flutterRoot 'bin/cache/artifacts/material_fonts/materialicons-regular.otf'
if (-not (Test-Path -LiteralPath $icons)) { throw "找不到 MaterialIcons 字体：$icons" }

Write-Host "driver  = $driver"
Write-Host "phase   = $Phase"
Write-Host "output  = $OutDir"

Push-Location $AppDir
try {
  & flutter test --no-pub --reporter expanded `
    evidence/phase-persona-v21/persona_v21_capture_test.dart `
    "--dart-define=CAPTURE_DIR=$($OutDir -replace '\\', '/')" `
    "--dart-define=CAPTURE_PHASE=$Phase" `
    "--dart-define=CAPTURE_CJK_FONT=$cjk" `
    "--dart-define=CAPTURE_ICON_FONT=$($icons -replace '\\', '/')"
  if ($LASTEXITCODE -ne 0) { throw "截图运行失败，退出码 $LASTEXITCODE" }
} finally {
  Pop-Location
}

Write-Host ''
Write-Host '截图 SHA-256：'
Get-ChildItem -LiteralPath (Join-Path $OutDir $Phase) -Filter *.png | Sort-Object Name | ForEach-Object {
  $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
  Write-Host ("{0}  {1}" -f $hash, $_.Name)
}