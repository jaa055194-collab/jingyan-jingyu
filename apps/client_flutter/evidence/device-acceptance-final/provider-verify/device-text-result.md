# device-text-result.md — 真机文本 API（S2 真实模型回复）验证记录

- 时间：2026-12-02 19:27–19:42（Asia/Shanghai）
- 设备：HUAWEI <redacted-device> / Android 12，App 前台在线（`已连接`），全程静音（未播放任何声音、未改音量/DND）
- 宿主：`http://127.0.0.1:18981` health ok；验收期间宿主于 19:26:59 重启（`logs/host-server.log`：`Voice runtime registered (provider: doubao)`）；`adb reverse tcp:18981` 在 19:27 发现丢失，已恢复（`UsbFfs tcp:18981 tcp:18981`）
- 账号/会话：FinalQA ↔ AhJing canonical 1:1（`私聊`，已连接）；**未卸载/未重置 App**；验收前 canonical 会话已有 3 条消息（seq1 owner 测试句、seq2 AI `嗯……`、seq3 AI `你好，我是AhJing…` = 宿主侧 S2 测试的 136-token 回复）

## 1. 发送记录与结果

### 发送 1（ASCII，简单句）
- 发送文本：`Hello-from-device-real-model-1`
- 发送时间：**19:31:26**（本地，Asia/Shanghai）＝ DB `sent_at` `2026-12-02T11:31:26.536Z`，owner message seq=4
- 设备 UI 结果：用户消息正常显示；AI 只出现 S1 filler **`嗯……`**（DB seq=5，`2026-12-02T11:31:28.232Z`，AI sender），**没有 S2 回复文本**
- 宿主侧状态（只读 DB）：`owner_reply_attempts` 该消息 `status=failed`，`safe_failure_code=modelUnavailable`；`usage_ledger` 该 request `input/output/total_tokens=null`、`source_usage_unknown=1`（未取得 S2 用量）
- 客户端横幅：Lead 侧观察到红色 `TimeoutException after 0:00:15 Future not completed` 横幅；本次抓取的前后截图中该横幅已不可见（未能截到，如实记录）

### 发送 2（复杂英文，应路由 S2）
- 发送文本：`Why do people sometimes feel lonely even when they are surrounded by friends? Please explain briefly in Chinese.`
- 发送时间：**19:36:52**（本地）＝ DB owner message seq=6
- 设备 UI 结果：用户消息正常显示（已发送）；AI 仍只出现 **`嗯……`**（DB seq=7，AI sender），**没有 S2 回复文本**
- 宿主侧状态（只读 DB）：`owner_reply_attempts` 该消息 `status=failed`，`safe_failure_code=unavailable`；`usage_ledger` **没有新增该 request 的 token 行**（无 S2 用量）
- 客户端横幅：最终截图/dump（19:39:42 与 19:41:22）**未出现红色 TimeoutException 文案**（可能已自动消失；未隐藏/未清理，按原样截图）
- 消息可见性（最终 UI dump）：`[嗯……]`、`[Why do people sometimes feel lonely ...]`、`[嗯……]` —— 无真实中文 S2 回复

## 2. 结论（设备侧）

**设备侧真实模型（S2）回复：未观察到（本次 2 次发送均失败）。**
- 宿主侧参考：同一绑定/预算配置下，**宿主侧**发起的 S2 测试请求已完成，`owner_reply_attempts.status=completed`、`usage_ledger.total_tokens=136`（input 76 / output 60）、最终回复 seq3 在设备聊天中可见 `你好，我是AhJing，一个温柔安静的AI助手，很高兴在这里陪你聊聊天。`（对应 Lead 所述 host-side 136 tokens / source=s2）。
- 设备触发的两次请求分别失败为 `modelUnavailable` 与 `unavailable`，均无 S2 token 记录；客户端表现为 S1 filler `嗯……`（以及 Lead 观察到的 Red TimeoutException 横幅一次）。
- 这说明：**宿主侧真实文本链路本身通过**（有 136-token 完成记录与可读回复），但**设备→宿主触发的 S2 请求当前失败**（疑与 19:26:59 宿主重启后模型 worker/路由不可用有关；仅为现象推断，需 Host 侧确认）。**不写"真机真实模型回复已通过"**。

