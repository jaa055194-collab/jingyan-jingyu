# Live2D / VRM 模型与第三方许可复核（W-10）

> 状态：技术检查已完成；**书面合规审批仍待项目所有者/法务确认**。本文件不声称已获得 Live2D 官方认证，也不替代律师意见。
> 对应 Runbook：`W-10 Cubism、模型资源与第三方许可复核`。

## 1. 结论摘要

| 检查项 | 结果 | 证据 |
| --- | --- | --- |
| 仓库是否包含 Live2D 模型文件（`.moc3`） | 否 | 全仓文件名检索 0 命中 |
| 仓库是否包含官方 Live2D Cubism Core（`live2dcubismcore*`） | 否 | 全仓文件名检索 0 命中 |
| 是否使用官方 Core | 否；使用 PurismCore v1.1.0 兼容运行时 | `THIRD_PARTY_NOTICES.md`「PurismCore Web 运行时」；`packages/jingyu_live2d_web/tool/fetch_purismcore.ps1` |
| PurismCore 许可文本是否随运行时进入 APK | 是（构建时下载后复制 `LICENSE` 到 `web/runtime/purismcore/`，随安装包分发） | `fetch_purismcore.ps1`；`THIRD_PARTY_NOTICES.md` L89-94 |
| 内置 three.js / three-vrm 许可全文 | 已补充到 `packages/jingyu_live2d_web/web/vrm/vendor/LICENSE-three.txt` 与 `LICENSE-three-vrm.txt`，并由 `SyncLive2DViewerAssets` 复制进 APK | MIT 全文，版本 r180 / v3.4.3 |
| Release APK 禁止内容扫描 | 已接入 `tool/check_release_apk_licenses.py`，在 `android-release.yml` 产物上传前执行 | 禁止 `.moc3`、`live2dcubismcore*`；要求 llama/qwen 与 three/three-vrm 许可的真实 APK 路径 |
| 用户导入模型的来源/许可确认 | 已实现：保存到本机前必须勾选“我拥有该模型的使用许可，并同意仅在本人设备本机使用” | `live2d_import_panel.dart` 的 `Live2DModelUsageDialog` |
| 用户模型是否同步/上传 | 否：模型文件只进本机 no-backup 存储，不进入宿主附件、备份、导出或日志 | `live2d_local_import.dart`、`live2d_import_panel.dart`；既有 D5b 证据 |

## 2. 技术检查明细

1. **仓库边界**：对当前 `main` 树做文件名检索，未发现 `.moc3`、`.model3.json` 模型资源或 `live2dcubismcore*`。仓库只包含解析/渲染代码、公开格式说明的实现以及用户本机导入路径。
2. **PurismCore**：`packages/jingyu_live2d_web/tool/fetch_purismcore.ps1` 按固定版本 `v1.1.0` 与 SHA-256 下载，复制 `purismcore.js` 与 `LICENSE` 到 git 忽略的 `web/runtime/purismcore/`；Android 构建把两者打进安装包。仓库不内嵌官方 Cubism Core。
3. **VRM 兜底**：`packages/jingyu_live2d_web/web/vrm/vendor/` 内置 three.js r180（MIT，Copyright © 2010-2025 three.js authors）与 @pixiv/three-vrm v3.4.3（MIT，Copyright (c) 2019-2025 pixiv Inc.）；上游 MIT 全文放在同目录 `LICENSE-three.txt` / `LICENSE-three-vrm.txt`，`SyncLive2DViewerAssets` 将二者随对应 JS 复制到 APK 的 `assets/live2d/viewer/vrm/vendor/`，并在 `THIRD_PARTY_NOTICES.md` 注明位置。默认 `default.glb` 为仓库自造 CC0 合成资产。
4. **Release APK 扫描**：`tool/check_release_apk_licenses.py` 对每个 APK 检查：
   - 禁止条目：名称包含 `.moc3` 或 `live2dcubismcore`（官方 Core）→ 失败；
   - 必需条目：`assets/licenses/llama_runtime.txt`、`assets/licenses/qwen2.5.txt`，以及 `assets/live2d/viewer/vrm/vendor/LICENSE-three.txt`、`LICENSE-three-vrm.txt` → 缺失失败；前两项在实际 Flutter APK 中等价位于 `assets/flutter_assets/` 前缀下，只归一化这一固定前缀，不接受其它目录的同名后缀；
   - 报告已出现的项目 LICENSE / three.js / three-vrm / PurismCore 许可路径（JSON 报告；PurismCore 使用实际路径 `assets/live2d/viewer/runtime/purismcore/LICENSE`）。
   `android-release.yml` 在签名/ABI 校验之后、artifact 上传之前运行该脚本；任一失败即阻断发布。
5. **用户导入流程**：本地 ZIP 先在本机隔离目录预览；点“保留此模型”前弹出 `Live2DModelUsageDialog`，必须明确勾选许可与本机使用确认，否则不写入本机模型存储。模型字节不进入宿主或共享备份。

## 3. 待所有者/法务确认的书面结论

请在发布前逐项确认并在下表签字（技术检查不代表法律结论）：

| 待确认问题 | 结论 | 确认人 | 日期 |
| --- | --- | --- | --- |
| 确认本项目不使用 Live2D 官方 Cubism Core，改用 PurismCore 的事实与风险边界 | 待确认 | 待定 | 待定 |
| PurismCore MIT 许可范围与再分发条件 | 待确认 | 待定 | 待定 |
| `.moc3` 格式/相关专利的保留风险（仅作为用户本机导入格式） | 待确认 | 待定 | 待定 |
| 用户导入素材的许可责任与“仅本机使用”提示是否充分 | 待确认 | 待定 | 待定 |
| 当前分发形态是否构成商业分发、是否需要额外授权 | 待确认 | 待定 | 待定 |

## 4. 未完成 / 环境限制

- 合成 APK 契约测试已覆盖 Flutter 固定前缀、viewer 必需许可、缺失许可、无关同名后缀、PurismCore 报告路径和禁止模型；本机另已构建 debug APK 并通过同一名称/禁入门禁。未使用生产 keystore，也未实际构建签名 release APK。签名 release 扫描在首次 tag/手动 release 时执行。首次发布请人工核对构建日志中的 `Check APK model and licence boundary` 步骤与 artifact 中的 `apk-licenses.json`。
- 合规审批需所有者/法务完成；在确认前不得对外宣称已完成商业合规或“Live2D 官方认证”。
- 用户导入资产的来源/作者/许可证目前以确认对话框记录用户承诺，未做逐模型元数据持久化；若产品需要审计列表，需另立工单扩展本机存储字段。
