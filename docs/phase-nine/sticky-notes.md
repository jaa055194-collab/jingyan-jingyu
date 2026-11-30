# 阶段九 CR-12：便利贴（她的备忘）

基线：`origin/main 5e34d72`（PR #206 合并后的 main）。工单：`phase-remaining-gaps-0f846251d53f`。
本切片交付 CR-12 的宿主 + Android 纵向主路径；Windows 客户端继续暂停（Windows 仍可作宿主）。开发与测试全程静音，不使用真实模型、付费服务、真实用户内容或密钥。

## 1. 已交付

### 宿主

- Migration 812：
  - `sticky_notes`：候选/确认/拒绝/过期/清空/升级状态、修订号、board 修订、到期与提醒位点；
  - `sticky_note_boards`：owner+AI 维度全局 CAS 版本；
  - `sticky_note_operations`：一键清空的 `clientOperationId` 首次响应，重放不覆盖后续新增内容。
- 规则观察者 `StickyNoteObserver` 在 accepted-message fanout 最后追加：
  - 只接受 `owner_ai_direct_sources` 可证明的 owner↔本人 AI canonical 私聊纯文本；
  - 只识别显式 `待办`/`记得`/`别忘了`/`链接:`/`想法:`，不做模型或任意语义猜测；
  - 群聊、第三人、AI 自己消息、flash/audio、撤权/停用来源一律不写；同来源消息幂等。
- 正文与 quote 使用 AES-GCM 加密列，AAD 绑定 owner+AI+noteId+字段；source IDs 只存引用；审计只记 action/id/kind/revision/count，绝不含正文或链接。
- 六个认证路由（共享 `Routes.aiStickyNote*`）：
  - `GET sticky-notes`（confirmed/pending/all，limit 1–100）；
  - `POST .../{noteId}/decision`（approve/reject）；
  - `PATCH .../{noteId}`（设置/清除 dueAt + 显式 UTC offset，修订 CAS）；
  - `DELETE sticky-notes`（board revision CAS + clientOperationId 幂等）；
  - `POST .../{noteId}/upgrade`（仅 confirmed+dueAt，创建 FR-53 **candidate**）；
  - `GET .../reminders` 与 `POST .../{noteId}/reminder-ack`（页面位点，不是系统通知）。
- `ProposalInboxService` 增加 `sticky_candidate`，通过 `StickyInboxPort` 同事务聚合/裁决；M09 依赖 M06 端口，反向依赖已消除。未批准不固定到目标板、不产生提醒。
- 升级只创建 FR-53 candidate，仍须既有收件箱确认；`sticky:<noteId>` 稳定 dedupe 防止重试创建第二个 candidate。第二阶段用 `CommitmentService.readForStickyInTransaction` 在同一 SQLite 事务内重读真实 candidate，拒绝已确认/取消/过期/内容不匹配的链接。
- 目标板最多 100 条 confirmed；达到 100 后第 101 条确认返回 conflict，候选保持 pending、board 与审计不变，不制造不可见生效项。

### Android

- `StickyApi` 严格解析全部 18 个字段、上限、UTC 与响应外壳；错误不回显正文。
- `OfflineStickyRepository`：
  - 按 account+AI 分区的既有 `ClientPersistence`（Android Keystore 加密）缓存；
  - 只缓存本人 AI 的 confirmed 行；board≤100、clear 队列≤20；损坏/旧版本快照 fail-closed；
  - 离线清空只持久化 `{expectedBoardRevision, clientOperationId}` 并显示「清空待同步」，不伪装宿主已删除；
  - 恢复在线后幂等重放；409 拉取宿主最新并保留 visible conflict；永久拒绝保留可见失败；
  - 在线 `setDue`/`upgrade`/`ack` 成功后通过 `applyNote` 更新同一加密缓存，避免随后离线读取旧 revision/due。
- 聊天顶部 banner：
  - 只在宿主 direct 固定成员对或 own-AI direct ready 状态证明 `owner + enabled own AI` 的 canonical 单聊显示，群聊/好友 AI/标题都不作为证据；
  - 成员对过滤为当前 owner+一个 own AI 后，以账号分区加密快照 `stickyDirectMembers` 持久化，离线重启仍能显示缓存 banner；换号/删 AI/停用 AI 后丢弃；
  - 导航返回、visible 变化与 openRevision 触发重读，收件箱确认后返回聊天可看到新便利贴。
- 目标板 `StickyNotesScreen`：confirmed 行、离线缓存时间、清空待同步、冲突、页面到期位点+ack、修改/清除到期、升级确认、一键清空二次确认；新页面/新入口 Key 稳定，复用 v2 设计系统。
- 「记忆与陪伴」首页新增 `open-sticky-notes`；离线时用 runtime 恢复的 own-AI 目录，只开放本机便利贴缓存，其他陪伴页面如实提示需联网。
- 统一收件箱显示 `sticky_candidate` 的中文类型（待办/承诺/链接/想法）、到期与确认动作。

## 2. 安全与隐私边界

- 身份只取认证 principal，并逐次复核 bearer/account/device；跨 owner/AI 一律 404，匿名 401，坏输入 400。
- 不持久化他人 AI/好友的 direct 成员对；不缓存群聊便利贴（CR-12 本就不采集群聊）。
- 锁屏/登出/切号清空内存正文仓储；目标板 route 使用 `JySessionDismiss` + `sessionActive` 在锁屏时 pop 并清正文，解锁不复活旧 route；加密缓存按账号+AI 分区，下一页/下一次会话不再读取旧分区。
- 页面提醒只在打开目标板时读取；不创建系统通知、后台闹钟或推送，不声称已通知。
- 不把便利贴内容送入模型或自动记忆；本切片无模型调用。

## 3. 验证

- 宿主新增测试：规则/加密/幂等、收件箱聚合与同事务裁决、路由鉴权/严格解析、due/提醒、清空 CAS+operation 重放、升级 candidate、过期、跨 owner、审计无正文、Migration 812 重启与默认装配。
- Android 新增测试：API 严格解析/错误边界、离线仓储隐私/损坏 fail-closed/清空队列重启与冲突/写后缓存、目标板与收件箱 UI、canonical banner、离线重启 banner、锁屏/切号、离线 own-AI 目录、banner 返回重读。
- 全量数字、静态分析与 Before/After 见 [`docs/acceptance.md` §N](../acceptance.md) 与 [`apps/client_flutter/evidence/sticky-phase-nine/README.md`](../../apps/client_flutter/evidence/sticky-phase-nine/README.md)。

## 4. 明确限制

- 规则只覆盖显式前缀；不做模型自然语言抽取，不把普通闲聊自动变便利贴。
- 升级受既有 FR-53 约束：标题 >100 或 dueAt 早于 now−1 天/晚于 now+730 天时返回 400；便利贴仍保持 confirmed，客户端诚实提示失败，不截断/改写用户内容。
- 升级为两阶段（candidate 先提交，再标记 upgraded）；`sticky:<noteId>` 保证重试不产生第二个 candidate，但未做进程崩溃注入证明。若两阶段之间 due 并发改变，可能留下 candidate 而 note 未升级，需要重试/清理。
- 页面提醒不是系统通知；没有后台调度、免打扰联动或推送。
- `stickyDirectMembers` 是 best-effort 加密缓存；设备写失败时离线聊天 banner 可能不出现，但目标板独立缓存仍可读，且不会伪造 canonical 关系。
- 未做真机/模拟器实际交互验收；截图是 headless Flutter render，不是设备截图。
- 未做 CR-04 情绪天气、CR-10 记忆博物馆、FR-25 群话题或 Windows 客户端 UI；这些不在本切片。