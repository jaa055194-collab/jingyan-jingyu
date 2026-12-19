# Android 性能与 APK 体积采集工具

对应 Runbook PERF-2 与 U-09 的工具切片。只使用 Python 标准库、ADB 和 PowerShell 5.1；不修改产品行为，不连接真实 Provider，不读取用户数据目录。

**本目录提供采集与解析能力，不是任何真机性能通过证明。** 真实报告必须保留同 commit 的原始日志、APK SHA-256、设备、场景、样本数和墙钟窗口。Debug APK、少量 `gfxinfo` 帧或历史描述性数据不能替代 release 真机验收。原始设备日志可能含设备、进程或应用标识，公开分享前必须按 W-5 复核并脱敏。

## 1. 采集一个场景

先准备 release/AOT APK 和固定测试数据，再运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tool/perf/android_capture.ps1 `
  -Scenario street-8 `
  -DurationSeconds 60 `
  -Commit (git rev-parse HEAD) `
  -ApkPath apps/client_flutter/build/app/outputs/flutter-apk/app-arm64-v8a-release.apk `
  -OutRoot $env:TEMP/jingyu-perf
```

脚本先把控制台切到 UTF-8（含 `chcp 65001` 与 `[Console]::OutputEncoding`），避免 PowerShell 5.1 在非 UTF-8 代码页先把 ADB 的 UTF-8 原始字节解码坏；随后在 `OutRoot` 新建 `<scenario>-<commit8>-<UTC timestamp>` 目录，不覆盖旧证据，并保存：

- `device.txt` / `webview.txt`：设备、Android、ABI、分辨率、字号、刷新率和 WebView 原始信息；
- `gfx-framestats.txt` / `gfxinfo.txt` / `meminfo.txt` / `process.txt` / `crash.txt`：原始 ADB 输出；
- `capture.json`：commit、APK SHA-256、场景和实际墙钟时长；
- `result.json` / `summary.md`：解析结果。

`-Scenario cold-start` 只额外保存 `am force-stop` 和 `am start -W` 原始输出。**脚本不驱动 UI、不判断首个可用界面，也不把 `TotalTime` 当作可用 UI 时间。** 冷启动仍需由带 UI 断言的驱动执行 30 次，并把 30 个秒数写进 `capture.json` 的 `coldStartSeconds` 数组后重新解析。

`street-8` 的“8 人”只是场景标识；报告不会由场景名推断人数。测试驱动应在 `web_stats.json` 样本中记录 `shown`，并另行完成场景断言。

## 2. WebView 原始帧窗口

如果场景驱动能导出 WebView 统计，可在采集时传入 `-WebStatsPath <path>`，或把文件放到采集目录后重新运行解析器。格式：

```json
{
  "samples": [
    {"frames": 1200, "durationMs": 20000, "mode": "running", "shown": 8, "culled": 0}
  ]
}
```

- `frames` 是该窗口内**实际绘制的原始帧数**，`durationMs` 是同一窗口的墙钟毫秒数；二者必须来自同一个窗口。
- 只有 `running` / `moving` 参与 FPS。`idle` / `paused` / `hidden` 不计入分母，静止 0 帧不能被误判为低于 30fps。
- 解析器计算 `sum(frames) / sum(durationMs)`，不平均窗口 FPS，也不把 Flutter `summarizeFrames` 的帧时倒数当成 WebView 墙钟 FPS。活跃窗口总时长不得超过采集墙钟（允许 `max(50ms, 1%)` 的计时误差）；矛盾输入直接报错，不生成通过报告。
- `gfx-framestats.txt` 的每个 `PROFILEDATA` 段独立计算帧间隔后再汇总，不跨段拼接，也不静默丢弃后续段。
- 只有原始 `fps`、没有帧数/窗口时长的旧协议快照不足以做 30fps 判定，保持 `CHECK`。

### R3/W6 页面窗口来源

- 页面（协议 1.8，`hello-ack.config.statsIntervalMs=1000`）每秒发一个 `stats` 窗口；`stats.window` 带精确 `frames`、`durationMs`、`windowSeq`、`segment`，以及 `intervalsUs`（相邻两次成功渲染提交的原始整数微秒间隔，最多 600 个）。**30 fps 验收只用 `frames`/`durationMs`**，间隔数组只做卡顿诊断（P50/P95/P99、1% low）。
- Flutter 侧 `Street3DTelemetryController`（`apps/client_flutter/lib/features/world/street3d_telemetry.dart`）在内存保留最近 120 个窗口；`toWebStatsJson()` 直接产出上面格式的 `web_stats.json`，`toFrameIntervalsJsonl()` 产出逐窗口原始间隔，`toExportJson()` 产出脱敏导出（只有计数与档位）。
- 60,000 ms 内 1,799 帧是 FAIL（约 29.983 fps，一位小数显示为 30.0），1,800 帧是 PASS；单测 `test_w6_thirty_fps_boundary_uses_raw_frames_not_rounded_fps` 固定这个边界。
- 桌面 Edge（SwiftShader 或本机 GPU）只用于同机 Before/After 对照，报告里必须标 `edge-swiftshader` / `edge-hardware`；Android 实体设备、PSS/温升和双机动作 P95 仍需按本节采集。

重新解析：

```powershell
python -X utf8 tool/perf/parse_android_perf.py <capture-dir>
```

解析器读取 `utf-8-sig`，失败时回退 `utf-16`，因此兼容 Windows PowerShell 5.1 的 `Out-File` 输出。

## 3. 结果语义

每个目标单独给结果：

- `PASS`：本文件里的样本达到目标；3D 墙钟 FPS ≥30，或冷启动 30 次全部 ≤3 秒；
- `FAIL`：样本足够但目标未达到，解析器退出码为 1；
- `CHECK`：缺原始帧、窗口不足 60 秒、冷启动不足 30 次、缺 UI 时间或其它必要字段；缺值写 `null` / `unknown`，不写 0 冒充正常。

顶层 `status` 只区分 `FAIL` 与 `CHECK`。即使一次目标为 `PASS`，一次 60 秒采集也不等于完整的三轮验收，因此顶层保持 `CHECK`。PSS/RSS 不是 GPU 显存；Flutter `gfxinfo` 与 WebView FPS 分列，不混算。

## 4. APK 体积基线

```powershell
python -X utf8 tool/perf/apk_size.py <release.apk> --out-dir <new-report-dir>
```

输出 `result.json` / `summary.md`，按 `native/<abi>`、Flutter assets、licenses、three/VRM/Live2D、DEX、resources 和 other 汇总 ZIP 条目的压缩/解压大小及 APK SHA-256。ZIP entry 压缩大小之和不等于 APK 文件字节数，报告不混用这两个口径。已有 `result.json` 或 `summary.md` 时拒绝覆盖；请使用新的报告目录。

体积结果固定为 `CHECK`，`budget` 为 `null`：先建立 release/AAB 基线，再由项目批准预算。本工具不验证签名、provenance、AAB 或实际下载量，这些继续走 Android release workflow。

## 5. 自动化测试

```powershell
python -m unittest discover -s tool/perf -p 'test_*.py' -v
```

测试覆盖 UTF-8/UTF-16、CP1252 控制台下的 UTF-8 ADB 原文、多段 framestats、采集/窗口时长矛盾、idle 排除、旧 fps-only 快照、WebView 目标通过/失败、冷启动样本门槛、缺日志失败、APK 分组、无效 APK 和拒绝覆盖旧报告；Windows 另用假 ADB 验证 PowerShell 采集链。假 ADB 只验证脚本契约，不是实体机证据。
