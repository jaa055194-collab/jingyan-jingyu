# context-unbounded 证据 — 私聊上下文轮数改为用户自选（0=不限制）

- 任务：task-2 revision 4
- 分支：`agent/memory-upgrade-6468b9d5acab`（基线 `main a286c53`）
- 日期：2026-12-08，Windows x64，Flutter 3.50.0 / Dart 3.14.0（headless flutter_tester 渲染）

## 改动摘要（与截图对应）

- 固定五轮产品上限（`record.exchanges.reversed.take(5)`）已取消，改为用户在
  “上下文轮数”设置页自选：0=不限制（发送本机保存的全部可用历史），正整数
  N=只发送最近 N 轮；选择持久化在该 AI 的本机加密记录中，重启/重进仍生效。
- 传输/协议安全边界全部保留且未改动传输层 `AndroidPrivateModelApi`：64 轮
  协议硬上限、1MiB 请求体、256KiB content units、单条字节上限；本机保留上限
  48 轮不变。设置 0 或 N>64 时按协议边界收敛并优先保留最新轮次，对话页会
  如实提示实际发送了最近多少轮（不静默截断、不静默声称“全部”）。
- 用户可见文案：所有“最近最多 5 轮”字样移除；欢迎/模型设置披露改为按
  “上下文轮数”设置描述；新增“上下文轮数”设置页，如实说明协议硬上限
  64 轮与本机保留 48 轮的关系。

## 截图帧（headless 真实 `AndroidPrivateAiScreen` 渲染，390x844、DPR1、浅色）

| 文件 | 来源 | 说明 |
| --- | --- | --- |
| main-before-390x844-light.png | 基线 `main a286c53` 独立检出 | 旧固定五轮口径可见：“……最近最多 5 轮本机私聊直接发往……” |
| main-after-390x844-light.png | 本分支工作树 | 新口径可见：“……以及按”上下文轮数“设置选取的本机私聊历史直接发往……” |

空态页渲染的隐私披露正是本票修改的用户可见文案，因此 before/after 直接
展示文案变化。捕获驱动 `capture_test.dart` 使用真实页面组件 + 合成内存
端口（fake 数据；不触达宿主、模型服务、密钥或真实设备），与既有
work-modes / memory-layers 证据驱动同一字体装载方式（msyh.ttc +
MaterialIcons）。

## 复现命令

After（本分支工作树，`apps/client_flutter`）：

```
flutter test --no-pub --update-goldens --dart-define=CONTEXT_AFTER=true evidence/context-unbounded/capture_test.dart
```

Before（基线 `main a286c53` 独立检出，同一驱动文件）：

```
flutter test --no-pub --update-goldens evidence/context-unbounded/capture_test.dart
```

两次运行均 `All tests passed!`、退出码 0；driver 与 after 帧字节在两次 after
运行间一致（见下方哈希）。

## SHA-256 清单

```
D23BCEC06F962B77E82037AD05695CD6C333EAE36C86714D93C72CA5602712DC   capture_test.dart (4724 B)
B882971512753A7FBC53A37289396A4A31D5FC121DAEDBEB4DA124841AD6A306   main-before-390x844-light.png (40567 B)
799860D81C3BACA44313595B0A1EAA8978834CB873CF0E88C9BA1B1E5C59BFFA   main-after-390x844-light.png (42780 B)
```

## 已知限制（如实记录）

1. 仅 headless flutter_tester 渲染（组件级真实渲染），非真机/模拟器验收。
2. **未包含对话框帧**：探针测试证实，本字体装载方式下 AlertDialog/
   DialogRoute 内的中文段落被渲染为 notdef 方框，而相同样式在主界面渲染
   正常（msyh.ttc 与 simhei.ttf 均复现）。为不提供误导性证据，设置页/
   欢迎弹窗帧未收录。相应对话框文案与行为改由
   `test/android_private_ai_screen_test.dart` 的 widget 断言覆盖（全部通过）：
   菜单入口 `上下文轮数`、`0 表示不限制`、`协议硬上限 64 轮`、保存 2/0、
   非法输入拒绝、保存失败提示、协议截断提示展示等。
3. 截图为空态（合成端口无历史消息）；空态披露文案即本票修改的披露文案。
