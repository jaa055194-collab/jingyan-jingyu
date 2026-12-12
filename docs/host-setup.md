# 在 Windows 上运行宿主并连接客户端

客户端**默认引导 HTTPS**：同一设备的环回 HTTP（`http://127.0.0.1:<端口>`）始终可用；跨设备/公网默认使用**有受信证书的 HTTPS**。登录页保留「使用 HTTP（明文）」开关：用户显式开启并二次确认风险后，才允许 `http://<公网 IP 或域名>:<端口>` 直连（明文可被窃听/篡改密码、令牌、消息与附件，仅建议在可信网络/自用场景使用）。把 `http://` 改成 `https://` 不会让宿主自动提供 TLS；宿主本身仍只监听环回，公网 HTTPS 由可选反向代理提供。

## 1. 在本机启动宿主

准备 Dart SDK 3.9 或以上（可随 Flutter 安装），确认 `dart --version` 可用。以下命令从仓库根目录在 Windows PowerShell 中运行。初始化使用独立窗口；如执行策略禁止运行脚本，核对源码后可用 `powershell.exe -NoProfile -ExecutionPolicy Bypass` 打开仅本次使用的窗口，不必改系统策略。

仅在**首次部署**时初始化一个新的数据目录。已有宿主跳到日常启动，沿用原数据目录、地址和端口。若脚本找不到 SDK，可用 `-Dart` 指定 SDK 中的 `dart.exe`；Flutter 的 SDK 位于其 `bin\cache\dart-sdk` 下。

以下示例全程使用默认监听地址 `127.0.0.1` 和端口 `8787`。若机器已有其他服务占用该端口，先与管理员确认一个空闲端口并在初始化和日常启动使用同一端口；`-BindAddress` 仅在已有受信私有 HTTPS 反代指向它时使用（代理后端应指向 `127.0.0.1:<宿主端口>`）。

```powershell
$data = Join-Path $env:LOCALAPPDATA 'Jingyu\host-data'
$secret = Read-Host '设置管理员密码（至少 12 位）' -AsSecureString
try {
  $password = [System.Net.NetworkCredential]::new('', $secret).Password
  .\tool\init_host.ps1 -DataDir $data -AdminName 'Root' -AdminPassword $password `
    -BindAddress 127.0.0.1 -Port 8787
} finally {
  Remove-Variable password,secret -ErrorAction SilentlyContinue
  # init_host.ps1 会把管理员口令放进本会话环境变量；初始化结束后立即清除。
  Remove-Item Env:JINGYU_ADMIN_PASSWORD,Env:JINGYU_ADMIN_NAME -ErrorAction SilentlyContinue
}
```

初始化会打印管理员账号 ID 和一次性邀请码，然后停止临时宿主。请私下保存这些信息，不要截屏或发到群里。邀请码用于创建普通客户端账户，不是管理员密码，也不是账户 ID。

初始化完成后**关闭该初始化窗口**，为日常启动另开一个新窗口：`init_host.ps1` 会把管理员口令留在窗口的环境变量里（上面的 `finally` 已尽力清除，但关闭窗口最稳妥），不要在同一窗口继续做别的事。

日常启动时在仓库根目录重新执行下列命令。若初始化时用了其他数据目录或端口，此处对应修改。`host.env` 是配置记录，不会自动加载。

```powershell
$env:JINGYU_DATA_DIR = Join-Path $env:LOCALAPPDATA 'Jingyu\host-data'
$env:JINGYU_BIND = '127.0.0.1'
$env:JINGYU_PORT = '8787'
Set-Location .\apps\host
dart run bin/server.dart
```

源码启动默认用当前 Dart SDK 和配套的 `bin/http_worker.dart`，不必手工设置
`JINGYU_MODEL_WORKER_EXECUTABLE` 和 `JINGYU_MODEL_WORKER_PATH`。两项成对显式设置时优先；不要只设置其中一项。
入口按脚本位置查找 worker，也可从仓库根运行 `dart run apps/host/bin/server.dart`。
`Model runtime registered (worker: ...)` 只表示模型运行时已装配，不表示 Provider 可用。
默认 worker 或 SDK 路径缺失时，宿主打印 `Model runtime disabled: <原因>`，仍能提供非模型功能。

保留宿主窗口。在另一窗口运行 `Invoke-RestMethod http://127.0.0.1:<宿主端口>/api/v1/health`，确认返回 `status: ok`。**同一台电脑的客户端**可填 `http://127.0.0.1:<宿主端口>`。停止时在宿主窗口按 Ctrl+C；下次启动沿用同一数据目录、地址和端口。

