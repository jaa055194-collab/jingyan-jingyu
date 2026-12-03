# v3 视觉重做证据：批次 4（语音 / 通话）

工单 `ui-v3-visual-9380e4052f1b`。Before = `9b5a7e4`（批次 3 头）；After = 本批次分支头。
同一个 capture 文件在基线 worktree 与批次分支上渲染，场景/视口/主题一致。
Flutter test harness 渲染真实生产 widget（非真机截图；字体用微软雅黑替换，无真实账号/音频/麦克风）。

> 本文件同时记录 `voice_call_capture_test.dart`（通话中 / 通话列表 / 本机语音设置）
> 与 `voice_room_workbench_capture_test.dart`（语音房 / 设置入口 / 工作台）。

## 场景

`voice_call_capture_test.dart` 通过 `WhaleChatApp` 渲染真实壳，再把三个真实页面压到壳的
Navigator 上；宿主、实时连接与媒体通道都是内存 fake（不触网、不开麦、不发声、不落盘）。

### 通话中（`voice_call_screen.dart`）

| 场景名 | 内容 |
|---|---|
| `call-ringing` | 响铃中：真实 host 返回 ringing，圆形 AI 头像 + 短状态 + 接听/取消。 |
| `call-connecting` | 正在连接：宿主 createCall 尚未返回，页面停在准备态。 |
| `call-listening` | 已接听、麦克风已开：正在聆听，时长与真实采集状态。 |
| `call-speaking` | 本句真实音频事件播放中：正在说话 + 口型条（只由该句 mouth 参数驱动）。 |
| `call-interrupted` | 打断后回到聆听：真实打断事件与提示；页面没有暂停接口，因此不伪造「已暂停」。 |
| `call-failed` | 连接失败：保留 AI/会话上下文，给重新开始与返回。 |
| `call-ended` | 已结束 + 宿主摘要卡元数据（只展示，不伪造）。 |
| `call-large` / `call-reduced` | 200% 字号 / 减少动效。 |

### 通话列表（`voice_call_list_screen.dart`）

| 场景名 | 内容 |
|---|---|
| `calls` | 正常元数据列表：圆形 AI 头像 + 状态点 + 真实对端/时间 + 发丝线 + 真实时长。 |
| `calls-empty` / `calls-offline` / `calls-error` | 空 / 未接线宿主 / 读取失败的诚实状态（`StatusPanel`）。 |
| `calls-large` / `calls-reduced` | 200% 字号 / 减少动效。 |

### 本机语音通话设置（`offline_voice_call_setup_screen.dart`）

| 场景名 | 内容 |
|---|---|
| `setup` | 已保存的 OpenAI 兼容配置：服务提供方 / ASR / TTS / 音频格式 分组 + 真实参数。 |
| `setup-saving` | 保存中：按钮禁用并显示「正在保存…」，输入保留。 |
| `setup-failed` | 保存失败：错误条靠近保存按钮，已输入内容保留。 |
| `setup-doubao` | 豆包（火山引擎）分组。 |
| `setup-large` / `setup-reduced` | 200% 字号 / 减少动效。 |

数据场景默认覆盖 390×844 与 1280×960、light/dark；`-large` / `-reduced` 与空/离线/失败场景
只渲染手机两种主题。PNG 输出到 `ticket/tmp/voice-call/after`（PNG 不提交）。

## 如何重跑

在 `apps/client_flutter` 下：

```powershell
$env:CAPTURE_OUT='<absolute output dir>'
flutter test --no-pub evidence/ui-v3-voice/voice_call_capture_test.dart
```

可选环境变量：`CAPTURE_SCENARIO`、`CAPTURE_THEME`、`CAPTURE_SIZE`。不设置 `CAPTURE_OUT` 时
该文件只报告一个 skipped test。capture 只使用壳与三个页面在基线 `9b5a7e4` 上已有的构造函数
与 `VoiceCallHost` / `VoiceCallSessionStream` / `VoiceCallMediaPlatform` 接口，因此同一文件
也能在基线 worktree 编译并生成 Before。

## 限制

- harness 渲染生产 widget，不是真机截图；系统状态栏、输入法、TalkBack 与真机触控/滚动/性能需独立验收。
- 通话音频、口型与说话状态全部来自 fake 事件；真机需要真实播放器与 VAD 采集验证。
- 宿主播放接口没有 seek/位置回调，语音进度无法真实拖动，因此页面不提供假进度条或假拖动。
- 通话列表只读：宿主没有回拨/接听路由，页面不新增假主行动。

### 语音房 / 设置入口 / 工作台（`voice_room_workbench_capture_test.dart`）

| 场景名 | 内容 |
|---|---|
| `room` / `room-speaking` | 群语音房：房间状态焦点；真实播放期间才出现发言人焦点与「正在说话」。 |
| `room-empty` / `room-offline` / `room-error` | 空 / 离线 / 失败。 |
| `room-large` / `room-reduced` | 200% 字号 / 减少动效。 |
| `voice-entry` / `voice-entry-empty` | 语音设置入口：圆形图标 + 真实状态 + 发丝线；空态。 |
| `voice-profile` / `voice-profile-missing` | 真实档案元数据 / 档案缺失。 |
| `workbench` / `workbench-preview` | 工作台：当前档案焦点、A/B 试听只由真实播放回调驱动。 |
| `workbench-loading` / `workbench-failed` / `workbench-unwired` | 加载 / 读取失败保留输入 / 未接线禁态。 |
| `workbench-large` / `workbench-reduced` | 200% 字号 / 减少动效。 |

重跑：

```powershell
$env:CAPTURE_OUT='<absolute output dir>'
flutter test --no-pub evidence/ui-v3-voice/voice_room_workbench_capture_test.dart
```
