# R3/A3 (2/2) — 客户端：我的附件、预览下载卡、撤销与保存分享

日期：2026-12-23。范围：`apps/client_flutter`。基线：`main@92a01526`（#484 已合入，`999eba00`）；变更后：本 PR head。

A3-1 宿主部分见 [`host/README.md`](host/README.md)（#484）。本 PR 不改宿主协议/迁移/路由。

## Before / After 视觉证据

全部截图是 `flutter test --update-goldens` 输出的真实 Flutter 渲染（不是 mockup/拼图）：390×844 或 1280×960、浅色主题、`msyh.ttc` CJK 字体、Material 图标字体。截图位于 [`capture/`](capture/)，对应 capture test 也在同目录。

基线截图命令（在 `main@92a01526` 的 worktree 中，`apps/client_flutter` 下）：

```text
flutter test --no-pub --update-goldens \
  --dart-define=CAPTURE_STAGE=before \
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
  --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf \
  evidence/r3/batch2/A3/capture/settings_entry_capture_test.dart \
  evidence/r3/batch2/A3/capture/chat_file_before_capture_test.dart \
  evidence/r3/batch2/A3/capture/legacy_attachments_capture_test.dart
```

变更后截图命令（在本 PR 的 worktree 中）：

```text
flutter test --no-pub --update-goldens \
  --dart-define=CAPTURE_STAGE=after \
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
  --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf \
  evidence/r3/batch2/A3/capture/settings_entry_capture_test.dart \
  evidence/r3/batch2/A3/capture/chat_file_capture_test.dart \
  evidence/r3/batch2/A3/capture/my_attachments_capture_test.dart \
  evidence/r3/batch2/A3/capture/download_card_capture_test.dart
```

### 1. 普通用户设置入口：`设置 → 通用 → 我的附件`

| Before (`main@92a01526`) | After (本 PR) |
|---|---|
| ![settings before](capture/settings-entry-390x844-before.png) | ![settings after](capture/settings-entry-390x844-after.png) |

同场景：同一 `SettingsScreen`、同一滚动锚点（`开机自启动`）、390×844、浅色。Before 的「通用」只有「开机自启动」，附件只读入口仅在开发者工具；After 在「我的附件」位置新增普通入口，副标题说明列出全部可读来源引用与操作。

### 2. 聊天 `file` 消息气泡：纯文本 → 共享下载卡

| Before (`main@92a01526`) | After (本 PR) |
|---|---|
| ![chat before](capture/chat-file-390x844-before.png) | ![chat after](capture/chat-file-390x844-after.png) |

同一规范 `file` 消息（`季度报告.pdf`，同一会话/消息 ID/相邻消息），390×844、浅色。Before 只显示文件名文本；After 显示真实下载卡（安全文件名、来源/类别/大小、下载按钮；下载、校验后出现保存到本机/分享）。纯文本消息与布局不变。

### 3. 「我的附件」列表与旧只读「附件列表」

| Before (`main@92a01526`，旧入口目的地) | After (本 PR，新入口目的地) |
|---|---|
| ![legacy list](capture/legacy-attachments-390x844-before.png) | ![my attachments](capture/my-attachments-390x844-after.png) |

同 4 条 file/image/audio/文件记录、390×844、浅色。Before 是旧只读元数据列表（MIME/状态/会话/创建时间，不可操作）；After 是引用列表：来源筛选、会话筛选、来源/类别/大小/时间、预览、查看来源、隐藏、撤销与普通文件下载卡。1280×960 宽屏见 `my-attachments-1280x960-after.png`。

### 4. 列表 keyset 续页（After）

`my-attachments-page1-390x844-after.png`（首屏 2 条 +「加载更多」）→ `my-attachments-pagination-390x844-after.png`（滚动到「加载更多」）→ 点击后用宿主返回的 opaque 游标读取第 2 页 → `my-attachments-page2-390x844-after.png`（4 条无重复、无「加载更多」）。游标原样透传；认可见 [`my_attachments_api_test.dart`](../../../../test/my_attachments_api_test.dart) 与 [`my_attachments_screen_test.dart`](../../../../test/my_attachments_screen_test.dart)。

