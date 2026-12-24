# R3/U1 共同稿增量界面走查

日期：2026-12-23。范围沿用 R3 排单 U1、R3 技术路线「界面、联调与交付判定」及 UI/UX 共同稿的七条用户任务；不重做信息架构，不把单项测试通过等同于完整产品验收。

## 1. 基线、环境与证据边界

| 项目 | 记录 |
|---|---|
| Before | `main@4e68c9b63e1802ded9c7527909502947be901301`，独立 worktree |
| After | `agent/r3-u1-walkthrough/ui-u1-6be7d848bbba` 最终 PR head；取证后如有生产改动会重摄 |
| 运行环境 | Windows x64、Flutter 3.50.0 / Dart 3.14.0、`flutter_tester` headless widget render、DPR 1 |
| 固定条件 | `C:/Windows/Fonts/msyh.ttc`、Flutter SDK MaterialIcons、合成宿主/合成数据；同一驱动跑 Before/After |
| 设备边界 | 未使用 Android 实体机；本轮未启动模拟器；截图不是系统截图，也不证明 TalkBack、真实输入法、锁屏、触控或性能 |
| 官方 DSH 边界 | 本仓公开代码没有当前私有 DSH 集成运行时。下文 `official-shell-*` 图只证明公开壳层，画面明确标注「测试替身：不代表真实官方页面」 |

共同稿要求的真机、双机、私有 DSH 和外部服务项均单列未验证，不以 headless 图冒充。

## 2. 本单增量修复与 TDD

| ID | 基线问题 | 修复 | 回归入口 |
|---|---|---|---|
| U1-A3-01 | 手机列表底部点「加载更多」失败后，提示只在列表顶部，当前视口看不到 | 将续页错误保留在原列表行与续页按钮旁；成功、关闭提示或其他操作后正确清理 | `test/my_attachments_screen_test.dart` |
| U1-A3-02 | 未登录/锁定/离线时文件卡仍只显示「下载」，点下后才知道不可用 | 在 idle 状态提前显示不可下载原因，保留原有「重试」行为 | `test/content_ref_download_card_test.dart`、`test/chat_file_download_card_test.dart` |
| U1-A11Y-01 | 附件续页/隐藏/撤销、下载完成/失败/保存结果没有阶段播报 | 状态文本使用 live region；不逐字节播报下载进度 | 同上 |
| U1-A11Y-02 | 减少动效下缩略图/未知总长度下载仍使用无限循环 Material 指示器 | 改用项目 `JyBusyIndicator`：未知进度静态呈现，确定进度仍按真实字节显示 | `test/my_attachments_screen_test.dart`、`test/content_ref_download_card_test.dart` |
| U1-M4-01 | 链接命中「定位来源消息/复制链接/展开」在 200% 下溢出；搜索域摘要被按钮挤压 | 操作区按需换行，保留全部动作与触发回调 | `test/search_matrix_test.dart` |
| U1-M3-01 | 定时确认按钮行及历史标题在 200% 下溢出 | 操作区换行，标题与刷新按钮分行保留 | `test/scheduled_messages_ui_test.dart` |
| U1-W5-01 | 200% 下 3D 离线/同步提示覆盖 AI 状态卡，交互原因与底部控件重叠；提示不播报 | 共享 overlay 列、顶部/底部间距与必要滚动；去掉原因省略；增加 live region | `test/street3d_life_test.dart`、`test/street3d_screen_test.dart` |
| U1-N1-01 | Android 系统通知权限被拒后，应用内开关仍开启，但没有任何拒权提示 | 显示真实拒权状态与恢复边界；权限恢复后提示消失 | `test/settings_agent_notifications_test.dart` |
| U1-G2-01 | 官方壳层顶栏把 200% 文本钳到 1.2×；遮罩阶段变化不播报 | 顶栏允许 2.0× 并换行；打开/加载/定位阶段使用 live region | `test/official_web_screen_text_scaling_test.dart` |

