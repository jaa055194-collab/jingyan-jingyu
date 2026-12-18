# G3b PR1 宿主侧证据摘要（host-bridge；可合入 `apps/client_flutter/evidence/r3/batch1/G3b/host/`）

- 工单：`history-g3b-bbdc9cfa9643`；基线 `main@67150695726d838a6c96c7216ee3dca58e4d5a27`
- 范围：仅宿主侧只读历史接口 `GET /api/v1/ai-profiles/{aiId}/owner-direct-history`（G3b PR1）。core seed/preparer/journal、客户端 `OfficialHistorySource`、Android 驱动由 Lead 交付，其证据不在此文件。
- 实现与设计详见同目录 `notes/host-bridge-investigation.md`（工作区票据目录）。
- 所有结果来自本机 2026-12-18 实际运行（Windows x64，Dart 3.14.0；`apps/host` 复用既有 build hooks 缓存）。

## 1. 变更文件（全部在 `apps/host` + 共享 `routes.dart`；无迁移/新表）

| 文件 | 类型 | 说明 |
|---|---|---|
| `packages/jingyu_protocol/lib/src/routes.dart` | 共享协议常量（纯增量） | `Routes.ownerDirectHistory = '/api/v1/ai-profiles/{aiId}/owner-direct-history'`（86-91 行） |
| `apps/host/lib/src/brain/owner_direct_history.dart` | 服务（纯增量） | 公开 `OwnerDirectHistoryArtifact/Turn/Page`；可选注入 `ContentReferenceService`；`loadPageInTx`：与 `loadInTx` 同配对规则、SQL 侧完成完整性/有效性过滤与按 `turnSeq` 倒序分页、墓碑跳过、A1 产物裁决；既有 `loadInTx`/`pairStillVisibleInTx` 行为与默认预算不变 |
| `apps/host/lib/src/brain/owner_ai_reply_status_module.dart` | 路由（纯增量） | 构造可选 `OwnerDirectHistory`；`mount` 追加 `GET Routes.ownerDirectHistory`；`_getDirectHistory`：同事务凭据复验 + 活跃 owner-AI grant + 严格参数 + 快照/水位/响应；既有 `owner-reply` 路由不变 |
| `apps/host/lib/src/references/content_references.dart` | 共享引用服务（最小公开） | 新增公开常量 `messageAttachmentSlot='attachment'`（原私有 `_messageSlot` 的别名，值不变） |
| `apps/host/lib/src/composition/brain_modules.dart` | 装配 | 将 `inputs.history` 注入 `OwnerAiReplyStatusModule` |
| `apps/host/lib/jingyu_host.dart` | 装配 | `OwnerDirectHistory(cipher: ..., references: conversation.references)` |
| `apps/host/test/owner_direct_history_http_test.dart` | 新增测试（707 行，7 项） | 真实 `buildHost` + 真实 SQLite + 真实 HTTP（`serve`） |

**无 DB 迁移、无新表/索引、无 consent/messages 语义改动、无会话创建/写回/派发/审计写入。**

## 2. 新增测试：真实 host + 真实 SQLite + 真实 HTTP

命令与结果：

```powershell
cd repo/apps/host
dart test -r expanded test/owner_direct_history_http_test.dart
# => 00:00 +0: loading ... (setUpAll ~2:20，真实 buildHost 首次启动)
#    02:20 +0: complete turns, AI display name and metadata come from the real host
#    02:21 +1: 120 complete turns page newest-first with frozen snapshot cutoff
#    02:23 +2: edited and recalled turns are omitted from the full history
#    02:23 +3: unpaired, incomplete, mismatched, empty and tombstoned turns are omitted
#    02:23 +4: artifact references use the A1 unified decision and keep unavailable entries
#    02:23 +5: auth, ownership, query validation and active-grant gate fail closed
#    02:24 +6: empty history is an empty page with boundary zero
#    02:24 +7: (tearDownAll)
#    02:24 +7: All tests passed!
```