### 5. 下载卡状态（After）

| Idle | Verified download | Unavailable / revoked |
|---|---|---|
| ![idle](capture/download-card-idle-390x844-after.png) | ![downloaded](capture/download-card-downloaded-390x844-after.png) | ![failed](capture/download-card-failed-390x844-after.png) |

真实 `ContentRefDownloadCard` + 真实 A2 `ContentDownloader`（临时目录，真实分段校验）。Before 没有下载卡（见 `chat-file-390x844-before.png`）。下载中的逐段进度、取消后暂存清理、同一引用重试、保存/分享前版本复查与选择器返回后再次核验由 widget/bridge 测试覆盖（见下）；未把中间进度单独截图。

## 验收对照

| 验收点 | 证据 | 结果 |
|---|---|---|
| 同毫秒翻页 | 宿主 `my_attachments_http_test.dart` 在 rebase 后的 main 上复跑：4 条同微秒引用 limit=2 两页不重不漏、排序三元组、游标账号/筛选绑定与篡改拒绝（6/6）；客户端 `my_attachments_screen_test` 的 keyset 续页/加载更多失败保留行并重试同游标；`my_attachments_api_test` 游标原样透传、严格字段/响应校验 | 通过 |
| 同文件两群撤一处 | 宿主 `my_attachments_http_test`：同一 `attachmentId` 的 message + group_file 两条合法引用撤一条另一条仍可元数据/字节读取；两群同内容撤一群另一群仍可用；附件行/blob 保留（6/6）。客户端列表撤销确认框写明只作用于该 `refId`，`expectedRevision`、409 重读后再次确认、`my_attachments_screen_test` 覆盖 | 通过 |
| 换号 / 退群重入 | 宿主 `my_attachments_http_test`：群成员退群后不可见；重新入群但 joined-at 晚于条目仍不可见；直聊仅成员可见；换号（bob）游标拒绝与列表隔离。客户端：切号/锁定/登出时丢弃控制器与缩略图缓存（`refreshAccess`、`switchAccount` 测试）、缩略图键含 `accountId|refId|revision|bucket`；chat 卡片在会话/账号不匹配时诚实拒绝 | 通过（真机账号切换未验） |
| 清理后重试 | `content_ref_download_card_test`：真实分段下载中取消 → 暂存目录清理 → 同一引用重试 → 校验后可保存；失败（撤销/版本变化）→ 暂存删除/清理 → 重新下载；宿主回收字节或撤权显示「附件已不可用」并清除缩略图缓存、重新核对列表；A2 `content_download_test` 回归 | 通过 |
| 隐藏不影响他人 | 宿主 `my_attachments_http_test`：bob 隐藏后仅 bob 列表少一项，alice 仍见；幂等隐藏/取消恢复；消息编辑换附件 revision 增长后重新可见（6/6）。客户端隐藏只移除本人列表行并给「撤销隐藏」，恢复走 `hidden:false`；失败保留行并诚实提示 | 通过 |
| 文件搜索跳转 | `SearchScreen` 的 `FileHit` 点击走已有 `onOpenConversation` 打开来源会话；无入口/会话不可用/回调抛错时留在搜索页并提示；不伪造消息定位（协议只带 `attachmentId`+`conversationId`）。`search_matrix_test` 覆盖成功/无入口/不可用 | 通过（只到来源会话） |
| 保存 / 分享与授权时序 | 保存：`ACTION_CREATE_DOCUMENT` 选择目标 → **选择器返回后**重新核验当前账号/锁定/在线/来源版本/sha/size → 通过才 `completeStagedSave` 原生流式复制；不通过则 `cancelStagedSave` 删除本次创建的空目标文档；复制前原生再核源文件与大小，关闭输出流并核对目标大小；失败尽力清理残留。分享：`FileProvider` 仅暴露 `content_refs/` 子目录，`content://` + 临时读授权，发 Intent 前复查同一条件。`native_platform_staged_file_test` 覆盖“选择器打开期间切号”、待复制凭证/句柄校验、取消清理、失败映射；`content_ref_download_card_test` 覆盖“下载后分享前撤权”不分享并删暂存 | 自动化通过；真机未验 |
| 缩略图预算 | `content_ref_thumbnail_cache_test`：480px、10 条、16 MiB 解码/编码预算、并发 2、输入 ≤8 MiB、像素上限、LRU、账号/refId/revision/bucket 键、切号清理、撤销失效、失败保留到显式重试。`content_ref_media_test` 用真实 codec 验证 1600×800→480×240、600×1600→180×480、120×60 不放大（按比例、非拉伸解码） | 通过 |
| 预览范围 | 消息/群相册/动态/生成图图片 + 消息语音走各自现有受权路由；普通文件走 A2 下载卡；视频、群文件图片、Agent 产物、无 `sourceAiId` 的生成图诚实标「暂不支持预览」；HTML/SVG 仅下载由 A2 语义保持 | 通过 |
| 普通入口与旧入口 | 设置→通用「我的附件」默认可达；开发者工具保留旧「附件列表」并新增开关回退；`settings_my_attachments_entry_test` 覆盖默认开关、普通入口真实打开列表（无 runtime 时为诚实未连接态）、关闭后走旧列表、开发者工具开关 | 通过 |