## 2. 可选：让 Android 或另一台电脑访问

宿主继续监听环回地址（`127.0.0.1`），不直接对公网开端口。跨设备访问有三条路径，按推荐程度排列：

1. **推荐：公网域名 + 受信 HTTPS 反向代理。** 在宿主同机用 Caddy/Nginx 把 `https://<你的域名>` 反代到 `127.0.0.1:<宿主端口>`，安全组只放行 22/80/443。客户端填 `https://<你的域名>`（不含路径），证书必须被系统信任。中国大陆公网服务需域名 ICP 备案。完整步骤见 [Linux 部署运维手册](linux-deployment.md) 第 7 节。
2. **私有尾网 HTTPS（例如 Tailscale Serve）。** 目标设备加入同一私有 tailnet 并获准访问宿主，管理员启用 MagicDNS 和 HTTPS 证书。先运行 `tailscale serve status`：若已列出其他 HTTPS 前端（包括既有 Serve 或 Funnel 条目），**停在这里**，先与尾网管理员确认要用的前端端口，不要覆盖已有服务。确认空闲后运行（`8787` 换成实际宿主端口，前端端口与管理员确认一致，默认示例 443）：

   ```powershell
   tailscale serve --https=443 8787
   ```

   把 Serve 输出的 **`https://…ts.net` 域名（含它显示的端口）**填给另一台设备的客户端，不要填尾网 IP、代理路径或宿主后端端口。先在目标设备浏览器访问该地址加 `/api/v1/health`，确认**无需忽略证书告警**就能看到 `status: ok`。也可用现有私有 HTTPS 反向代理转发到同一环回宿主，后端保持 `127.0.0.1:<宿主端口>`，不要关闭客户端证书校验。
3. **可选：公网 IP 直连 + 明文 HTTP（用户自担风险）。** 不上反代/尾网时，可在客户端登录页打开「使用 HTTP（明文）」开关并二次确认风险，然后填 `http://<公网 IP>:<宿主端口>`。此时宿主需监听可达地址（例如 `JINGYU_BIND=0.0.0.0`）并在安全组放行该端口。**明文 HTTP 的密码、令牌、消息与附件可被同一网络或中间人读取/篡改，仅建议在可信网络/自用场景临时使用；能用 HTTPS 时请优先 HTTPS。** 未开启开关时，客户端会拒绝非环回的裸 HTTP 地址并提示改用 HTTPS 或开启开关。

无论哪条路径，先在目标设备确认 `/api/v1/health` 返回 `status: ok` 再登录。不要关闭客户端证书校验，也不要把自签证书当作受信 HTTPS。

## 3. 创建账户、登录与排查

- **新建账户**：使用未用过且未过期的邀请码，填显示名、设备名和账户密码。成功后保存展示的**账号 ID**。
- **已有账户**：填同一宿主的地址、账号 ID、设备名和账户密码，不再用邀请码。邀请码用完或过期，请让该宿主管理员签发新邀请，不要为此重建旧库。
- **`Invalid host origin; HTTPS is required`**：客户端没发出认证请求。检查地址是否是同机环回 HTTP、受信的 HTTPS origin，或已开启「使用 HTTP（明文）」开关后的公网 HTTP origin（均不含路径、查询、用户名或密码）。未开启开关时非环回裸 HTTP 会被拒绝。
- **健康检查不通**：先确认宿主已启动、端口相同；跨机再检查反代/尾网权限、证书、安全组放行和代理指向。健康检查通过后，再排查邀请码或账户凭据。

## 4. 可选：接入本机火山豆包语音（TTS/ASR）

默认宿主不接任何真实语音厂商：AI 只发文字，`/api/v1/voice/vendor-status` 返回未配置。要让本人 AI 的回复可以“朗读”（Android 客户端）并把语音转成文字，需要在本机配置一次火山豆包语音凭据。**API Key 只存本机，绝不提交到仓库。**

