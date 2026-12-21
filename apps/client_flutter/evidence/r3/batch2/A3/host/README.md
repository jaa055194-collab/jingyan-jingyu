# R3/A3 (1/2) — 宿主：我的附件引用分页、隐藏与单引用撤销

Date: 2026-12-21（local Windows）。基线：`main@c53617531`（N2 #481/#482 已合并；A1/A2/M2/D2/M4/W5 已在 main；A3 分支已 rebase 到该基线）。
A3-1 无 UI 改动，无可视 Before/After；UI 证据见 A3-2（`../`）。

## 交付内容

- **迁移 1329**（`apps/host/lib/src/references/my_attachments_migrations.dart`）：
  - `content_refs.created_at_us` 整数微秒排序键 + 旧行回填（`strftime('%s')*1e6 + substr(...,21,6)`，兼容 `.123Z` / `.123001Z` / 无小数），修复 1312 的 TEXT 排序在同毫秒不同精度下顺序错误；
  - `idx_content_refs_page(state, created_at_us DESC, source_kind DESC, ref_id DESC)`；
  - `content_ref_hidden(account_id, ref_id, hidden_revision, hidden_at, PK(account_id, ref_id))`。
  - 编号与 A4 协调：main@c53617531 已占 1300–1325（A1 1312、M2 1313、agent/G5 1314–1316、W5 1317–1319、T4 1320、D2 1321–1322、N2 1323–1325）；A3 用 **1329**，建议 A4 用 1326–1328（已写 `work/A3-A4-coordination.md`）。
- **`ContentReferenceService`**（`references/content_references.dart`）：写入 `created_at_us`；新增事务内 `evaluateRefInTransaction`（按引用分页复用 A1 逐来源裁决）、`assertRefRevisionInTransaction`（来源撤销的乐观并发检查）。未使用 `visibleAttachmentIds()`（压缩附件 ID 且有 10 万扫描上限）。
- **`MyAttachmentsService`**（`references/my_attachments.dart`）：
  - `list`：可见引用按 `(created_at_us DESC, source_kind DESC, ref_id DESC)` keyset 分页；单事务内分批扫描候选、调用 A1 裁决、排除隐藏项，直到取够 `limit+1`；返回安全元数据（不含路径/摘要/正文/加密列），`generated_image` 额外给 `sourceAiId` 供既有图片路由预览。
  - 游标：复用 `SearchCursorCodec`（移动到共享 `security/search_cursor.dart`，`messages/search_cursor.dart` 保留兼容 export；零新增跨模块边）；HMAC 绑定账号 + 归一化筛选（`sourceKind`/`conversationId`）+ 位置 + 版本；篡改/换号/换筛选 → 400 invalidArgument。
  - 隐藏：`hidden_revision` 绑定隐藏时修订；同修订持续隐藏；来源替换/撤销重新生效（revision 增长）后新版本恢复展示；可主动取消隐藏；只影响本人列表，不触来源/他人/字节/配额。
  - 单引用撤销：按 `sourceKind` 分派至原来源授权与事务：消息撤回（`MessagesModule.recallMessage`，沿用成员/发送者/24h/副作用/审计）、群文件/群相册删除（`GroupFilesService/GroupAlbumService.delete`，仅条目事务，不调用 `deleteAttachment`）、动态删除（`MomentService.deleteMoment`，遵循仅人类作者规则）、生成图（owner 事务标 revoked + revision）、Agent 产物（owner 事务删除 `owner_files` 归属行并标 deleted + revision，保留附件行/字节）。请求带 `expectedRevision`，来源已变化 → 409 conflict；来源变更、引用状态与 revision 在同一来源事务提交（消息/群文件/群相册/动态）；`content_ref.revoke` 审计只含 id/状态。**从不删除 attachments 行/blob**，物理回收交 A4。
- **协议**（`packages/jingyu_protocol/lib/src/routes.dart`）：`Routes.myAttachments`（`GET /api/v1/my-attachments`）、`Routes.contentReferenceHidden`（`PUT /api/v1/content-refs/{refId}/hidden`）、`Routes.contentReferenceRevoke`（`POST /api/v1/content-refs/{refId}/revoke`）。
- **HTTP**（`messages/attachments_module.dart`）：严格 query/body 白名单与类型校验；响应 `cache-control: no-store`、`x-content-type-options: nosniff`；错误映射 400/404/409/403。
- **生产装配**（`composition/conversation_modules.dart`、`composition/migration_plan.dart`）：构造 `MyAttachmentsService` 并以消息/群文件/群相册/动态真实服务接线；`AttachmentsModule` 挂载三条新路由。

