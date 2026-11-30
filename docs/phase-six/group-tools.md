# 阶段六：聊天群协作工具、闪照与语音消息转写（Android）

工单：`phase-group-moments-6c49debddef9`（`6c49debddef977ca793a9416fad2e02d`）
基线：`main 478a4ac`（PR #205 合并后的 main，含阶段五人格框架 v2.1 与阶段七语音通话；本分支已两次 rebase 到该基线）；分支 `agent/phase-group-moments-6c49debddef9`。
授权：飞书 2026-11-30 「进行下一项目开发，不需要 windows 端了（暂停 Windows 客户端开发，依然将 Windows 作为联机服务器）。下一步计划是什么」+
「按照计划进行开发」；机器人确认的计划 = 群投票、接龙、待办、群相册、群文件、群日历、闪照、语音消息转写。
硬约束：Windows 客户端继续暂停（宿主仍可跑在 Windows）；Android 端保持完整独立运行；开发与测试静音。

## 1. 交付范围

| 功能 | 需求 | 宿主 | 客户端 |
|---|---|---|---|
| 群投票 | FR-24（含截止与结果统计） | Migration 320；`GroupPollService` + 路由（列表/创建/详情/投票/撤销/关闭） | 群工具 Hub → 投票页（创建/投票/改票/结果/关闭） |
| 群接龙 | FR-24 | Migration 321；`GroupChainService` + 路由（列表/创建/详情/参与/撤销/关闭/删除） | 群工具 Hub → 接龙页 |
| 群待办 | FR-24 | Migration 322；`GroupTodoService` + 路由（列表/创建/状态切换/编辑/删除） | 群工具 Hub → 待办页 |
| 群相册 | FR-24 / FR-29（群维度共享相册） | Migration 330；`GroupAlbumService` + 路由（列表/登记/图片字节/删除） | 群工具 Hub → 相册页（上传/浏览/全屏/删除） |
| 群文件 | FR-24 | Migration 331；`GroupFilesService` + 路由（列表/登记/内容/删除） | 群工具 Hub → 文件页（上传/下载 ≤8MiB/删除） |
| 群日历 | FR-24 + FR-53 | Migration 323；`GroupCalendarService` + 路由（列表/创建/删除；可选关联本人已确认约定） | 群工具 Hub → 日历页（±90 天/创建/从我的约定导入/删除） |
| 闪照 | FR-20 / 决策 C-6 | Migration 217；`FlashPhotoService` + 消息路由（打开 5 秒焚毁/销毁/差集过滤/惰性清理） | 聊天页闪照发送、占位、打开倒计时、本地销毁 |
| 语音消息转写 | FR-19（语音消息 + 转写） | 语音附件 mime 放宽 `audio/mp4`+`audio/wav`；复用既有 `POST /voice/transcription`（16kHz 单声道 16-bit WAV ≤2MiB/≤60s） | 录音（AudioRecord WAV）→ 发送语音消息 → 播放 → 转文字（仅内存展示） |

共性：所有用户撰写正文 AES-GCM 列加密（AAD 绑定实体 id），审计只记 id/动作；成员与 `history_visibility='joined'` 历史边界在宿主同一事务判定；非成员一律 404；C-2：群工具/相册/文件/闪照内容不进入任何 AI 提示、记忆、搜索、转发上下文。

## 2. 宿主结构

- 迁移：217（`flash_photos`/`flash_photo_views`）、320–323（投票/接龙/待办/群日历）、330–331（群相册/群文件）。
- 新模块 `apps/host/lib/src/social/group_tools/`：`group_tools_module.dart`（`HostModule` `group_tools`）+ 各服务/路由/迁移文件。
- 闪照接入既有 `MessagesModule`（发送校验、登记、打开/销毁路由、`/sync` 按查看者过滤、盲索引跳过），不新增消息种类以外的表结构。
- 阶段八修复：焚毁/过期闪照过滤会在 `/sync` 产生真实 `seq` 空洞。宿主在这种响应中返回可选 `nextAfterSeq`（已扫描到的存储序号）；客户端只在有该显式游标时接受空洞，仍拒绝其他非连续响应，不伪造墓碑。
- 群工具路由全部 `Access.authenticated`，actor 只来自认证 principal（live bearer 复核）；`/conversations/{conversationId}/...` 路径。
- 群日历 `sourceCommitmentId` 仅接受本人（owner）名下 AI 的 `confirmed` 约定，防止跨用户引用。

