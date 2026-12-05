# M09 · creative：CR-01～CR-12

> 依据：v4.2 §14、AC-27；口径 A-4、A-11、B-4。依赖：ai_core、brain。
> 每个 CR 是 `apps/host/lib/src/creative/<cr>/` 下的一个子模块，可分别提 PR。

## 子模块与要点

| CR | 子目录 | 必须守住的边界 |
|---|---|---|
| CR-01 灵魂画布 | `canvas/` | 各 Android 设备笔画同步；AI 参与粒度可调可关；导出图带"共创"标注。 |
| CR-02 时间胶囊 | `capsule/` | 见下方"时间胶囊"。 |
| CR-03 周报/年报 | `reports/` | 每周日 21:30（用户本地时区）；只统计授权范围；错过不补（B-4）。 |
| CR-04 情绪天气 | `mood/` | AI 关怀 1 次/日、受静默窗约束、可关。 |
| CR-05 小剧场 | `theater/` | 存档与人格卡分离；剧场内容不写正式记忆；风格预设只作用于呈现层。 |
| CR-06 共同目标 | `goals/` | streak 正确；AI 自己的目标独立；可拆成 FR-53 日程。 |
| CR-07 深夜电台 | `radio/` | 默认 23:00 本地；预生成可离线听；音色与档案一致；错过不补。 |
| CR-08 群主持人 | `hosting/` | 开启即自动开自主插话（口径 A-4）；仍受全部防刷屏约束；关闭立即生效。 |
| CR-09 生成式礼物 | `gifts/` | `approval_required` 默认开；转赠需对方接受；标注"生成"；内容策略同 FR-59。 |
| CR-10 记忆博物馆 | `museum/` | 未批准不上墙；隐私分级；可撤下。 |
| CR-11 语音信箱 | `voicemail/` | 转写失败不阻塞播放；AI 留言受主动上限与静默窗约束。 |
| CR-12 便利贴 | `sticky/` | 全部需本人确认；可一键清空；升级为约定走 FR-53 状态机。 |

## CR-12 便利贴实现状态（阶段九，2026-12-01）

已交付宿主 + Android 纵向主路径：Migration 812；规则观察者只从已证明的 owner↔本人 AI canonical 私聊生成显式待办/承诺/链接/想法候选；统一 FR-56 收件箱确认后上聊天顶部/目标板；可选到期与页面位点提醒；一键清空 board CAS + clientOperationId 幂等；升级只创建 FR-53 candidate。Android 目标板/收件箱/聊天 banner 与账号分区加密离线缓存、离线清空队列、写后缓存更新已接线，离线重启仍可证明 canonical 单聊。

明确缺口：无模型自然语言抽取、无系统通知/后台调度、升级受既有 FR-53 标题/时间范围校验限制、两阶段升级未做崩溃注入、未真机。详见[阶段九说明](../phase-nine/sticky-notes.md)。

## 时间胶囊（口径 A-11，最容易写错）

1. "AI 自选时机"= AI 自己判断要不要投递给主人。受静默窗与主动上限约束。
2. 封装内容用胶囊专用 DEK 加密。DEK 由**该用户客户端生成的唯一密码**派生并包裹。
3. 用户密码生成后不可修改，但用户可在客户端随时查看。
4. 机器持有一份由宿主 KEK 包裹的 DEK 副本，用于到期自动投递与后台备份。
5. 管理员**人工查看**胶囊内容时，必须输入该用户的密码；宿主不提供绕过入口。每次人工查看写审计（不含内容）。
6. 投递前，用户界面与管理界面都不显示内容。
7. 宿主离线错过投递时间：恢复后补投递一次，标注原定时间（B-4）。

## 验收

- [ ] AC-27 每个 CR 的主路径各一条测试。
- [ ] AC-27 每个 CR 的边界（审批、静默窗、限额、标注、加密）各一条测试。
- [ ] A-11 管理员人工查看时密码错误则拒绝；密码正确才解密；两种情况都写审计。
- [ ] A-11 用户密码修改接口不存在（或调用返回 forbidden）。
- [ ] A-4 开启主持模式后 `GroupAiSettings.autonomousInterjection` 为 true。

## 剩余创意功能实现状态（阶段十一，2026-12-02）

本阶段补齐 CR-01/04/05/08/09/10/11 的**宿主侧**子模块（认证 HTTP + SQLite 持久化 + 边界闸门 + 测试），不改客户端、不实机。每项都有主路径与边界测试，匿名/伪造 401、跨 owner 404、非法输入 400、正文 AES-GCM（无自由正文的 mood/hosting 除外）、审计不含正文。默认装配只追加：迁移 804/805/806/807/808/809/813、`jingyu_host.dart` 服务与模块注册、`Routes` 常量。