测试来源说明：
- **真实 HTTP 路径**（真实 `DbAuthenticator`/`Pipeline`/`serve`/SQLite/组合根）：开 consent `POST /api/v1/ai-profiles/{aiId}/direct-conversation`、写完整轮次 `POST .../android-private-chat`、编辑 `POST .../messages/{id}/edit`、撤回 `POST .../messages/{id}/recall`、撤权重开 `DELETE/POST .../direct-conversation`、读取新路由、以及普通 `/sync` 撤权后仍 200。
- **canonical fixture**：仅用于公开发送路由无法直接产生的场景（pending/failed/未配对/错请求号/错发送者/空文本/墓碑、带 `attachmentId` 的配对文本消息 + `attachments`/`content_refs`），按真实 writer 的同一表结构、同一加密 AAD 写入；测试注释已标明。

| # | 用例 | 覆盖验收点 |
|---|---|---|
| 1 | 完整轮次、AI 名、元数据来自真实宿主 | AI 名来自绑定 AI 账号 `display_name`；`ownerAccountId/aiProfileId/aiAccountId/conversationId/grantRevision/snapshotSeq/conversationRevision/firstVisibleSeq`；首末轮文本与顺序；`userSeq/assistantSeq/revision/sender/requestId/UTC 时间`；**同文异 ID 各保留一次**；无产物时 `artifacts=[]` |
| 2 | 120 完整轮次分页 + 冻结快照 | 最新页优先 50/50/20；`hasMore`/`nextBeforeSeq=142→42`；页内旧→新；120 个不同 `userMessageId`/`turnSeq` 无重复无漏；快照后追加第 121 轮：`cutoffSeq=240`（含端）时仍返回 71–120 且 `snapshotSeq=240`，不冻结尾页出现 121 |
| 3 | 旧消息修订（真实 edit + recall） | 被编辑/被撤回两轮从完整历史中省略；剩余轮次正确；`conversationRevision=2` 保留修订游标供 PR2 换代 |
| 4 | 缺配对/空消息/无效轮次省略 | 未配对、pending、failed、reply 请求号不符、错发送者、空 user/assistant 文本、删除水位墓碑全部不返回；仅 2 条有效轮次 |
| 5 | 产物 A1 裁决 available/unavailable | 配对文本消息 `body.attachmentId` + `name`；`attachments`+`content_refs` active → `state=available/reason=visible/kind=image/mime=image/png/size=123/fileName=picture.png/refId/version=1/artifactId=attachmentId`；`content_refs.state=revoked` 后同一轮仍在，产物 `state=unavailable/reason=state:revoked`，元数据保留、无字节/路径；另一轮引用不存在附件 → `state=unavailable`、reason `no_ref`/`content_missing`、`kind` 非空、`mime` 非空回退 `application/octet-stream`、无 `fileName/size`（客户端严格解析可接受） |
| 6 | 鉴权/归属/参数校验/活跃 grant 门禁 | 匿名 401；他 owner 404；非自己 AI 404；非法 aiId 400；`limit=0/101/abc`、`beforeSeq=-1/1.5`、`cutoffSeq=x`、未知键 400；`beforeSeq=0` 空页 `snapshotSeq=2`；真实撤权后新路由 404 而普通 `/sync` 仍 200；真实重开（revision 3）后恢复可读且 `grantRevision=3` |
| 7 | 空历史 | 200；`snapshotSeq=0`、`conversationRevision=0`、`hasMore=false`、`turns=[]` |

## 3. 受影响既有回归（真实运行）

```powershell
cd repo/apps/host
dart test -r compact test/owner_ai_reply_status_test.dart test/owner_direct_history_test.dart `
  test/android_private_chat_shared_history_test.dart test/delete_watermark_test.dart `
  test/owner_history_context_observer_test.dart test/content_references_test.dart `
  test/default_assembly_order_test.dart test/owner_ai_direct_routes_test.dart
