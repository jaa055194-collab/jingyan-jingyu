# R3/M3 · 待发/历史续页与取消（「第 51 条」）— Before/After 证据

- 工单：`pending-m3-3bea9e9a40f9`（R3 排单 M3：待发续页、独立历史页签、取消与冲突核对）。
- **Before**：`main@87142df4` 的客户端（把 `scheduled_messages_dialog.dart` / `scheduled_messages_api.dart` 临时恢复到基线版本后渲染，跑完已还原，未提交任何生产改动）。
- **After**：`agent/r3-m3/pending-m3-3bea9e9a40f9` 的 M3 客户端（宿主 `c216b19c` + 客户端 API `83eb5954` + UI `5a3be55c`）。AFTER 截图在 UI 提交 `5a3be55c` 上捕获；其后只合入证据、独立验收测试与一处措辞微调（取消 400/409 且按 ID 回读仍 pending 时统一为「取消结果待确认」，不影响下列任一截图场景）。
- 真实 Flutter widget 渲染 + `matchesGoldenFile` 落盘；**不是 Android 模拟器/真机截图**，也不证明真实宿主端到端。**真机：缺设备，待补验。**

## 固定条件（两个阶段完全一致）

| 条件 | 值 |
|---|---|
| 视口 / DPR / 文本缩放 | 390 × 844 逻辑像素 / 1.0 / 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`；仅把 **Chip 标签**与**弹窗标题/正文**的 `fontFamily` 钉到 `Roboto`（见下方「字体说明」），其余与生产主题逐项相同 |
| 字体 | `C:\Windows\Fonts\simhei.ttf` 以 `Roboto`/`Ahem`/`FlutterTest` 载入；图标用 Flutter 缓存的 `MaterialIcons-Regular.otf` |
| 驱动 | `evidence/r3/batch2/M3/m3_scheduled_messages_capture_test.dart`，`CAPTURE_STAGE=before|after` |
| 入口 | 两个阶段都直接渲染生产 widget `ScheduledMessagesScreen`（真实 `ClientRuntime` + 回环宿主），不经聊天壳层 |
| 宿主 | 自带假宿主 `test/m3_scheduled_messages_host.dart`（已由 `m3_scheduled_messages_host_contract_test.dart` 13 用例自检）：BEFORE 用 `M3HostMode.legacy`（旧宿主：入库倒序取最近 50 条、无游标），AFTER 用 `M3HostMode.modern`（`status`/`limit`/`cursor`/`nextCursor`） |
| 数据 | 四个场景的行 ID、时刻、状态两阶段逐字节一致（定义在 `test/m3_scheduled_messages_host.dart`） |

### 字体说明（重要）

测试环境里 `fontFamily == null` 的样式会落到内置 Ahem 方块字。`app_theme.dart` 的
`chipTheme.labelStyle` 与 `dialogTheme.titleTextStyle/contentTextStyle` 取自未回填的
`JyTypography.textTheme(...)`（`fontFamily == null`），所以页签/筛选 Chip 与取消弹窗在
截图里会变成豆腐块。**生产代码未改**：驱动只在捕获用主题里给这三处补 `fontFamily: 'Roboto'`
（与 batch1/T3 的做法一致），生产设备上 null 族走系统默认字体，不受影响。

## 数据布局（两阶段相同）

- 场景 A：51 条待发送 —— `m3-far-future`（`2090-12-31T09:00:00.000Z`，最先入库、最远到期，即「第 51 条」）+ `m3-pending-00..49`（`2090-06-15T01:00:00.000Z` 起每分钟一条）。
- 场景 B：场景 A + 50 条终态（`m3-delivered-00..24` 已发送、`m3-cancelled-00..24` 已取消），入库顺序是「最新→最旧」的逆序。
- 场景 C：3 条待发送（`m3-pending-00..02`），取消回执异常（500）→ 核对中 → 按 ID 回读。
- 场景 D：旧宿主两档 —— 待发仍在最近 50 条窗口内（2 待发 + 3 终态）／最近 50 条里没有待发（3 待发先入库 + 50 终态后入库）。

## 场景与对照

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 51 条待发送 · 首屏 | `before/scheduled-51-pending-top.png` | `after/scheduled-51-pending-top.png` | BEFORE 从最新的 `pending-49` 起；AFTER 按到期升序，从最早的 `pending-00` 起 |
| 51 条待发送 · 底部 | `before/scheduled-51-pending.png` | `after/scheduled-51-pending.png` | BEFORE 底部「只显示最近 50 条。」；AFTER 底部是「加载更多」 |
| 待发第二页（第 51 条） | —（BEFORE 无续页） | `after/scheduled-51-pending-page2.png` | 远期第 51 条可见且带「取消发送」 |
| 取消确认 | — | `after/scheduled-cancel-confirm.png` | 弹窗原文「取消这条定时消息？」 |
| 取消后 | `before/scheduled-verifying.png`（基线只到「结果未知」） | `after/scheduled-cancelled.png` | AFTER 宿主确认取消后移出待发 |
| 待发 + 终态混排 | `before/scheduled-mixed-history.png` / `…-bottom.png` | `after/scheduled-mixed-history.png` | BEFORE 三种状态混在同一列表；AFTER 待发页只有待发送 |
| 历史筛选 | —（BEFORE 无历史页） | `after/scheduled-history-delivered.png` / `after/scheduled-history-cancelled.png` | 已发送 / 已取消·未发送 各自独立 |
| 核对中 | `before/scheduled-verifying.png` | `after/scheduled-verifying.png` / `after/scheduled-verified.png` | BEFORE「取消结果未知…请刷新已知 ID」；AFTER 行内「正在核对发送状态」→ 按 ID 回读后「已核对」 |
| 旧宿主提示 | `before/scheduled-legacy-scope.png` / `…-empty.png` | `after/scheduled-legacy-scope.png` / `after/scheduled-legacy-scope-empty.png` | BEFORE 无范围提示；AFTER 显示「当前宿主仅支持查看最近 50 条定时消息记录…」，待发为空也保留 |

## 运行

从 `apps/client_flutter`（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  evidence/r3/batch2/M3/m3_scheduled_messages_capture_test.dart `
  --dart-define=CAPTURE_STAGE=after `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

BEFORE 必须把 `scheduled_messages_dialog.dart` 与 `scheduled_messages_api.dart` 恢复到 `87142df4` 后再跑（驱动在 BEFORE 阶段会断言 M3 的页签/提示 key 不存在，防止在 M3 分支上误拍「假 Before」）。本次实际结果：AFTER 4 用例全通过（27.6s）；BEFORE（基线客户端）4 用例全通过（14.5s）。

## 文件与 SHA-256

Before（基线客户端 + 旧宿主语义）：

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/scheduled-51-pending-top.png` | 57278 | `b7474e4b32ae4e0cc17fbed40492870f083e6abeffed30ee61860c17b9ae8e23` |
| `before/scheduled-51-pending.png` | 80573 | `867926104bbbae6f863296babc2458a14ec79c3a8db4e23f3748014f3df358ec` |
| `before/scheduled-mixed-history.png` | 56124 | `79d72dd45366771c8131cf807b5b9e0aaba69cbfde0b3f02384d92853ec1331d` |
| `before/scheduled-mixed-history-bottom.png` | 80987 | `173bb08a30b3a433ca11652f608325aa42a5850044a82d15886700c0650b038f` |
| `before/scheduled-verifying.png` | 51465 | `242e371580095ecec665411f598d982df5e3d6d9651c33718f4e6ccdf41d8515` |
| `before/scheduled-legacy-scope.png` | 52021 | `0d71f6535c2a15ce5bd76e7cb8dd05032c5e88e6558ef11b0ac56dc4d1802c10` |
| `before/scheduled-legacy-scope-empty.png` | 80088 | `75fef1c5f834940ed6a4fd233fb0f813a60727743e3b29286a44cdd799f2cb9b` |

