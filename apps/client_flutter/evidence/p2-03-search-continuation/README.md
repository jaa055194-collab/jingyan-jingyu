# P2-03 / P2-04 全局搜索「截断提示 + 游标续页」Before/After 证据

## 范围与结论

- **审核问题**（报告 166–188 行）：宿主对可读会话做**有界**扫描/盲索引查找，响应只返回 `{hits}`。旧客户端一次性请求，既不知道宿主在 `limit` 或每请求页数预算处**截断**了，也没有任何办法继续向后检索；长会话里靠后的匹配（例如 seq 4000 之后）可能拿不到，用户把「只扫了一部分」误读成「没有匹配」。
- **宿主侧**（本工单另一个分支提交 `1749c1cd7`，不在本证据范围内）：`GET /api/v1/search?type=message` 接受 `paged=1` / `cursor`，返回 `{hits, hasMore, nextCursor}`；不传 `paged` 时仍只返回 `{hits}`（旧客户端兼容）。
- **客户端侧**（本目录对应提交）：
  - `lib/net/search_api.dart` 解析分页封套（严格校验类型/长度、`hasMore=true` 必须带 `nextCursor`）；对旧宿主兼容——旧宿主忽略 `paged` 只回 `{hits}` 视为完整；旧宿主因不识别 `paged` 返回 400 `invalid_argument` 时**回退一次**不带 `paged` 的旧请求并视为完整。
  - `lib/features/search/search_screen.dart` 在 `hasMore` 时显示诚实提示与「继续搜索」按钮；点击后用上一页 `nextCursor` 取下一页，**追加**到已有结果并按 `messageId` 去重。
- 这些图是**真实 Flutter widget 渲染**（`matchesGoldenFile` 落盘），驱动是真实 `SearchScreen` + 真实 `SearchApi` 解析 + 只读假 `HostConnection`；**不是** mockup，**不是** Android 真机/模拟器截图，也**不**证明真实宿主端到端（宿主侧协议由宿主定向测试证明）。

## 修订

| 角色 | 修订 / 分支 | 工作树 |
|---|---|---|
| Before | 基线 main `64c2bcc116cda9a3aaacdcf2a2165422d69ccde0`（detached） | 临时 `wt-base`（取证后已删除临时驱动测试文件，未改动基线任何受跟踪文件） |
| After | `agent/messages/fix-audit-p2-c26d5883996d`（宿主提交 `1749c1cd7` + 本次客户端提交） | `wt-messages` |

## 固定条件（Before / After 完全相同）

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| 设备像素比 | 1.0（落盘 PNG 即 390 × 844 像素） |
| 主题 | `buildAppTheme(Brightness.light)`（浅色）；`textTheme` 字体族显式钉到已载入的 `Roboto` |
| 字体 | Windows `msyh.ttc` 以 `Ahem` / `Roboto` 载入；`MaterialIcons-Regular.otf`（`$FLUTTER_ROOT/bin/cache/artifacts/material_fonts/`） |
| 页面 | `SearchScreen(search: SearchApi(host).searchMessages, pageSize: 3)`，外层 `MaterialApp(debugShowCheckedModeBanner: false)`，根节点 `RepaintBoundary(key: 'search-evidence')` 即捕获对象 |
| 数据 | 同一份合成数据：长会话 `conv-1` 里 5 条含「鲸落」的消息（seq 4180 / 4192 / 4207 / 4231 / 4250，发送者 `acc-2` / `acc-7` / `acc-9`，`mode` 为 `blind` / `scan`）。**旧宿主形态**（请求无 `paged`，基线客户端发出）只返回前 3 条 `{hits}`；**分页形态**（`paged=1`，修复后客户端发出）第一页返回前 3 条 + `hasMore: true` + 游标，游标页返回后 2 条 + `hasMore: false` |
| 交互与状态 | 输入「鲸落」→ 点「搜索」→ 第一页结果；列表停在顶部、未展开任何摘要、未滚动。After 的补充图在同一状态基础上点了一次「继续搜索」 |
| 捕获方式 | `matchesGoldenFile` + `--update-goldens`（golden 落到本目录）。Before 与 After 用**同一份驱动源码**（同一 fixture、同一假宿主、同一 pump/交互代码），仅 golden 输出路径与 After-only 的断言/续页用例不同 |

