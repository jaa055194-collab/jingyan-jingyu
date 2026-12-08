# Kurolace 语义检索开关：Before / After

- 基线：`main` `917f060b3bd815e9736a0a7ef4518603cb82fe36`（记忆三层已合并后的自动记忆设置，页面中没有 Kurolace 开关）。
- 候选：本票分支 `agent/kurolace-toggle-052e40df8a36`。
- 场景：AI 设置中的自动记忆面板，已连接宿主，自动记忆已开启并显示两条普通合成记忆和一条 T2 合成记忆；页面滚动到底部；Kurolace 语义检索保持默认关闭。
- 视口：390×844，DPR 1，浅色主题。
- 复跑：

```powershell
cd apps/client_flutter
flutter test --update-goldens --dart-define=KURO_CAPTURE=true --dart-define=KURO_BASELINE=true test/kurolace_toggle_evidence_test.dart
flutter test --update-goldens --dart-define=KURO_CAPTURE=true test/kurolace_toggle_evidence_test.dart
```

| Before（基线） | After（本票） |
| --- | --- |
| ![before](kurolace-toggle-before.png) | ![after](kurolace-toggle-after.png) |

After 在同一滚动底部新增默认关闭的“开启 Kurolace 语义检索”开关；文案明确只重排已获授权的生效 T0/T1 记忆，不新增采集、不读取群聊/第三人内容、不下载模型，模型出错时回退按时间倒序。截图使用真实 Flutter widget 的 golden 渲染，不是设计稿；两份图使用同一测试、同一视口、同一主题和同一“滚动到底部”场景。未包含真机截图。