After（M3 客户端 + 新契约宿主）：

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `after/scheduled-51-pending-top.png` | 53672 | `3ee1672947489c4695c9f84eba07ae245b5d66611f7186fc54915edcb8ee4281` |
| `after/scheduled-51-pending.png` | 75273 | `cfa200ed8dc3f440266315fa69c5932d996144d4440a85688313eb5d90c73f79` |
| `after/scheduled-51-pending-page2.png` | 75213 | `1e21b2d96d9eaef0dfb006308816f56c4935341f70d913552dc68003962794bd` |
| `after/scheduled-cancel-confirm.png` | 79705 | `c073e3475fcc5ee854caca72276312bd874293a37030cfa963ba8241f1e1b60d` |
| `after/scheduled-cancelled.png` | 46772 | `c797062e9d106252af2bea948d4373c2725d3f58bf0dcad0675d9681417cf287` |
| `after/scheduled-mixed-history.png` | 53672 | `3ee1672947489c4695c9f84eba07ae245b5d66611f7186fc54915edcb8ee4281` |
| `after/scheduled-history-delivered.png` | 50554 | `651e50a4b0a96687c8d1987765091345b7f19cab8f55afe3d6344ce3b91dcc5b` |
| `after/scheduled-history-cancelled.png` | 71924 | `47964c25cb4e8661c8b73831ba685529e2ff4c8aea46590c6fb87ae861b707ad` |
| `after/scheduled-verifying.png` | 49103 | `76769cdce819223364ceed88ecf5b8bd7608c2345e182945efcd45c2cb2c54fd` |
| `after/scheduled-verified.png` | 48906 | `3de6b27886652639eccd8515528cf719d98fd9af223d38391514931ac9dd0ebe` |
| `after/scheduled-legacy-scope.png` | 50168 | `7f2be999677a6ea239c7974beea9d37a9ecd5d8e1ac600a861d8635645dd3cc0` |
| `after/scheduled-legacy-scope-empty.png` | 40971 | `b59b9375c715df7604b6e35fa00073f8cd52c8edc04f09ce931795647cff4248` |