# => 01:12 +69: All tests passed!
```

说明：`owner_ai_reply_status_test`（既有 owner-reply 路由）、`owner_direct_history_test`（短上下文配对不变）、`android_private_chat_shared_history_test`（真实直聊共享历史）、`delete_watermark_test`（墓碑排除）、`owner_history_context_observer_test`（`OwnerDirectHistory` 注入构造兼容）、`content_references_test`（A1）、`default_assembly_order_test`（默认装配顺序）、`owner_ai_direct_routes_test`（consent 撤权/重开与 `/sync` 读权）。

## 4. 静态分析与架构门禁

```powershell
cd repo/apps/host
dart analyze --fatal-infos
# => Analyzing host...
#    No issues found!   (exit 0)

cd repo
python tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json `
  --baseline tool/architecture/import_baseline.json --fail-on-new
# => 0 new cross-module edges; baseline 106, current 106   (exit 0)
```

- 新增 import 不产生跨模块边：`brain/owner_direct_history.dart` 新增 `../references/content_references.dart`（policy `sharedPaths` 含 `apps/host/lib/src/references`）；`brain/owner_ai_reply_status_module.dart` 新增同模块 `owner_direct_history.dart`；`composition`/`jingyu_host.dart` 本就在装配层。
- 未新增 host 模块，`default_assembly_order_test` 通过。

## 5. 最终结果（回填）

- 新增测试：**+7 All tests passed**（2:24）。
- 受影响回归：**+69 All tests passed**（1:12）。
- 架构门禁：**0 new edges**（106=106）。
- `dart analyze --fatal-infos`：**No issues found!**（exit 0）。
- 未跑：host 全量（CI `check`/`linux-host`/`host-report`）；client/Android JVM（Lead/PR 作者）；真机/私有 DSH 集成（待验）。

## 6. 公开可证 vs 私有待验

**公开可证（本证据）**：完整轮次配对与省略规则；AI 名；首末轮与 120 轮分页/游标/冻结快照；同文异 ID；旧消息编辑/撤回后省略与 `conversationRevision`；未配对/空/墓碑排除；产物 A1 `available/unavailable`；活跃 grant 门禁（撤权 404、重开恢复、普通聊天 `/sync` 仍可读）；只读无写入。

**私有/真机待验（不得据此宣称产品验收通过）**：
- 锁定版 DSH 实际 `validateSessionLog`、`sessionData.create(header,{seed})`/`flush`、`agents.createFromData`、`workspace.attachSession`、中断恢复与原 ID 补关联；
- 官方 Web 页面真实显示 AI 名/首末轮/120 轮翻页/产物可读/后续问答；
- 真实模型请求中人格/历史/时间/当前输入各一次、历史工具零重放；
- 独立运行时重启、真实撤权/切号、旧页面失效、ARM64 长历史性能；
- 宿主 `expectedBoundary`（DSH 日志末端排他偏移）真实扩展回传；`workspaceId/personaVersion/authGeneration/sessionGeneration/importBatchId` 由客户端/驱动产生，不在本宿主接口。

## 7. 已知限制（摘要；详见 investigation §5）

1. 配对轮次沿用 `OwnerDirectHistory`：双方 `kind='text'`；**图片/文件/语音轮、未配对生图、agent artifact 不入 PR1 种子**（当前产物仅覆盖配对文本消息 body 的 `attachmentId` 引用）。若验收要求，需 Lead 决定扩展选择规则。
2. 统一读模式下产物依赖 A1 `content_refs`（旧消息靠启动回填）；缺 ref 显示 `unavailable`（`no_ref`），不伪造可读。
3. 未采纳的 pre-P1b Android 私聊行不在 canonical，不出现；客户端 seed 前应先完成已有私聊同步/采纳。
4. 编辑/撤回轮次被省略而非显示新/旧正文；PR2 依据来源 ID 消失/revision 变化换代。
5. 本接口对 owner 也要求活跃 grant（Lead 决定）；`/sync` 按 `taggedReadInTx` 仍对原 owner 开放；撤权围栏最终由 G3a/映射/驱动执行。
6. 未加 `owner_reply_attempts` 复合索引；超长历史如需优化在 PR2 迁移处理；单页扫描上限 2000（极端大量墓碑/不可解密时可能返回带游标的空页）。