1. 在火山引擎控制台开通“豆包语音”并创建 API Key（新版控制台，TTS 用 `seed-tts-2.0`，ASR 用 `volc.seedasr.sauc.duration`）。本机只保存 Key，不把 Key 写进任何仓库文件、文档、截图或聊天记录。
2. 写入本机数据目录（与宿主使用的 `JINGYU_DATA_DIR` 必须一致；不设置时宿主默认读当前目录下 `data\`）：

```powershell
# 显式数据目录（推荐，与日常启动的 JINGYU_DATA_DIR 保持一致）：
$data = Join-Path $env:LOCALAPPDATA 'Jingyu\host-data'
pwsh -ExecutionPolicy Bypass -File .\tool\configure_voice.ps1 `
  -DataDir $data `
  -ApiKey (Read-Host -AsSecureString '火山豆包 API Key') `
  -Speaker 'zh_female_gaolengyujie_uranus_bigtts'

# 或从当前进程环境变量读取，避免密钥出现在 shell 参数里：
$env:JINGYU_VOICE_API_KEY = '<从本机输入，不要保存到仓库>'
pwsh -ExecutionPolicy Bypass -File .\tool\configure_voice.ps1 -FromEnvironment -DataDir $data
Remove-Item Env:JINGYU_VOICE_API_KEY
```

脚本只打印 `<redacted>` 摘要，写入 `<DataDir>\voice-vendor.json`（仅本机数据目录；仓库 `.gitignore` 也兜底忽略该文件名）。也可以用环境变量临时覆盖（不落文件）：`JINGYU_VOICE_API_KEY`、`JINGYU_VOICE_DEFAULT_SPEAKER`、`JINGYU_VOICE_TTS_RESOURCE_ID`、`JINGYU_VOICE_ASR_RESOURCE_ID`、`JINGYU_VOICE_TTS_ENDPOINT`、`JINGYU_VOICE_ASR_ENDPOINT`、`JINGYU_VOICE_MODEL`、`JINGYU_VOICE_CONSENT_REF`；见 `apps/host/lib/src/voice/doubao_voice_config.dart`。

3. 静音自检（只合成/识别字节，不播放、不打印 Key）：

```powershell
Set-Location .\apps\host
dart run tool/voice_smoke.dart --data-dir $data
```

成功时输出 JSON：`tts.audioBytes`/`tts.wav=true`/`tts.sha256` 与 `asr.transcript`（对同一段 WAV 回读文本），且 `"silent": true`。退出码 0 成功、2 未配置、1 厂商调用失败。该命令会消耗极少量厂商额度，只发送固定测试句。

4. 启动宿主后应打印 `Voice runtime registered (provider: doubao)`（未配置时为 `TTS unavailable until configured`）。登录客户端后，`GET /api/v1/voice/vendor-status` 返回 `{provider:"doubao", ttsConfigured:true, asrConfigured:true, defaultSpeakerConfigured:true}`；本人 AI 私聊里 AI 的文字消息在 Android 客户端会出现“朗读”按钮。

**边界（本切片未做，不应当作已验收）**：通话音视频管线（VAD/流式 ASR/视觉/打断/TTS 队列）、群语音房、音色创建工作台与上传试听、到期保活、转写接口的账号级配额/限流与 Android 真机音频输出。转写路由只要求登录 + 单次 ≤2 MiB/≤60s，无账号级配额，请勿对公网暴露宿主（本就应仅环回/tailnet）。

## 5. 可选：本机小模型（预判后端）

阶段五起，预判默认用 deepseek-flash（chatFast 绑定，非思考 + JSON 输出 + 1.5s 超时）。如果希望预判/记忆提取走本机模型，可在设置 →「本机小模型」登记并切换；切换只改模型绑定，不改人格和代码。

**本切片不打包、不下载推理运行时或权重。** 本机模型方案要求你在宿主同一台机器上自行运行一个 OpenAI 兼容的本地服务（例如 Ollama 或 llama.cpp server），由宿主通过 `127.0.0.1:<登记端口>/v1` 调用。设置页只登记端口、模型名与显示名，并显示脱敏端点；不显示/不保存明文密钥（本地服务通常不需要 key，宿主存公共占位 `local`）。