## 验收对照（A3 宿主侧）

| 验收点 | 覆盖 | 结果 |
|---|---|---|
| 同毫秒翻页不重不漏、排序三元组 | `my_attachments_http_test.dart` 4 条同微秒引用 limit=2 两页、期望排序、游标续页 | 通过 |
| 游标绑定账号与筛选、篡改拒绝 | 同上：换 bob、换 `sourceKind`、篡改游标 → 400；原账号/原筛选成功；过滤 `sourceKind`/`conversationId` | 通过 |
| 同文件两群撤一处 / 共享对象单处撤销 | 同一 attachment 的 message+group_file 两引用：撤 group_file 后消息引用仍可读/元数据 200；撤消息后群文件引用仍可读；字节/行保留；同内容两群各撤一处另一处可用 | 通过 |
| 换号、退群重入 | 群成员退群后列表/撤销不可见；重新入群但 joined-at 晚于条目 → 不可见；群主换号视角一致；直聊仅成员可见 | 通过 |
| 隐藏不影响他人、修订后恢复 | bob 隐藏后仅 bob 列表少一项，alice 仍见；重复隐藏幂等、取消恢复；消息编辑换附件（revision 1→2）后 bob 重新可见新版本；隐藏不可见引用 → 404 | 通过 |
| 单引用撤销权限/冲突 | 非发送者/非上传者/非所有者 → 403/404；未知 ref → 404；`expectedRevision` 过期 → 409，新修订成功；坏 body → 400 | 通过 |
| 生成图 / Agent 产物 / 群相册 / 动态来源规则 | owner-only 生成图与 Agent 产物撤销保留字节；群相册上传者/群主/成员规则；AI 动态仅好友可见但来源规则拒绝非作者撤销 | 通过 |
| 微秒排序键回填 | `migration 1329 backfills microsecond ordering key and index`：`.123Z` 与 `.123001Z` 回填差 1μs，按整数键排序正确；索引与隐藏表存在 | 通过 |
| 旧接口回归 | 见下回归命令 | 见结果 |
| 生产接线 | `AttachmentsModule` 经 `composeConversation` 真实装配；真实 SQLite + HTTP Pipeline 测试覆盖 | 通过 |

## 运行的命令与结果

```text
cd apps/host && dart pub get --offline        # fresh worktree
cd apps/host && dart analyze --fatal-infos    # No issues found
cd apps/host && dart test test/my_attachments_http_test.dart -r compact
  # 6 tests passed (5 behavior + 1 migration backfill; 2026-12-21)
python tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json --baseline tool/architecture/import_baseline.json
  # 0 new cross-module edges; baseline 106, current 104 (2 edges removed by moving cursor codec into shared security path)
```

回归测试（真实 SQLite/Pipeline）：`attachments_test`, `attachments_list_test`, `attachment_message_test`, `message_attachment_content_test`, `content_references_test`, `content_visibility_http_test`, `content_ref_backfill_test`, `content_download_http_test`, `message_recall_test`, `message_edit_test`, `group_files_test`, `group_album_test`, `moments_service_test`, `moments_routes_test`, `agent_owner_files_test`, `voice_room_test`, `message_search_test`, `default_assembly_order_test`, `host_models_assembly_test`, `models_composition_test`, `b1_durable_task_test`（schemaVersion 期望更新为 1329）— 结果见 PR1。

## 边界与待验

- 物理回收、配额、到期由 A4 负责；A3 撤销后仅保留对象行/字节直到 A4 判定无 active 引用且无持有。
- AI 自主动态没有删除写路径（`MomentService._writer` 仅人类）：朋友可读但不可经此入口撤销，与现有来源规则一致。
- 真机/真实 Android 保存分享见 A3-2；宿主侧为真实 SQLite 与 HTTP，无真机依赖。
- 合并由 dsh 机器人执行普通 merge commit，不启用 auto-merge。
