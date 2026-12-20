# R3/M4 六域搜索 Before/After 证据

本目录是 Flutter 侧 M4-1（搜索矩阵、筛选、续查与定位入口）的真实 widget 渲染证据。
它们不是真机截图，也不是连接真实宿主的截图。

## 固定条件

- 基线（Before）：`main@d52950d9f884f80985c04470868ae15125e2c508`，worktree `wt-base`。
- After 代码：`67ac8e343cb5278d9b5c0ca7534810e0db21006e`（其父提交为宿主侧 `d3e6552999f40652f0e567d7c79e9fabf5b9385c`）。本目录图片即从该提交的工作树重新渲染；其后仅追加搜索路由关闭/会话导航修正，不改变这些已渲染状态，最终 head 由交付报告给出。
- Flutter 3.50.0 / Dart 3.14.0，Windows headless `flutter_tester`，DPR 1。
- 字体：`C:/Windows/Fonts/msyh.ttc`；图标字体为 Flutter SDK 的 `materialicons-regular.otf`（兼容旧大小写文件名）。
- 页面为生产 `SearchScreen`，请求经生产 `SearchApi`；宿主是只读合成 `HostConnection`，只回答 `GET /api/v1/search`。
- 共享夹具：查询「鲸落」、`pageSize=3`、`conv-1` 中 seq 4180/4192/4207 三条首片命中，`hasMore=true` 与稳定游标；续页为 seq 4231/4250。
- Before/After 共享驱动 `test/search_m4_evidence_test.dart` 在两个 worktree 中字节相同；基线 worktree 的临时副本在取证后已删除。
- 主题与视口固定为 390×844 light、1280×960 dark；After-only 两张为 1280×960 light。

## 配对

| 场景 | Before | After | 说明 |
|---|---|---|---|
| (a) 查询并搜索首片、无筛选，390×844 light | `before/search-first-page-390x844-light.png` | `after/search-first-page-390x844-light.png` | 同一夹具；After 增加「全部/六域」标签、筛选入口与定位动作。移动视口下续查控件位于首屏以下。 |
| (b) 消息命中、截断与继续，1280×960 dark | `before/search-first-page-1280x960-dark.png` | `after/search-first-page-1280x960-dark.png` | Before 无域标签/筛选；After 同时显示六域、筛选入口、截断说明与「继续搜索」。 |
| (c) 已应用筛选，1280×960 light | 无对应基线（After-only） | `after/search-filter-applied-link-1280x960-light.png` | 链接域；会话 `conv-1`、发送者 `acc-2` 已实际进入请求，筛选面板保持展开。 |
| 六域分组摘要，1280×960 light | 无对应基线（After-only） | `after/search-all-summary-1280x960-light.png` | 「全部」并发查询六域首个小页，并显示各域命中/截断与进入该域继续查找。 |

## 文件与 SHA-256

| 文件 | SHA-256 | 字节 |
|---|---|---:|
| `before/search-first-page-390x844-light.png` | `a2ca9058c13e9c79f5e378fc75b6a47242b64800cdd3549a97897738eaec3229` | 55,797 |
| `before/search-first-page-1280x960-dark.png` | `f5333e378f8f51d836ca2657f48b0bf9295e2feeb1c80137de824b975729b12f` | 63,889 |
| `after/search-first-page-390x844-light.png` | `6ab2de8229df1f0a98ac3c3973d2eaa288f12e7fa21f0134ec22f06bd2de6ad0` | 69,211 |
| `after/search-first-page-1280x960-dark.png` | `6f4c4fd75d168865fc976c06417e7f774c6423fa6b5de05e0b00c153b5857766` | 92,914 |
| `after/search-filter-applied-link-1280x960-light.png` | `c26e3e5d48e603ebba2f5eac757d5af38d03e3eee3f6914299f9296911079809` | 78,687 |
| `after/search-all-summary-1280x960-light.png` | `adf74b73b832ed83d4bd4d4f58e232c00bb6e2ac375f3a195b1a1f4e43d84ab5` | 76,399 |

PNG 合计 436,897 字节。

## 复现

在 `apps/client_flutter` 下执行。默认 `flutter test` 不会运行取证用例；必须显式提供 dart-define。

Before（`wt-base`）：先把本提交的 `test/search_m4_evidence_test.dart` 原样复制到基线 worktree 的同名位置，再执行：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=SEARCH_M4_CAPTURE=true `
  test/search_m4_evidence_test.dart
```

After 共享配对（`wt-p1`）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=SEARCH_M4_CAPTURE=true `
  --dart-define=SEARCH_M4_AFTER=true `
  test/search_m4_evidence_test.dart
```

After-only：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=SEARCH_M4_CAPTURE=true `
  test/search_m4_after_evidence_test.dart
```

本稀疏 worktree 缺少 `packages/jingyu_street3d_web/web/assets/interior/` 两个目录，Flutter 会向 stderr 输出该提示并以非零进程码结束；取证命令的测试输出为 `All tests passed!`。该工具提示不是测试失败，图片由成功的 golden 渲染写入。

## 限制

- 这是 headless widget golden，不是真机、不是真实宿主；合成宿主只验证客户端协议解析与界面状态。
- 证据不证明真实网络延迟、真实权限撤回、跨设备定位或宿主性能；这些由宿主测试与 PR2 定位回归覆盖。
- 390×844 的 After 首屏因新增域标签与筛选入口，截断提示/继续按钮位于首屏以下；1280×960 配对完整显示该状态。
- After-only 图片没有 Before 对应物，不能作为同场景前后对比，只证明新增状态可渲染且请求筛选值已越过 wire。
