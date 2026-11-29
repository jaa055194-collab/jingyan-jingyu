# 本机豆包语音厂商配置（一次写本机数据目录，绝不进仓库）
#
# 用法（在仓库根目录执行）：
#   pwsh -ExecutionPolicy Bypass -File .\tool\configure_voice.ps1 `
#     -ApiKey (Read-Host -AsSecureString '火山豆包 API Key') `
#     -Speaker 'zh_female_gaolengyujie_uranus_bigtts'
#
# 也可以从当前进程环境变量读取（避免交互式参数进 shell 历史）：
#   $env:JINGYU_VOICE_API_KEY = '...'
#   pwsh -ExecutionPolicy Bypass -File .\tool\configure_voice.ps1 -FromEnvironment
#
# 配置写到 <DataDir>\voice-vendor.json；默认 DataDir =
# %LOCALAPPDATA%\Jingyu\host-data（与 docs/host-setup.md 的宿主数据目录一致）。
# 该文件只在当前 Windows 用户可读写；脚本只打印脱敏摘要，不打印密钥。
# 宿主启动时自动读取；环境变量 JINGYU_VOICE_API_KEY 等可临时覆盖（见
# apps/host/lib/src/voice/doubao_voice_config.dart）。

[CmdletBinding()]
param(
  # 与宿主数据目录保持一致：显式 -DataDir > JINGYU_DATA_DIR > LOCALAPPDATA 默认。
  [string]$DataDir = $(if ($env:JINGYU_DATA_DIR) {
      $env:JINGYU_DATA_DIR
    } else {
      Join-Path $env:LOCALAPPDATA 'Jingyu\host-data'
    }),
  [SecureString]$ApiKey,
  [switch]$FromEnvironment,
  [string]$Speaker = 'zh_female_gaolengyujie_uranus_bigtts',
  [string]$VoiceModel = 'seed-tts-2.0-standard',
  [string]$TtsResourceId = 'seed-tts-2.0',
  [string]$AsrResourceId = 'volc.seedasr.sauc.duration',
  [string]$TtsEndpoint = 'wss://openspeech.bytedance.com/api/v3/tts/bidirection',
  [string]$AsrEndpoint = 'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_nostream',
  [string]$ConsentRef = 'local-owner-doubao-voice',
  # 客户端当前只播放 mp3/wav（pcm/ogg_opus 会 503），因此不在此处允许。
  [ValidateSet('mp3', 'wav')]
  [string]$Format = 'mp3',
  [ValidateSet(8000, 16000, 22050, 24000, 32000, 44100, 48000)]
  [int]$SampleRate = 24000,
  [switch]$StatusOnly
)

$ErrorActionPreference = 'Stop'
$path = Join-Path $DataDir 'voice-vendor.json'

if ($StatusOnly) {
  if (Test-Path $path) {
    $existing = Get-Content $path -Raw | ConvertFrom-Json
    Write-Host "voice-vendor.json present at $path"
    Write-Host "配置项：speaker=$($existing.defaultSpeaker); tts=$($existing.ttsResourceId); asr=$($existing.asrResourceId); key=$(if ($existing.apiKey) { '<redacted>' } else { '缺失' })"
  } else {
    Write-Host "未配置：$path 不存在"
    exit 2
  }
  exit 0
}

if ($FromEnvironment) {
  if (-not $env:JINGYU_VOICE_API_KEY) {
    throw '环境变量 JINGYU_VOICE_API_KEY 为空；不要把它写进仓库文件。'
  }
  $plain = $env:JINGYU_VOICE_API_KEY
} elseif ($ApiKey) {
  $plain = [System.Net.NetworkCredential]::new('', $ApiKey).Password
} else {
  throw '请传 -ApiKey（SecureString）或 -FromEnvironment；密钥不会从仓库读取。'
}

try {
  if ([string]::IsNullOrWhiteSpace($plain) -or $plain.Length -gt 512) {
    throw 'API Key 为空或过长。'
  }
  New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
  $payload = [ordered]@{
    apiKey         = $plain
    ttsResourceId  = $TtsResourceId
    asrResourceId  = $AsrResourceId
    ttsEndpoint    = $TtsEndpoint
    asrEndpoint    = $AsrEndpoint
    defaultSpeaker = $Speaker
    voiceModel     = $VoiceModel
    consentRef     = $ConsentRef
    params         = [ordered]@{ format = $Format; sample_rate = $SampleRate }
  }
  $json = $payload | ConvertTo-Json -Depth 4
  [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
  # 尽力收紧 ACL：去掉继承并只授予当前用户。icacls 不可用/失败时保留数据
  # 目录自身 ACL（LOCALAPPDATA 通常已限制到当前用户），并明确提示而非谎报。
  $aclTightened = $false
  try {
    icacls $path /inheritance:r /grant:r "$($env:USERNAME):(F)" *> $null
    $aclTightened = ($LASTEXITCODE -eq 0)
  } catch {
    $aclTightened = $false
  }
  Write-Host "已写入本机配置：$path"
  Write-Host "provider=doubao; speaker=$Speaker; apiKey=<redacted>; 该文件不得提交到仓库。"
  if ($aclTightened) {
    Write-Host '文件 ACL 已收紧为当前用户。'
  } else {
    Write-Host '提示：未能收紧文件 ACL，已保留数据目录默认权限；请确认数据目录位于当前用户目录。'
  }
} finally {
  if ($plain) { $plain = $null }
}