RED 证据摘要：搜索操作行在 360/390dp 分别溢出 93/63px；定时确认行溢出 25px、历史标题溢出 104/74px；3D 离线 banner 与 AI 卡矩形相交；官方顶栏实际缩放只有 1.2×；附件续页错误在手机视口中不存在、通知拒权提示不存在，相关 live-region 断言均先失败。修复后下列聚焦套件转绿。

## 3. Before / After 真实 Flutter 渲染

每组均为同数据、同视口、同主题、同字号和同一场景。Before 在 `4e68c9b63` 独立 worktree 采集；After 在本分支采集。图片位于 [`capture/`](capture/)，驱动为 [`u1_incremental_capture_test.dart`](u1_incremental_capture_test.dart) 及对应生产测试文件。

### 3.1 附件与文件卡

| Before | After |
|---|---|
| ![附件续页 Before](capture/before-attachments-load-more-390x844.png) | ![附件续页 After](capture/after-attachments-load-more-390x844.png) |
| 390×844 / 浅色 / 100%：列表底部失败提示不可见 | 同一列表底部出现「加载更多失败：宿主暂不可用」 |
| ![文件卡 Before](capture/before-file-card-disconnected-390x844-2x.png) | ![文件卡 After](capture/after-file-card-disconnected-390x844-2x.png) |
| 390×844 / 浅色 / 200%：未连接时只有下载按钮 | 提前说明不可下载原因，仍保留重试入口 |

### 3.2 搜索与定时

| Before | After |
|---|---|
| ![搜索链接操作 Before](capture/before-search-link-hit-360x844-2x.png) | ![搜索链接操作 After](capture/after-search-link-hit-360x844-2x.png) |
| 360×844 / 浅色 / 200%：复制链接被挤出并出现 RenderFlex overflow | 定位、复制、展开均可达且无溢出 |
| ![定时确认 Before](capture/before-schedule-review-360x844-2x.png) | ![定时确认 After](capture/after-schedule-review-360x844-2x.png) |
| 确认按钮被裁切 | 返回修改、收起、确认安排换行保留 |
| ![历史标题 Before](capture/before-schedule-history-title-360x844-2x.png) | ![历史标题 After](capture/after-schedule-history-title-360x844-2x.png) |
| 历史标题与刷新按钮冲突 | 标题换行，刷新按钮保留；两图页签字体工件相同，不作为产品缺陷推断 |

### 3.3 3D、通知与公开官方壳层

| Before | After |
|---|---|
| ![3D Before](capture/before-3d-offline-her-360x640-2x.png) | ![3D After](capture/after-3d-offline-her-360x640-2x.png) |
| 360×640 / 浅色 / 200%：离线/同步提示覆盖 AI 状态 | 状态卡与提示分离；原因完整可读；空画布点击仍通过 |
| ![通知拒权 Before](capture/before-settings-notification-denied-390x844.png) | ![通知拒权 After](capture/after-settings-notification-denied-390x844.png) |
| 系统拒权但设置页无提示 | 显示拒权原因和恢复条件，应用内开关不冒充系统授权 |
| ![公开壳层 Before](capture/before-official-shell-topbar-390x844-2x.png) | ![公开壳层 After](capture/after-official-shell-topbar-390x844-2x.png) |
| 用户要求 200%，顶栏实际只有 1.2× | 顶栏按 200% 渲染并换行；画面仍是明确标注的测试替身，不是官方 DSH 页面 |

## 4. 六组验收矩阵

下表只写本轮实际执行/核对结果；「已有覆盖」不代表真机通过。

