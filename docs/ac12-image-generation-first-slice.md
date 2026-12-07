# AC-12 生图首片追踪（非完整验收）

> 来源：v4.2 FR-57~60、FR-59 默认表、NFR-05/06/10、AC-12；`docs/architecture/02-decisions.md`
> C-8 与其优先级说明。2026-12-06 用户另决定：生成前审核暂由响应生图模型提供商负责，
> 不新增独立审核器。本文件只记录当前分支的宿主控制面首片；`docs/acceptance.md`
> 与 `docs/requirements-traceability.md` 由另一个纯文档收尾 PR 持有，待其合并后再
> 再做 canonical 矩阵更新。不得把本片计为 AC-12 主链通过。

| ID | 判据摘要 | 当前分支实现 | 检查 | 状态/缺口 |
|---|---|---|---|---|
| AC12-S01 | 未绑定生图时工具不可见 | `generate_image_visible` 由 `imageGen` 绑定 + `image_enabled` + `on_user_request` 共同计算；未绑定/未开启均为 false | `image_generation_test` 默认、绑定、启用、clear 后禁用；`image_generation_routes_test` 默认与 HTTP 投影 | 部分已验证：宿主 API 投影通过；Android/桌面 `/画图` 入口未接 |
| AC12-S02 | FR-59 细开关默认值 | migration 506 持久化 `image_enabled=0`、`on_user_request=1`、其他生产者开关=0、`approval_required` 固定 true、`daily_cap=5` | 默认投影与不可写硬字段测试 | 部分已验证：仅宿主设置；生产者流程未接 |
| AC12-S03 | `to_friends` 硬关/逐好友授权 | 全局 `to_friends=false` 仍不可写；migration 507 按 (owner, AI profile, friend) 记录 grantor/revocation；owner 可 grant/list/revoke，最终消息事务复核有效授权与 AI↔friend 私聊 | `generated_image_delivery_test`、`image_generation_friend_routes_test` 覆盖授权/撤回/重授、跨 owner、群聊排除和最终追加复核 | 宿主私聊路径已验证；授权不扩展到群聊/朋友圈发布，端侧授权 UI 仍待接 |
| AC12-S04 | 审批 | 设置固定 `approval_required=true` | HTTP 拒绝改写 | 审批类型未入统一收件箱；日记/朋友圈/礼物投递未接 |
| AC12-S05 | 生成与标注 | OpenAI-compatible `/images/generations` b64 一次出站；PNG/JPEG 魔数校验；owner 原件保留；投递时复制为 AI-owned 会话附件，canonical image message 由 AI 署名并带 `generationId/generated/generatedLabel=生成`；owner↔own-AI 需既有 direct consent，AI↔friend 需有效逐好友授权 | adapter/service/HTTP 测试；`generated_image_delivery_test` 验证 owner/friend 投递、原件保留、字节读取、幂等、撤回、群聊排除及伪造标注拒绝 | 宿主 owner 私聊与逐好友私聊投递已验证；日记/朋友圈/礼物实际投递未接 |
| AC12-S06 | 禁真人/公众人物/未成年人/冒充 | 按 2026-12-06 用户决定，由响应生图模型提供商负责审核；本片保留 `RuleBasedImagePromptPolicy` 词面拒绝，HTTP 只暴露 category | service 四类禁止与 calls=0；HTTP category 测试 | 提供商审核能力与输出边界未实测；词面基线不构成语义保证 |
| AC12-S07 | `daily_cap` 生效 | 每 AI/日按 `currentDayKey` 串行记账；in-flight 占位、失败释放、幂等重复不新增 | cap1 阻塞、失败释放与成功计数；HTTP cap0/category 测试 | 服务层已验证；尚未接入 FR-58 预算与真实多并发宿主 |
| AC12-S08 | 安全与隐私 | `UrlGuard` 出站复验、不跟随重定向、b64 限制 8MiB、prompt 加密、密钥不出 HTTP、审计无 prompt | adapter 失败泄密测试、service 加密回读、HTTP 严格输入 | 未测真实厂商；本机 provider 生图窄例外暂不支持 |
| AC12-S09 | 跨用户隔离 | service/route owner 来自认证主体；跨 owner AI 404 | route/service foreign AI 测试 | 已验证当前 API 面 |

