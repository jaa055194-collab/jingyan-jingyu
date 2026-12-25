# R3/G7 PR1 证据：无账号 localOnly 独立入口 + 缺模型提示（Before / After）

本目录是 **R3/G7 PR1** 的 UI Before/After 证据：OnboardingScreen 新增「本机 Agent（离线，无需登录）」入口，点击进入独立全屏 `OfficialLocalAgentScreen`（开关 / 打开 / 返回 / 关闭 + 缺模型提示与「配置模型」动作）。

## 修订标识

- **Before（基线）**：`main@8227f63d`（`Merge pull request #496`，E2 合入后 main HEAD）。基线工作树为独立 `git worktree add --detach <dir> 8227f63d`（本单目录 `baseline-g7-wt/repo`），未做任何产品代码改动，仅把基线捕获测试复制进去。
- **After（变更）**：分支 `agent/r3-g7/continue-r3-9fbd3809b5ad` 在 PR #499 基础上叠加本 UI（当前工作树；Lead 最终提交）。Before/After 使用**同一捕获脚本形状、同一 viewport、同一主题、同一未登录模型状态**。

## 固定条件

- 机器：Windows x64，headless `flutter_tester`（`flutter test`），**不是真机/模拟器截图**；Dart 3.14.0 / Flutter 3.50.0。
- 字体：`C:/Windows/Fonts/msyh.ttc`（同时注册为 `Ahem`、`Roboto`）；图标字体为 Flutter SDK `bin/cache/artifacts/material_fonts/materialicons-regular.otf`。
- 视口：`390 × 844 light`、`1280 × 960 dark`，`devicePixelRatio = 1`，`RepaintBoundary.toImage(pixelRatio: 2)` 直接落盘（真实 Flutter widget 渲染，不是 mockup，不是手工图）。
- 模型状态：`connectedAccountId = null`（未登录、无宿主配置）；After 模型 `officialLocalOnly = true`、合成 owner `local_testdevice`；官方运行时由 `FakeOfficialRuntime` 提供（无平台通道、无网络、无真实宿主）。
- Before 脚本在基线工作树**原样运行**，只使用基线已存在的 API（`OnboardingScreen` / `TestShellModel`），没有任何新 API 引用。

## 配对

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 引导页顶部（未登录、无宿主）390×844 light | `before/onboarding-390x844-light.png` | `after/onboarding-390x844-light.png` | 首屏相同；新入口在连接表单下方（390×844 首屏以下） |
| 引导页顶部（未登录、无宿主）1280×960 dark | `before/onboarding-1280x960-dark.png` | `after/onboarding-1280x960-dark.png` | After 在「连接宿主」下方新增 `onboarding-local-agent-entry`：本机 Agent（离线，无需登录） |
| 引导页底部（固定下拉 1200 px）390×844 light | `before/onboarding-bottom-390x844-light.png` | `after/onboarding-bottom-390x844-light.png` | **差异可见处**：Before 以「连接宿主」结束；After 追加本机 Agent 入口与离线说明 |
| 引导页底部（固定下拉 1200 px）1280×960 dark | `before/onboarding-bottom-1280x960-dark.png` | `after/onboarding-bottom-1280x960-dark.png` | 同上（宽屏下入口首屏已可见） |
| 独立本机 Agent 页（After-only，无基线对应物） | — | `after/local-agent-screen-390x844-light.png` | 开关、状态、离线说明、首次建档卡「尚未创建本机 AI」+「创建本机 AI（本机小鲸）」、缺模型提示卡与「配置模型」动作（`OfficialModelConfigStatus`） |
| 独立本机 Agent 页（After-only，无基线对应物） | — | `after/local-agent-screen-1280x960-dark.png` | 同上 |

## 复现

```powershell
# Before（在 baseline-g7-wt/repo/apps/client_flutter 下）
flutter test --no-pub test/official_local_agent_baseline_capture_test.dart `
  --dart-define=CAPTURE_MODE=before `
  --dart-define=CAPTURE_DIR=REPO/apps/client_flutter/evidence/r3/batch2/G7 `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=FLUTTER_SDK/bin/cache/artifacts/material_fonts/materialicons-regular.otf