说明：`after/scheduled-mixed-history.png` 与 `after/scheduled-51-pending-top.png` 字节相同 —— 场景 B 的待发页首屏与场景 A 的待发页首屏是同一批最早的待发送行（终态已移到历史页），属预期。运行日志 `capture-before.log` / `capture-after.log` 被 `apps/client_flutter/.gitignore` 的 `*.log` 忽略，不入库。

## 已知限制

- 无物理设备/模拟器、无真实宿主：宿主为回环假宿主。**真机与真实宿主未验证（缺设备，待补验）。**
- BEFORE 的行顺序来自旧宿主语义（入库倒序取 50）。真实 `main` 宿主的无 status 视图是「待发按到期升序在前、终态按 rowid 倒序在后」；两种顺序下远期第 51 条待发都被截断，BEFORE 结论不受影响，但行顺序不代表真实宿主。
- 行数据只带 4 个旧键，不含 T3 的逐 ID 投影字段（`nextDueLocal`/`catchUpUntilUtc`/`pendingState`/`lastSkip*`）；这些字段的证据在 `batch1/T3`。
- 两个阶段都直接渲染 `ScheduledMessagesScreen`，未覆盖「聊天头部入口 → 打开定时消息」这条链路（该链路由既有 UI 测试覆盖）。
- 取消 409/400 且按 ID 回读仍为 pending 时，界面措辞是「当前仍为待发送，取消结果待确认：宿主拒绝了本次取消请求。」（该行仍可再次发起取消）；异常回执（回读仍 pending）显示「当前仍为待发送，取消结果待确认；不会自动重试取消，可继续核对。」并提供「重新查询」。两者语义不同，已在独立验收里分别断言。