## 待产品/架构决定（不可在测试中悄悄选择）

1. `to_friends`：全局设置继续硬关。逐好友键/授权人/撤回已在 second slice 落地；
   群聊、朋友圈、礼物、统一审批仍不使用该授权。
2. 审批点：生成后审批只阻止发布，还是生成本身也要审批；拒绝/编辑/过期/批量语义未定。
3. 附件/投递归属：canonical 私聊已采用 AI-owned 复制并保留 owner 原件；礼物仍要求 owner-owned，其投递归属仍未统一。
4. 日记账导出：506/507 表尚未加入用户导出清单；离开清理由既有表驱动兜底覆盖。
5. `/画图` UI 与设置入口的端侧位置和旧插件 `image_gen` 映射。

## AC-12 second slice（2026-12-07，宿主已验证；非完整验收）

已实现（migration 507 + 新路由/最终事务复核）：
- `GET /api/v1/ai-profiles/{aiId}/image-generation/friend-grants`、
  `PUT|DELETE .../friend-grants/{accountId}`：owner 记录/撤回按
  `(owner, AI profile, friend)` 的授权，含 grantor 与 revocation；重复授权/撤回幂等。
- `POST .../friend-grants/{accountId}/conversation`：仅在有效授权内
  resolve/create 精确 `AI↔friend` canonical direct pair，返回
  `{conversationId,kind:'direct',accountLow,accountHigh,createdAt}`。
- `POST /api/v1/ai-profiles/{aiId}/image-generations/{generationId}/delivery`：
  body `{friendAccountId,conversationId,clientMsgId}`。AI 从生成记录推导；
  friend 路径复核有效授权；owner 路径复核既有 owner↔own-AI direct consent；
  精确私聊、friendship/block、AI-owned 附件在 SQLite 最终追加事务复核。
- canonical message `kind='image'`、`senderId=AI account`、
  body 精确 `{attachmentId,generationId,generated:true,generatedLabel:'生成'}`；
  普通 HTTP send/edit/schedule 不能伪造 reserved provenance。
- owner attachment library 保留原件；消息读取继续使用既有
  message-scoped image-byte route，因此现有 image widgets 无需新字节协议。

仍不做：AI proactive/selfie/sticker/diary/moment 生成者，群聊或朋友圈发布，
统一收件箱审批，gift 投递，用户导出 506/507，真实 provider/设备验收；
任何套件通过不等于 AC-12 主链验收。

## AC-12 producer/diary/moment slice（2026-12-07，本票）

- Migration 508：`image_generations.scene`；`ImageGenerationService.generate(scene:)`
  对六类生产者场景分别按细开关 + 绑定 + `image_enabled` 门控，`daily_cap` 共用。
- `ImageProducerService`/`ImageProducerModule`（60s）：自拍/贴纸/聊天主动图/主动发
  主人图 → `deliverToOwner`（AI 作者、canonical 生成标注）；日记/朋友圈 → 只创建
  `image_approval` 待审项，不直接落产物；静默窗与全局停止直接跳过。
- `ImageApprovalService` + 收件箱 `image_approval`：approve 在同一事务写日记配图或
  发布 AI 生成朋友圈；reject/expire 不产生产物；moment 的 AI 附件复制在事务外准备。
- Migration 312 为动态加图与生成标注；`GET /moments/{momentId}/attachment` 先校验
  可见性再读作者名下有界图片。Migration 620/621 承载日记配图与审批表。
- 客户端：朋友圈/日记显示配图与「生成」标注，收件箱可预览并批准/拒绝生图待审项。

仍不做：真实 provider 输出/审核能力、真机验收、FR-58 预算联动、生成台账导出、
CR-09 礼物的生成来源标记。任何套件通过数都不等于 AC-12 验收通过。