# After（在本分支 apps/client_flutter 下）
flutter test --no-pub test/official_local_agent_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=REPO/apps/client_flutter/evidence/r3/batch2/G7 `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=FLUTTER_SDK/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

捕获测试在缺 dart-define 时自动跳过（普通 `flutter test` 不产图）；`CAPTURE_DIR` 填绝对路径。

## 结果记录

- Before：`2 / 2` 通过（baseline 工作树，`00:42 +2: All tests passed!`），PNG 已落盘 `before/`（4 张：顶部 + 底部 × 两个 viewport/theme）。
- After：`2 / 2` 通过（本分支工作树，`01:40 +2: All tests passed!`），PNG 已落盘 `after/`（6 张：顶部 + 底部 + 独立页 × 两个 viewport/theme）。首次建档卡补齐后已重拍受影响的独立页（Before 基线不变）。
- 实际落盘文件（字节）：
  - `before/onboarding-390x844-light.png` 109,331；`before/onboarding-bottom-390x844-light.png` 105,000；`before/onboarding-1280x960-dark.png` 141,613；`before/onboarding-bottom-1280x960-dark.png` 141,613
  - `after/onboarding-390x844-light.png` 109,331；`after/onboarding-bottom-390x844-light.png` 102,038；`after/onboarding-1280x960-dark.png` 142,944；`after/onboarding-bottom-1280x960-dark.png` 152,255；`after/local-agent-screen-390x844-light.png` 102,949；`after/local-agent-screen-1280x960-dark.png` 123,800
- 说明：390×844 首屏与基线逐字节相同（新入口在连接表单下方）；差异在 `*-bottom-*` 配对与 1280×960 首屏中可见（已人工核对 After 底部图含「本机 Agent（离线，无需登录）」入口与说明）。独立页 After 图已人工核对含「尚未创建本机 AI」+「创建本机 AI（本机小鲸）」与缺模型提示卡（文案：尚未创建本机 AI，也未配置模型）。
- 相关自动化（本分支工作树）：`test/official_local_agent_entry_test.dart` 9 项（含首次建档→绑定可解析、档案刷新/多档案、生产 controller 工厂注入 settingsPolicy+identityGate）与 `test/official_runtime_mode_wiring_test.dart` 11 项合计 **20 passed**；受影响 8 套件（official_web_entry / official_local_provider / official_session_wiring / official_session_coordinator / official_turn_writeback_coordinator / official_agent_material_sync / official_resume_enable / runtime_onboarding_room）此前 135 passed，本轮改动仅限新增 host/screen 与其测试，未重跑。生产接线（`OfficialAgentHost.create`）在 `create()` 内注入 `OfficialSettingsPolicy.standard` 与 `OfficialIdentityGate`；`injected` 与旧测试行为不变。

## 限制（如实记录）

- 截图为 headless widget 渲染，不是真机/模拟器；`FakeOfficialRuntime` 只验证客户端协议与页面状态，**不证明真实私有 DSH 运行时、真实本机模型或真机端到端**。
- 独立页与「配置模型」动作默认进入 `AndroidLocalModelScreen`（本机 llama.cpp 模型中心）；证据采集通过注入回调验证动作被调用，未在截图中演示真实模型下载（真机/真实模型未验证）。
- 首次建档卡由真实 `OfficialLocalAgentService` + in-memory `LocalAgentMaterialPersistence` 驱动；截图只呈现「尚未创建本机 AI」状态，创建后的「本机 AI：本机小鲸」状态由 `official_local_agent_entry_test.dart` 断言覆盖，未另拍 After 图。
- After-only 的两张独立页没有 Before 对应物，不构成同场景前后对比，仅证明新增页面与提示卡可真实渲染。
- 基线工作树由 `git worktree add --detach` 提供，未提交、未修改基线受跟踪文件。