**例外：Kurolace 语义检索权重是随宿主内置的**（`apps/host/assets/kurolace/`，约 48 MB；开关默认关闭，开启后才加载）。部署时要把该目录随 `apps/host` 一起复制；如果放在别处，用 `JY_KUROLACE_ASSET_DIR` 指向它。不要把权重放进用户数据目录或从网络临时下载；启动与关闭状态都不加载模型。许可和 SHA-256 见 [THIRD_PARTY_NOTICES](../THIRD_PARTY_NOTICES.md) 与该目录的 `README.md`。商业分发前必须先核验上游数据集许可。

- 出站地址检查的唯一例外：只放行字面量 `127.0.0.1` + 当前 owner 已启用登记端口 + `/v1`；`localhost`、其它 `127.0.0.0/8`、`::1`、`https`、带 query/fragment、重定向一律拒绝。cloud 请求路径与既有 worker 完全不变。其他本机/内网地址仍按 NFR-05 拒绝。
- 切换/卸载：切到本机模型时保存切换前的绑定作为 fallback；卸载会删除登记并回退 fallback，无 fallback 时清除绑定（状态明确显示未配置），不会留下坏绑定。
- 已知限制：`installed` 只表示“已登记且 provider enabled”，不主动探活本机服务；本地路由当前操作该 owner 最早注册的 AI 档案（多 AI 后续扩展）；本机模型目录发现仍走云 worker 通道。

## 6. 旧版「本机作服务器」与桌面状态脚本

旧桌面一键启动/浏览器状态页可以保留，但要把它配置的 `hostLauncher` 指向当前宿主包，并继续沿用原数据目录。只升级 Android、继续运行第一期旧宿主快照，不会自动获得后续语音、群工具、朋友圈、陪伴和便利贴能力。重写前的非 Dart 旧栈不在兼容范围内。

当前宿主可用 `GET /api/v1/host/compatibility` 匿名核对协议版本和已装配模块。旧宿主升级步骤、模块对照、HTTPS 要求及语音/图片/视频压力边界见[宿主与 Android 兼容性](host-android-compatibility.md)。

## 7. Linux 部署（阿里云轻量 2C2G 等）

宿主也可以运行在 Linux（Alibaba Cloud Linux 3、Ubuntu 22.04/24.04 等 systemd 发行版）：`apps/host` 用 Dart 运行，数据目录与 Windows 相同，但 KEK 改为 0600 的 POSIX 文件（不再使用 DPAPI），因此**不能只复制 `host.sqlite.kek`**，换平台/换机请用加密迁移包（`tool/host_migrate.dart export/import`）迁移数据与密钥。

- 完整步骤（安装 Dart、systemd 服务、首次初始化、防火墙最小放行、域名/TLS、ICP 备案、备份 timer、迁移与回滚、验收清单、2C2G 资源注意）：见 [Linux 部署运维手册](linux-deployment.md)。
- 一键安装脚本：`sudo bash tool/install_host_linux.sh [--skip-service] [--prefix ...] [--data-dir ...]`；默认安装并启用每日加密备份 timer（需先配置 root-only 口令，`--without-backup-timer` 可跳过），健康巡检/告警与月度恢复演练单元在 `tool/systemd/`。默认还会写入 systemd `MemoryHigh`/`MemoryMax` drop-in；`--memory-max <size>` 可显式指定（不得大于 `MemTotal-256MiB`），`--no-memory-limit` 保持升级前的无上限行为。计算、修改/移除和 OOM/restart 后果见 [Linux 部署运维手册](linux-deployment.md) 第 4.1 节。
- Linux 包检查与真实宿主冒烟由 CI 的 `linux-host`（`ubuntu-latest`）执行：`bash tool/check_linux.sh`；本机 Linux 可用 `bash tool/linux_host_smoke.sh` 复核。
- 客户端默认引导 HTTPS：同机环回 HTTP 始终可用，跨设备/公网默认受信 HTTPS；登录页「使用 HTTP（明文）」开关经风险二次确认后，才允许公网 IP 直连明文 HTTP（用户自担风险）。自签 `https://<IP>` 不被当作受信证书。
- Windows 专属的停机恢复工具 `apps/host/tool/age_sqlite_recovery.dart` 在 Linux 不适用；Linux 请使用 `host_migrate.dart`。