## 3. 证据文件（本目录）

| 文件 | 说明 |
|---|---|
| `device-text-before-send.png` / `.xml` | 发送前 canonical 聊天：3 条历史消息（含宿主侧 S2 回复），`已连接`、在线、情绪天气条 `你：晴 · AhJing：未记录` |
| `device-text-pres2-before-send.png` | 发送 2 前状态截图 |
| `device-text-reply.png` / `.xml` | 发送 1 后状态（S1 filler `嗯……`；截图含长按菜单则已重拍） |
| `device-text-s2-reply.png` / `.xml` | 发送 2 后最终状态（用户复杂句 + `嗯……`，无 S2 中文回复；无红色横幅） |
| `device-text-run.log` | 时间线：发送时间、轮询可见文本、DB 检查（含每次 poll 的 UI 文本） |
| `db-after-send.txt` / `db-after-refresh.txt` / `db-after-s2.txt` | 只读 `messages` 计数/seq（canonical：3→5→7；group 9 不变） |
| `db-attempts.txt` / `db-attempts-s2.txt` | 只读 `owner_reply_attempts`（失败状态/失败码）与 `usage_ledger`（136 tokens 行；无设备请求 token 行） |
| `db-provider-probe.txt` | 只读 DB 探头输出（messages meta 无正文、attempts、usage、activity） |

## 4. 其它观察（无音频）

- 情绪天气条在重启/重连后仍显示 `你：晴 · AhJing：未记录` → CR-04 宿主持久化旁证（与最终验收一致）。
- 全程无音频播放；未点「朗读」按钮（长按菜单中「朗读」仅出现在菜单里，未点击）。
- 宿主 `host-server.log` 显示 19:26:59 重启且 `Voice runtime registered (provider: doubao)`（voice 已配置，供后续语音票使用；本次未验证 TTS 播放）。

## 5. 待 Lead/Host 侧确认

1. 19:26:59 宿主重启后，模型 provider/binding/worker 是否可用？设备两次请求失败码为 `modelUnavailable`/`unavailable`，且无 S2 usage 行。
2. 客户端 S2 请求超时阈值（Lead 观察到 15s `TimeoutException`）与宿主 S2 实际生成时延是否不匹配（宿主侧 136-token 测试为异步完成）。
3. 修复后建议重跑：设备发送同一复杂英文句 → 等待 S2 → 校验 `owner_reply_attempts.status=completed` + `usage_ledger` token 增长 + UI 出现中文回复。

## 6. 可选：音色/朗读页面截图（未点试听/朗读）

- 路径：`device-voice-settings.png` / `.xml`
- 页面：设置 → 音色工作台；显示本人 AI「AhJing · 账户 <test-ai-account> · 打开音色工作台」。
- 本次截图层面**未见 豆包/Doubao 或"已配置"标记**（页面说明：按宿主实际能力显示，不把未配置说成可用；未进入 per-AI 工作台以免误触 A/B 试听/朗读）。宿主侧 `host-server.log` 显示 `Voice runtime registered (provider: doubao)`（host 级注册），客户端 per-AI voice 绑定状态未验证。
- 全程未播放任何声音、未点「朗读」「试听」。

## 7. 文件 SHA-256（provider-verify）

`sha256-provider-verify.txt` 记录本目录全部文件（不含自身）。
## 8. Host 侧产物交叉核对（只读，未改动）

