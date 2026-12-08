# 记忆三层 UI 证据（Before / After）

本目录存放主人端「自动记忆」区块在 390×844、浅色主题下的真实渲染截图。
渲染由 `apps/client_flutter/test/owner_auto_memory_evidence_test.dart` 使用
RepaintBoundary + `matchesGoldenFile` 生成，数据为合成夹具（无真实用户数据、
无真实宿主、无外部模型）。

## 场景

- 采集授权已开启（合成 target）。
- 普通记忆列表：1 条 T0 active（“记住我喜欢桂花”）、1 条 T1 pending（“我最近睡得很晚”）。
- Before 基线：main `a286c53` 的 `owner_auto_memory_section.dart` / `owner_auto_memory_api.dart`（尚无确认/拒绝、T2 管理、三层统计）。
- After：本切片实现后的同一场景；另加一张带 1 条 T2 私密条目的截图。

## 文件

| 文件 | 说明 |
| --- | --- |
| `before-390x844-light.png` | 基线 main a286c53，同场景同视口 |
| `after-390x844-light.png` | 本切片，同场景同视口 |
| `after-private-390x844-light.png` | 本切片，T2 私密区块有 1 条条目 |

## 复现命令（apps/client_flutter 下）

```powershell
# Before（需临时使用 main a286c53 的两个客户端文件，见 evidence 提交说明）
flutter test --update-goldens --dart-define=MEMORY_LAYERS_BEFORE=true test/owner_auto_memory_evidence_test.dart

# After
flutter test --update-goldens --dart-define=MEMORY_LAYERS_AFTER=true test/owner_auto_memory_evidence_test.dart
```

普通测试运行默认跳过这两个用例（`bool.fromEnvironment` 未开启），不会把 goldens 当作常规断言。

## 采集记录（2026-12-08，本工作区）

- 基线：main `a286c53`；Before 采集时临时恢复的基线 blob：
  - `apps/client_flutter/lib/net/owner_auto_memory_api.dart` = `5cc0d95b682450def1e84281b0830e068c3013cc`
  - `apps/client_flutter/lib/features/ai_config/owner_auto_memory_section.dart` = `463a3a456e7c05e383bd53eb7bd92a76c8340f8f`
  - 采集后按保存的修改版 blob（`522c6da5…` / `6dfd9a8e…`）恢复，`git hash-object` 核对一致。
- 视口 390×844、devicePixelRatio 1、`buildAppTheme(Brightness.light)`；字体用 Windows `msyh.ttc` 注入 Ahem/Roboto，Material 图标字体注入。
- After 截图由最终版本源码重新生成（`dart format` 后的 blob：`owner_auto_memory_api.dart` = `f3b08df3d23585d9de53694bef1791f6c217fc3a`，`owner_auto_memory_section.dart` = `296bef5c3496af38909fa913c5ea083e66e17bd2`），并用不带 `--update-goldens` 的同一命令复跑比对通过。
- 截图均为 Flutter RepaintBoundary 实际渲染（非手工绘制、非真机截图），数据为合成夹具。