## 3. 客户端结构

- 入口：群会话聊天页顶部「群工具」（`Key('open-group-tools')`）→ `openGroupTools(context, model, conversationId)` 底部面板，六个入口。
- 新增目录 `lib/features/group_tools/`：`group_tools_hub.dart`、投票/接龙/待办/相册/文件/日历页面；`lib/net/group_collab_api.dart`、`group_media_api.dart`、`group_calendar_api.dart`、`flash_photo_api.dart`。
- 聊天页：闪照气泡（占位/打开/销毁）、语音录制按钮与语音气泡转写按钮；`ShellMessage` 仅新增可选字段（默认值保持既有测试兼容）。
- Android 原生：`AudioRecord` 16kHz 单声道 16-bit PCM + 自写 WAV 头（≤60 秒）；`RECORD_AUDIO` 运行时权限；播放复用既有 `playVoiceMessage`（MediaPlayer 支持 WAV PCM）。
- 所有写操作只有宿主回执后更新界面；离线/锁屏/无权/失败分别诚实提示；不本地计算投票计数或权限。

## 4. 明确不在本切片

- 朋友圈图片/语音动态、AI 自主发动态与 operator 审批、FR-28 分享链路、FR-29「那年今天」。
- 群精华消息、群管理员角色、群话题扩展、实时 WebSocket/推送。
- AC-19 的引用回复/合并转发/消息提醒（闪照子项除外）。
- Windows 客户端功能（继续暂停）。

## 5. 已知限制（诚实记录）

1. 语音消息格式为 16kHz 单声道 16-bit WAV PCM（为复用既有 ASR 契约），不是 FR-19 的 AAC-LC 48k `.m4a`；波形/变速/续播记忆未做。
2. 群相册为显式登记（上传或从聊天图片存相册），未做全量自动聚合开关。
3. 群文件下载上限 8MiB（更大文件仅列表可见）；附件本体沿用既有宿主明文磁盘存储。
4. 群日历无系统通知/推送提醒（沿用既有约定提醒限制）。
5. 闪照无截屏/录屏检测告警（Android 无可靠 API）；7 天 TTL 惰性清理。
6. 未接实时推送：群工具页靠显式刷新/操作回执更新。
7. 证据为 headless widget render + 模拟器（真机若连接则补），不声明真机全场景验收。

## 6. 验证

- 宿主：`apps/host` `dart analyze --fatal-infos` **No issues found**；新增 76 项定向测试全绿（群投票 13 / 群接龙 12 / 群待办 10 / 群日历 10 / 群相册 6 / 群文件 8 / 闪照 17，真实 SQLite + Router/Pipeline/loopback HTTP；加密列无明文、审计无正文、权限/历史边界、FakeClock 闪照焚毁、差集全隐页边界）；全量 `dart test -r compact` = **2103 passed / 17 skipped / 0 failed（全绿）**；真实宿主进程 HTTP 冒烟 77/77（`verify/host-smoke/`）。
- 客户端：`flutter analyze --no-pub` **No issues found**；新增 171 项定向测试全绿（群工具 API/Hub/页面 53 + 相册/文件/日历 71 + 闪照/语音 47）；全量 `flutter test --no-pub --timeout=180s` = **2183 passed / 3 skipped / 20 failed**，20 个失败全部是当前 main `478a4ac` 既存失败（`settings_chat_model_picker_test` 10 + `settings_persona_history_route_test` 10；在干净基线 worktree 逐文件复跑得到完全相同的 20 项），本票无新增失败。
- Android：`flutter build apk --debug --no-pub` 成功（rebase 后重建），模拟器（Android 16/API 36）安装启动；Before/After headless 证据（rebase 后按新基线 `043c5e0` 重摄，画面/哈希与旧基线逐字节一致）与模拟器截图见 `apps/client_flutter/evidence/group-tools/`、`flash-photo/`、`voice-transcription/`（真机未连接，如实记录）。
- CI：`.github/workflows/ci.yml` 只跑 `tool/check.ps1`（不含 Flutter），客户端检查在本地执行并记录。

（具体命令、通过数字、APK SHA-256、截图路径在 PR 描述与 `docs/acceptance.md` 阶段六 §K 中给出。）