# 对每个 Dart 包运行 pub get、analyze、test。任一失败则退出码非 0。
# 用法：在仓库根目录执行 powershell -ExecutionPolicy Bypass -File tool/check.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

$dart = $null
$cmd = Get-Command dart -ErrorAction SilentlyContinue
if ($cmd) { $dart = $cmd.Source }
if (-not $dart) {
  $fallback = Join-Path $env:LOCALAPPDATA 'Programs\Flutter\flutter\bin\cache\dart-sdk\bin\dart.exe'
  if (Test-Path $fallback) { $dart = $fallback } else { throw '找不到 dart，请先安装 Flutter/Dart SDK' }
}

$packages = @(
  'packages/jingyu_core',
  'packages/jingyu_protocol',
  'packages/jingyu_host_kit',
  'packages/jingyu_client_kit',
  'packages/jingyu_net_guard',
  'packages/jingyu_live2d_web',
  'packages/jingyu_plugin_runtime',
  'packages/jingyu_documents',
  'packages/jingyu_tool_adapter',
  'packages/jingyu_document_pipeline',
  'apps/host'
)

$failed = @()
foreach ($p in $packages) {
  $dir = Join-Path $root $p
  Write-Host "=== $p ==="
  Push-Location $dir
  try {
    $pubArgs = @('pub', 'get')
    if (Test-Path (Join-Path $dir 'pubspec.lock')) { $pubArgs += '--enforce-lockfile' }
    & $dart @pubArgs | Out-Null
    if ($LASTEXITCODE -ne 0) { $failed += "$p (pub get)"; continue }
    & $dart analyze --fatal-infos
    if ($LASTEXITCODE -ne 0) { $failed += "$p (analyze)"; continue }
    & $dart test
    if ($LASTEXITCODE -ne 0) { $failed += "$p (test)" }
  } finally {
    Pop-Location
  }
}

# The viewer's protocol behaviour, hot-switch scenes and texture budget need a
# JavaScript runtime; the GitHub windows-latest image provides Node.js.
$node = Get-Command node -ErrorAction SilentlyContinue
if (-not $node) {
  $failed += 'node (viewer protocol, hot switch and texture budget tests)'
} else {
  Write-Host '=== packages/jingyu_live2d_web (viewer, motion, behaviour, physics, pose, texture budget, hot scene, switcher) ==='
  Push-Location (Join-Path $root 'packages/jingyu_live2d_web')
  try {
    & $node.Source --test test/viewer_behavior.test.cjs test/motion.test.cjs test/behavior.test.cjs test/physics.test.cjs test/pose.test.cjs test/texture_budget.test.cjs test/hot_scene.test.cjs test/switcher.test.cjs
    if ($LASTEXITCODE -ne 0) { $failed += 'jingyu_live2d_web (node tests)' }
  } finally {
    Pop-Location
  }
}

Write-Host '=== tool/perf (Android performance and APK size contract tests) ==='
$python = Get-Command python -ErrorAction SilentlyContinue
if (-not $python) {
  $failed += 'python (performance tool contract tests)'
} else {
  Push-Location $root
  try {
    & $python.Source -m unittest discover -s tool/perf -p 'test_*.py'
    if ($LASTEXITCODE -ne 0) { $failed += 'tool/perf (python contract tests)' }
    & $python.Source -m unittest discover -s tool -p 'test_check_release_apk_licenses.py'
    if ($LASTEXITCODE -ne 0) { $failed += 'tool (release APK license tests)' }
    & $python.Source -m unittest discover -s tool -p 'test_android_release_pipeline.py'
    if ($LASTEXITCODE -ne 0) { $failed += 'tool (Android release pipeline tests)' }
    & $python.Source -m unittest discover -s tool -p 'test_stage_app_update_release.py'
    if ($LASTEXITCODE -ne 0) { $failed += 'tool (app-update release staging tests)' }
    & $python.Source -m unittest discover -s tool -p 'test_summarize_flutter_test_json.py'
    if ($LASTEXITCODE -ne 0) { $failed += 'tool (Flutter integration JSON summary tests)' }
    & $python.Source -m unittest discover -s tool -p 'test_verify_unsigned_release.py'
    if ($LASTEXITCODE -ne 0) { $failed += 'tool (unsigned Android release tests)' }
    & $python.Source -m unittest discover -s tool -p 'test_android_integration_scripts.py'
    if ($LASTEXITCODE -ne 0) { $failed += 'tool (Android integration script tests)' }
    & $python.Source -m unittest discover -s tool -p 'test_*private_dsh*.py'
    if ($LASTEXITCODE -ne 0) { $failed += 'tool (private DSH staging/build/APK gate tests)' }
  } finally {
    Pop-Location
  }
}

Write-Host '=== tool/architecture (host module import policy) ==='
if (-not $python) {
  $failed += 'python (architecture import policy)'
} else {
  Push-Location $root
  try {
    & $python.Source tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json --baseline tool/architecture/import_baseline.json --fail-on-new
    if ($LASTEXITCODE -ne 0) { $failed += 'tool/architecture (new cross-module imports)' }
    & $python.Source -m unittest discover -s tool/architecture -p 'test_*.py'
    if ($LASTEXITCODE -ne 0) { $failed += 'tool/architecture (import policy tests)' }
  } finally {
    Pop-Location
  }
}

if ($failed.Count -gt 0) {
  Write-Host "FAILED: $($failed -join ', ')" -ForegroundColor Red
  exit 1
}
Write-Host 'ALL CHECKS PASSED' -ForegroundColor Green