| CR | 目录/迁移 | 已验证（宿主单测/路由/真实 SQLite） | 明确缺口 |
|---|---|---|---|
| CR-01 灵魂画布 | `canvas/` 804 | 事务内递增 seq + afterSeq 差集同步（含第二设备）；clientStrokeId 幂等重放；participation 默认 off，off 时 AI 写入 forbidden；导出 manifest 带 `coCreated=true` 与“共创”文案；笔画正文密文；conversationId 仅接受 owner↔该 AI 的 canonical 私聊（否则 400）；15 项测试 | 无 WebSocket/实时推送；AI 作画端口不装配、不自动调度；PNG 渲染/水印绘制/朋友圈分享在客户端；群会话绑定未实现 |
| CR-04 情绪天气 | `mood/` 805 | 双方今日天气手选/受开关约束的推断；dayKey 仅服务端 clock+显式 offset；关怀闸门=连续 3 日低气压+每日 1 次+跨夜静默窗+开关（默认关怀/推断关闭）；11 项测试 | 无生活引擎/聊天情绪推断器/关怀生产触发链与真实发消息；无客户端常驻卡片 |
| CR-05 双人小剧场 | `theater/` 806 | 多剧本/世界书；加密回合；存档=完整加密快照+存档点截断续玩（旧分支不残留）；branch_revision 使模型在途时 restore 后旧 advance 一律 409 conflict 且旧叙述不落库；会话列表与详情同为 active 归属过滤（易主/停用即消失）；列表响应带 no-store；集锦 generated=true+标注/水印与上限；风格预设仅 pattern/replacement、导入 pendingReview、本人审查后才作用于展示副本；未配置 Narrator 时 turns 返回 503 model_unavailable 且不写回合；剧场操作后 persona/memory 表 SQL 计数为 0；17 项测试 | 无真实模型 Narrator；无客户端/实时渲染/分享图渲染；FR-59 同级内容审核在真实生成侧 |
| CR-08 AI 群主持人 | `hosting/` 807 | 仅活人群主管理；开启经既有 `GroupAiPolicy` 公开接口联动 `autonomousInterjection=true`（A-4，含公开 getSettings 回读验证）；M04 公开接口支持可选群共享间隔（默认 30s、显式值 >=30s、省略保留旧值），开关/间隔/A-4 联动/提交前回读/审计在**同一事务**完成，无外挂 SQL 或第二写事务；每日上限、静音、未被 @ 且自主插话关闭时拒绝、关闭立即阻断；18 项测试（另有 M04 策略回归 33 项） | 无群 AI 生产触发链/文案生成/真实投票与精华产物；行为记录均为 intent_recorded |
| CR-09 生成式礼物 | `gifts/` 808 | approvalRequired 固定开；状态机 pendingApproval→approved/rejected（**不宣称送达**，无 deliveredAt）；transfer 仅 approved→transferPending，接收方 accept 前不可见；payloadRef 事务内校验=本人 image 附件（不存在/他人/非图片 400）；全部响应 generated=true+“生成”标注且如实带 generationVerified=false、deliveryVerified=false；14 项测试（与 CR-10 合计 26） | 不生图、不接生成前审核/配额/媒体解析/消息投递/通知；generationVerified 需生成 provenance 源 |
| CR-10 记忆博物馆 | `museum/` 809 | AI 提议一律 proposed，owner approve 才 onWall；owner 提议直接上墙；ownerOnly 对 AI 查看者不可见；remove 撤下且重复操作冲突；配文密文；12 项测试（与 CR-09 合计 26） | 生产记忆/相册授权源未接，sourceConfirmed 只是声明，响应如实标 sourceAuthorizationVerified=false；AI 查看只有服务视角无 HTTP |
| CR-11 语音信箱 | `voicemail/` 813 | 双向留言（direction 服务端决定，AI 留言无 HTTP）；转写端口默认未配置保持 pending、异常降级 failed；任何转写状态都返回 audioRef，playable 由附件联表决定（仅 voice+audio，附件删除即降级 false）；listenedAt 仅接收方首次读取写入（owner 仅 aiToOwner，AI 经内部 readForAi 读 ownerToAi）；AI 留言日限+静默窗；transcript/summary 密文；默认装配附件归属+类型在留言事务内用 Tx 校验（含真实 buildHost 回归）；15 项测试 | 无真实转写厂商；无系统通知/推送；未接来电一键语音信箱入口未接线；不处理音频上传/转码本体 |

阶段十一合计 **102 项新增宿主测试**（canvas 15、mood 11、hosting 18、theater 17、gifts+museum 26、voicemail 15，另有装配断言更新与 M04 策略回归 33 项），并回归 goals/time_capsules 19 项。整体验收仍以 AC-27 的端到端口径为准：本阶段只覆盖宿主侧，客户端 UI、真实模型/TTS/转写、实时推送与真机验收均未完成。