`provider-verify\` 内已有 Host 侧脚本产物（由 Lead/Host 侧生成，本票仅只读引用、未改动、未打印密钥）：

- `text-provider-log.txt` 末行 SUMMARY（原文）：`{"provider_created": true, "binding_chat": "ok", "owner_reply_status": "completed", "failure_code": null, "reply_text": "你好，我是AhJing，一个温柔安静的AI助手，很高兴在这里陪你聊聊天。", "reply_source": "s2", "sync_message_count": 3, "recorded_tokens": "136"}`
  → 与 DB `owner_reply_attempts`（completed、reply_id=wNAv…）及设备聊天中可见的 seq3 回复一致；**source=s2、136 tokens、sync_message_count=3 得到交叉确认**（宿主侧）。
- `text-provider-result.json`：安全字段视图见上（reply_source=s2、recorded_tokens=136、owner_reply_status=completed、sync_message_count=3）；`api_key` 等字段未读取/未打印。
- `voice-smoke-output.txt`（Host 侧静音冒烟，原文摘要）：`{"ok":true,"silent":true,... "config":{"ttsResourceId":"seed-tts-2.0","asrResourceId":"volc.seedasr.sauc.duration","defaultSpeaker":"zh_female_gaolengyujie_uranus_bigtts"},"tts":{"audioBytes":96516,"wav":true,"durationMs":3013,...},"asr":{"ok":true,...}}` → 宿主侧豆包语音资源已配置（TTS/ASR），**Host 侧为内存静音冒烟，无设备播放**。
- 设备侧 `device-voice-settings.png`（音色工作台）未见 per-AI 绑定标记；未进入 per-AI 工作台、未点试听/朗读。

## 9. 最终判定（供 Lead 引用）

| 路径 | 结果 | 证据 |
|---|---|---|
| Host 侧真实文本 S2 | **PASS（completed，source=s2，136 tokens）** | `text-provider-log.txt` SUMMARY、DB attempts/usage、设备可见 seq3 回复 |
| 设备→宿主触发 S2 | **FAIL（2/2 次失败）** | 设备只出现 S1 filler `嗯……`；DB attempts `failed/modelUnavailable`、`failed/unavailable`；无设备 S2 usage 行；`device-text-s2-reply.png` |
| 客户端超时横幅 | 第一次（Lead 观察）出现红色 `TimeoutException after 0:00:15 Future not completed`；第二次最终截图/dump 未见横幅（未隐藏，自动消失） | `device-text-reply.png`、`device-text-s2-reply.png` |
| 设备语音页（可选） | 已截图；Host 侧豆包语音已配置（见上）；未播放 | `device-voice-settings.png` |
## 10. 最终手机状态与断开说明（2026-12-02 19:47 最后观测；之后按 Lead 指示停止设备操作）

- **App 状态**：`com.jingyu.client_flutter/.MainActivity` 前台（canonical 私聊页，头部 `已连接`、顶栏 `在线`）；未被卸载/重置；账号 FinalQA 数据完整。
- **静音**：Ringer mode (internal/external) = **SILENT**；`dumpsys media_session` **0 sessions**；本次文本 API 验证全程**未播放任何声音**（未点朗读/试听/播放，未按音量键）。
- **zen_mode**：最后观测为 **1**（注意：最终验收时为 2；本次 follow-up 期间由外部变更，**device-runner 未修改 DND/音量**，仅记录实际值）。
- **adb reverse**：`UsbFfs tcp:18981 tcp:18981` 在最后观测时有效（宿主重启后曾丢失，19:27 已恢复）。
- **宿主**：health ok（最后读取）；host-data 仅只读查询，无写入。
- **结论**：**手机可安全断开**。断开 USB 后 `adb reverse` 会随连接消失、App 可能显示离线，属预期现象，无需处理；宿主保持运行可供 Lead 复核。
- 按 Lead 指示，完成后**未再对手机执行任何操作**，未新增截图。
## 11. Lead 已确认的根因（记录为 finding，不改产品代码）

- 设备侧两次 S2 失败由**外部/运行环境原因**导致（Lead 2026-12-02 19:50 确认）：
  1. 上游 newapi 渠道抖动（channel flakiness）；
  2. 默认 **usage 对账阻塞**：`usage_ledger` 存在 `source_usage_unknown=1` 的 chatFast/chat 行，`UsageMeter` 出于安全会阻止后续调用并返回 `FailureCode.unavailable`；当前**没有默认 reconcile 路由**。
- 因此设备侧 `failed/modelUnavailable`、`failed/unavailable` 与无设备 S2 token 行属于**预期安全行为 + 外部渠道问题**，不是 App 文本链路的设计缺陷；Host 侧真实 S2（source=s2、136 tokens、completed）已证明提供商链路可用。
- 结论：本次 finding 记录为 "usage 对账缺省无 reconcile 路由 + 上游渠道抖动会阻塞后续对话"（供 §Q/矩阵或运维记录引用）；**本票不修改产品代码**。