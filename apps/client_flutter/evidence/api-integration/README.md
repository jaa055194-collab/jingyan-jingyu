# api-integration · Flutter 客户端「接入 AI 入口」前后对照截图

所有者症状：「部分功能找不到 AI 接入」——功能页在模型/预算未配置时只给文字、不给动作，
且预算编辑深埋在 AI 运行配置里。本目录用固定 fixture 的 golden 截图记录本次客户端修复
（日记页动作 + 模型接入页预算编辑入口）的前后差异。

## 场景

| 场景 | before（基线） | after（本分支） | 产物 |
|---|---|---|---|
| 日记页：宿主 `modelUnavailable`（B0 日记模型/预算未配置），点「让她写今天的日记」 | `diary-notice` 只有诚实文案，无动作 | 同一句文案 + 「去配置模型与预算」（`diary-open-model-access`） | `{phase}-diary-notice-412x915-light.png` |
| 模型接入页：概览「预算与用量」卡，预算未配置 | 「预算未配置：模型调用会被宿主硬停。」纯文字死路 | 同一句文案 + 「配置预算」（`budget-edit-profile-demo`），打开预算编辑器 | `{phase}-model-budget-412x915-light.png` |

- 视口 **412×915 @ DPR1**，**light** 主题（`buildAppTheme(Brightness.light)`）。
- 字体：加载 `%WINDIR%/Fonts/msyh.ttc`（映射到 Ahem/Roboto 族）与
  `$FLUTTER_ROOT/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf`，与
  `evidence/media-connect/capture_test.dart` 完全一致。
- **纯合成数据、零网络**：`HostConnection` fixture 直接返回空日记列表（`{'items': []}`），
  生成请求直接抛 `HostRequestException(Failure(FailureCode.modelUnavailable, 'B0 模型不可用'))`；
  `ModelAccessPort` fixture 是只读合成 Provider/绑定/`ModelUsageOverview`
  （`budgetStatus: unconfigured`）。after 场景的 `onOpenModelAccess: () {}` 与
  `budgetWriter` stub 都只让按钮出现，从不触发写入。
- 两个文件分开，因为构造参数跨版本不同：`before_capture_test.dart` 只引用基线 API
  （无 `onOpenModelAccess` / `budgetWriter` 参数），可直接在基线 worktree 编译运行。

## 版本

- **before**：`5862d61`（main 基线，`Merge pull request #299 from jaa055194-collab/agent/media-connect-26b2fd22cac5`）。
- **after**：分支 `agent/api-integration-4566f254159a` 的 head；最终 SHA 由 lead 在提交后填写。

## 采集命令（从 `apps/client_flutter` 目录运行）

after（本分支，直接运行）：

```sh
flutter test evidence/api-integration/after_capture_test.dart \
  --update-goldens \
  --dart-define=API_INTEGRATION_CAPTURE=true \
  --dart-define=API_INTEGRATION_PHASE=after
```

before（在检出 `5862d61` 的基线 worktree 中，先复制 `before_capture_test.dart` 到同一路径）：

```sh
flutter test evidence/api-integration/before_capture_test.dart \
  --update-goldens \
  --dart-define=API_INTEGRATION_CAPTURE=true \
  --dart-define=API_INTEGRATION_PHASE=before
```

未带 `--dart-define` 时测试按 flag 跳过，不会误跑。PNG 输出在
`evidence/api-integration/` 下（`before-*` / `after-*` 各两张）。