| 场景组 | 本轮覆盖 | 实际结果 | 明确缺口 |
|---|---|---|---|
| 附件、私聊、群聊 | 来源定位、预览、下载取消/失败/重试、保存分享、隐藏/撤权、不可用与离线、切号隔离、续页错误；附件 12 组视口矩阵 | A3/N1/官方可访问性最终聚焦 **57 passed / 1 skipped**；12/12 视口矩阵通过；文件卡回归通过 | Android 选择器、FileProvider 接收方、真实磁盘空间不足、真机切号/锁屏未验证 |
| 主动与定时 | 当地/UTC、静默与跳过原因、预算阻塞、第 51 条续页、取消与投递竞争、旧宿主范围提示、200% 确认与历史标题 | **87 passed / 0 failed** | 真实推送/后台调度、模型供应商计费和真机通知未验证 |
| 搜索、未读、导入 | 空页续查、定位原文与返回、真实阅读推进、导入范围/缺件提示、200% 操作区 | **117 passed / 2 skipped** | 撤权后搜索结果消失缺专门端到端用例；E1 多 AI 映射未接入 |
| 独立 3D | 在线/离线/快照、目标与实际位置、门灯/坐立/拿放、占用/挡门、访客与重连、加载回退、overlay 命中 | **146 passed / 1 skipped** | fake surface 不等于真实 WebGL/WebView；双机、30fps、真机手势/多指未验证 |
| 通知与模型预算 | 通知意图/渠道映射、拒权与恢复、未知用量、未结算/待核、补偿与用量界面 | **138 passed / 0 failed** | 用户可分渠道设置页尚不存在；系统渠道列表、Doze/强停与厂商补偿未验证 |
| Agent 与文件卡 | 当前 AI/模型/运行位置、启停、返回重入、审批续办、预览保存发送、写回版本与失败状态 | **169 passed / 1 skipped** | 私有官方页、真实二次修改、部分产物与独立「结果待核」状态未闭环 |

### 视口与可访问性覆盖口径

- 附件执行 `360×844 / 390×844 / 1280×960 × 浅深色 × 100%/200%` **12 组全部通过**，同时覆盖减少动效下的布局与关键控件。
- 搜索与定时补 360/390dp、200% 的溢出回归；定时既有 375/768/1280dp 用例通过，覆盖 720dp 附近的布局变化。
- 3D 在 360/390dp、200% 下验证状态不重叠、原因不省略、提示可播报，并额外验证空画布点击命中。
- 官方壳层在 360/390dp、200% 下验证真实缩放、48dp 返回目标和 AI/运行状态可达；遮罩三阶段均为 live region。
- 未把「每一页面均有 12 张截图」冒充为完成；矩阵是自动化断言 + 上列关键配对图。深浅色和宽屏由对应生产测试及既有 M4/W5/G2 证据共同覆盖。

## 5. 七条共同稿用户任务

| 用户任务 | 本轮结果 |
|---|---|
| 和小满聊天、看她在做什么、回来接着写 | **部分验证**：3D presence、离线状态、返回/重入公开壳层有自动化；未做真实首次用户跨页录屏，未证明完整聊天→人物→地点→草稿链路 |
| Find a contact, handle a friend invitation, then review an AI proposal | **未作端到端通过声明**：相关能力分散在既有套件；本轮未另做跨页首次使用走查 |
| 找回半年前带「桥」的话 | **组件级覆盖**：空页续查、定位、返回位置、200% 操作区已测；真实历史数据与宿主性能未测 |
| 取消很久前约好的消息、暂停明天任务 | **组件级覆盖**：第 51 条、取消/投递竞争、旧宿主提示与主动计划状态已测；私有 Agent 真暂停未验证 |
| 换手机前带走记录 | **部分验证**：导出范围/缺件提示、导入确认有覆盖；E1 多 AI 映射和真实换机恢复待联调 |
| 网速慢，先聊天，待会再看形象 | **组件级覆盖**：离线消息/附件与 3D 缓存、加载回退有覆盖；未做真实弱网和真实输入法 |
| A 撤回，B 断网重连 | **未作双机通过声明**：本机状态与同步套件覆盖，未做双设备、通知联动和隐藏内容恢复的实机矩阵 |