## 配对与补充图

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 第一页 3 条、宿主仍有后续 | `before/search-first-page.png` | `after/search-first-page.png` | 同视口/主题/数据/滚动位置。标题、机制说明、查询框、搜索按钮、头部文案「命中 3 条（宿主返回顺序，未排序、未评分；条数受上限约束，不代表全部匹配）」与三条命中卡片完全一致；After 在列表末尾多出提示「宿主尚未检索完全部历史：当前仅显示部分结果，可能还有更多匹配。」与「继续搜索」按钮，Before 没有任何截断提示，用户无法知道宿主只回了 3 条 |
| 点击「继续搜索」后（第二页 2 条） | **无基线对应物**（基线没有续页能力） | `after/search-continued.png` | **After-only 补充图**，不构成配对声明。头部变为「命中 5 条」，`msg-4231`、`msg-4250` 追加在原有三条之后（宿主顺序、未重排），截断提示与按钮消失（第二页 `hasMore: false`） |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/search-first-page.png` | 47182 | `05dd177e09460b37c2f123c163eb506db24ef2fda8174d9f48e84d447cb5f4ce` |
| `after/search-first-page.png` | 55797 | `a2ca9058c13e9c79f5e378fc75b6a47242b64800cdd3549a97897738eaec3229` |
| `after/search-continued.png` | 61104 | `adc8ebfe52900fcebcba19102a551c245e60f6f0a8aa019390cb5a3cc764ec40` |

## 复现

After（从 `apps/client_flutter`，仅 `--update-goldens` 才会落盘；默认 `skip`，不影响常规测试运行）：

```powershell
flutter pub get --offline
flutter test --no-pub --update-goldens `
  --dart-define=SEARCH_CONTINUATION_CAPTURE=true `
  test/search_continuation_evidence_test.dart
```

Before（同一份驱动在基线 `64c2bcc1` 的临时工作树里渲染，产物复制到 `before/`）：

```powershell
$env:GIT_NO_LAZY_FETCH='1'
git -C <工单目录>\repo worktree add --detach ..\wt-base 64c2bcc116cda9a3aaacdcf2a2165422d69ccde0
# 在 wt-base\apps\client_flutter 跑 flutter pub get --offline，
# 放入同一份驱动测试（golden 路径改到 before/，去掉基线不存在的截断控件断言与续页用例）
flutter test --no-pub --update-goldens `
  --dart-define=SEARCH_CONTINUATION_CAPTURE=true `
  test/search_continuation_evidence_test.dart
# 复制 evidence/p2-03-search-continuation/before/search-first-page.png 后删除临时驱动测试文件
```

基线驱动测试**未提交**到基线工作树（取证后已删除）；After 驱动测试随分支提交在 `apps/client_flutter/test/search_continuation_evidence_test.dart`（默认 `skip`）。

## 已知限制

- 假宿主（`HostConnection` 子类）不解析 `limit`、不发 HTTP、不连数据库；真实宿主的分页/游标/预算行为由宿主侧测试证明，不在本图范围内。
- 仅覆盖「截断的第一页」与「续页完成」两个状态；旧宿主 400 回退、旧宿主缺分页字段、空页且 `hasMore`、续页失败（denied / invalid / unavailable / malformed）、锁屏/切号失效、busy 禁点等由 `test/search_api_test.dart` 与 `test/search_screen_test.dart` 的单测覆盖，**没有**对应截图。
- `hasMore` 只表示宿主尚未检索完全部历史，**不保证**还有更多匹配；提示文案已按此措辞，续页也可能返回空页并带新的游标（单测覆盖）。
- 无物理设备/模拟器、无真实宿主与真实 provider、无无障碍验收；字形为 Windows 微软雅黑（`msyh.ttc`），与真机默认字体不同。