## 实际运行的验证

- `flutter test --no-pub -r compact test/my_attachments_api_test.dart test/my_attachments_screen_test.dart test/content_ref_view_test.dart test/content_ref_thumbnail_cache_test.dart test/content_ref_media_test.dart test/content_ref_download_card_test.dart test/chat_file_download_card_test.dart test/native_platform_staged_file_test.dart test/settings_my_attachments_entry_test.dart test/search_matrix_test.dart` → **101 passed，0 failed**（2026-12-23；`tests-a3-final2.log`）。
- `dart analyze --fatal-infos`（`apps/client_flutter`）→ **No issues found**（`analyze-final.log`）。
- 宿主 #484 回归（rebase 后 main）：`cd apps/host && dart test test/my_attachments_http_test.dart -r compact` → **6 passed，0 failed**（`host-a3-regression.log`；本机重用了既有 sqlite3/onnxruntime 离线缓存，未联网下载）。
- Android JVM：`gradle :app:testDebugUnitTest --tests "com.jingyu.client_flutter.StagedFilePolicyTest" --offline` → **5 tests，BUILD SUCCESSFUL**（`android-policy-test.log`）；覆盖暂存文件名、32 位句柄、MIME 归一化、路径/控制字符/前导点/超长截断与代理对边界。
- 截图 capture tests：Before 3/3、After 6/6 全通过（`capture-before.log`、`capture-after*.log`、`capture-card4.log`）。

## 未验证 / 边界

- **真机未验**：Android 系统文档选择器实际交互、`ACTION_CREATE_DOCUMENT` 创建/覆盖与删除目标文档、实际落盘、`FileProvider` 跨应用临时读授权与接收方读取、真实切号/锁屏时序、剪贴板/通知无关。上述仅由 JVM 策略测试 + Flutter bridge/widget 测试覆盖，未做真机或 instrumentation 验证。
- 文件搜索命中只能可靠到达来源会话：当前 `FileHit` 只有 `attachmentId` 与 `conversationId`，没有可唯一定位文件引用的 `refId`/`messageId`；未扩展搜索协议。
- 视频、群文件图片、Agent 产物图片与无 `sourceAiId` 生成图暂无受权预览通道，界面如实说明。
- AI 自主动态没有删除写路径，好友可读但不可撤销；与 #484 口径一致。
- 撤销后不删 `attachments` 行/blob、不改配额；物理回收由 A4 负责。A4 回收/过期提示的完整客户端联调不在本 PR。
- 合并：按原流程请 dsh 普通 merge commit，不启用 auto-merge。