## 6. 官方 DSH 四图与重入录屏：仍未验证

| 要求 | 可复用材料 | 当前结论 |
|---|---|---|
| 开启前鲸言原页面 | G2 的 `before/settings-390x844-light.png` 仅为壳层入口对照 | 可证明公开入口，不等于真实官方集成 |
| 开启后的官方全屏 | G2 emulator `01-open-mask.png` / `02-ready-revealed.png` 使用明确标注的本地测试页 | **真实官方页未验证** |
| 返回鲸言仍运行 | G2 emulator `03-returned-to-jingyan.png` 与 `settings-returned-390x844-light.png` | 公开壳层行为已有材料；真实私有运行态未验证 |
| 关闭完成 | G2 emulator `08-closed.png` | 公开壳层关闭路径已有材料；真实引擎退出未验证 |
| 返回后重入同 AI/同会话并恢复草稿 | G2 emulator `04-reenter-ready.png` 是静态图，不是录屏 | **当前连续重入录屏缺失**；G0 私有试验静态图是旧基线材料，不能替代 |

因此本单不把「官方界面四图+重入录屏」标为完成。需要在私有集成构建上按同一账号、同一 AI、同一会话重新采集，且不得把本目录 `official-shell-*` 或 G2 测试替身当作官方页。

## 7. 跨模块缺口与复验条件

| 缺口 | 当前观察 | 复验条件/归属 |
|---|---|---|
| E1 多 AI 导入映射 | 当前导入只有既有模式，未提供逐 AI 映射 UI | E1 完成映射、冲突处理与缺件统计后走换机恢复 |
| 通知分渠道用户设置 | 原生渠道存在，但设置页只有隐藏正文、Agent 通知与拒权提示 | N1/N2 明确产品入口及系统限制后补；不把渠道注册当作用户设置页 |
| 撤权后搜索结果消失 | 有聊天内撤权定位用例，没有独立「撤权→搜索结果消失」端到端证据 | 宿主重查 + 客户端旧结果失效一起复验，脱敏记录 messageId/cursor |
| Agent 部分产物/结果待核 | 写回版本与冲突有宿主/协调器用例；没有独立的运行输出 UI 状态 | D2/G4b/Agent UI 定义状态模型后补图与恢复路径 |
| 真实官方 DSH 与文件二次修改 | 公开层只有替身/宿主写回测试，真实官方页与文档修改未接入 | 私有集成、真机/模拟器与真实文件类型可用后采集四图和录屏 |
| 设备与系统行为 | TalkBack、真实 IME、锁屏、多指、Doze/强停、真实通知渠道、系统保存分享、性能均未实测 | 真机或明确模拟器环境按 V1 矩阵补验；本单标未验证 |
| 双机未读/撤回/3D | 本轮没有双设备实链 | V1 双端会话与 3D 双机场景补录屏、ID/cursor/最终状态 |
| 群静音与语音静音 | 群 AI 单独静音有测试；会话级静音/语音静音没有完整入口 | 归原通知/语音单元，不在 U1 偷加开关 |

帮助文案已同步区分：进程回收、强停、本机通知、远程推送/系统限制、群快速回复与自主主持，见 `docs/新手使用指南.md` 的「应用锁与通知」「群快速回复与自主主持」。

## 8. 实际执行命令与结果

均在 `apps/client_flutter` 下、最终生产代码上执行。日志转存为 UTF-8 文本于 [`logs/`](logs/)。

```powershell
# A3/N1/官方可访问性最终聚焦：57 passed，1 skipped
flutter test --no-pub -r compact test/my_attachments_screen_test.dart test/content_ref_download_card_test.dart test/chat_file_download_card_test.dart test/settings_agent_notifications_test.dart test/official_web_screen_text_scaling_test.dart

# 主动与定时：87 passed
flutter test --no-pub -r compact test/owner_model_proactive_ui_test.dart test/proactive_history_ui_test.dart test/proactive_time_zone_ui_test.dart test/scheduled_messages_ui_test.dart test/scheduled_messages_m3_ui_test.dart test/scheduled_messages_t3_ui_test.dart test/m3_scheduled_messages_acceptance_test.dart test/m3_scheduled_messages_host_contract_test.dart test/scheduled_messages_api_test.dart

# 搜索/未读/导入：117 passed，2 skipped
flutter test --no-pub -r compact test/search_api_test.dart test/search_screen_test.dart test/search_matrix_test.dart test/chat_locate_test.dart test/runtime_unread_test.dart test/backup_quota_actions_test.dart test/p2_10_export_scope_evidence_capture_test.dart test/lifecycle_api_export_test.dart

# 3D：146 passed，1 skipped
flutter test --no-pub -r compact test/street3d_life_test.dart test/street3d_screen_test.dart test/street3d_entry_test.dart test/street3d_protocol_test.dart test/street3d_quality_telemetry_test.dart test/street3d_source_test.dart test/offline_home_screen_test.dart test/runtime_offline_world_test.dart

# 通知/预算：138 passed
flutter test --no-pub -r compact test/settings_agent_notifications_test.dart test/message_notification_policy_test.dart test/notification_intents_test.dart test/notification_api_test.dart test/runtime_notification_intents_test.dart test/runtime_notification_tap_test.dart test/runtime_message_notification_test.dart test/usage_reconciliation_screen_test.dart test/agent_usage_api_test.dart test/agent_usage_screen_test.dart test/group_ai_settings_screen_test.dart

# Agent/文件卡：169 passed，1 skipped
flutter test --no-pub -r compact test/official_web_screen_test.dart test/official_web_entry_test.dart test/official_web_screen_text_scaling_test.dart test/agent_approval_card_test.dart test/agent_run_preview_test.dart test/agent_tool_confirmation_dialog_test.dart test/content_ref_download_card_test.dart test/chat_file_download_card_test.dart test/my_attachments_screen_test.dart test/group_files_ui_test.dart test/native_platform_staged_file_test.dart test/official_turn_writeback_coordinator_test.dart test/official_turn_writeback_store_test.dart

# 完整客户端与静态检查
flutter test --no-pub -r compact
flutter analyze --no-pub
```

完整客户端本轮为 **4749 passed / 59 skipped / 32 failed**，**不冒称全绿**。失败集中在未触碰的 `chat_pins/chat_reactions`、延迟/语音播放和既有证据用例；在干净 `4e68c9b63` worktree 复跑同类文件仍出现 22 个失败，包含临时目录清理冲突与既有 golden/环境失败。最终本单相关六组聚焦套件均通过，`flutter analyze --no-pub` 为 **No issues found**。完整结果与失败原文见 `logs/u1-full-client.txt` 和 `logs/u1-baseline-failures.txt`，后续以 CI 分片结果复核，不把环境失败隐藏为通过。

取证复跑：

```powershell
flutter test --no-pub --update-goldens --dart-define=U1_CAPTURE=true --dart-define=CAPTURE_STAGE=before|after --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf evidence/r3/batch2/U1/u1_incremental_capture_test.dart
flutter test --no-pub --update-goldens --dart-define=U1_CAPTURE=true --dart-define=CAPTURE_STAGE=before|after --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf test/street3d_life_test.dart --plain-name "U1 capture: 3D offline banner and her status at 200% text"
flutter test --no-pub --update-goldens --dart-define=U1_CAPTURE=true --dart-define=CAPTURE_STAGE=before|after --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf test/official_web_screen_text_scaling_test.dart --plain-name "U1 capture: official shell top bar at 200% text"
```

未验证项不因聚焦测试或全量 widget 测试通过而关闭；合并与发布仍按 R3 流程交 dsh 人工处理。
