# 阶段八真实 Android 模拟器 Before / After

## 场景与身份

- 总基线：`main a792350f14f462d41cbcba4dc10ee6a0caba5f1c`。
- Before 是本轮修复过程中的中间候选 `cb34438a15a2496018d6cf8df006c986df29f2975a47a855724bc6afad4b868d`：宿主和 `HostConnection` 已有 `nextAfterSeq`，但 `ClientShellController` 仍把过滤后的序号空洞判为 gap 并递归同步。它不是 main APK，不能冒充 main 基线。
- After 是最终候选 `d90f5cdd0a6c929b9e73b2095794a8fb9b7e3634bd1ef69dbc8448d82e3cdf41`：游标经 `ClientRuntime` 传到 `ClientShellController` / `SyncCursor`。
- 环境：`Flutter_API_36`，Android 16 / API 36，1080×2400、浅色主题。全部是模拟器截图，不是物理真机。
- 同一份真实宿主数据：闪照 seq=1 已打开并焚毁，普通文本 seq=2 为“阶段八复验：焚毁后的普通后续消息”；宿主响应只含 seq=2、`hasMore=false`、`nextAfterSeq=2`。

## 对照

| 场景 | Before | After |
| --- | --- | --- |
| 焚毁闪照后的群会话 | 离线且不能合入普通后续文本；[截图](before-flash-gap-offline.png) | 在线并显示普通后续文本；[截图](after-flash-gap-online.png) |
| 群工具 | — | 修复后六入口仍可打开；[截图](after-group-tools.png) |

## PNG SHA-256

| 文件 | SHA-256 |
| --- | --- |
| before-flash-gap-offline.png | `BC5BD7604A6D5AE66CFBD773CAE7127E22C02BE341C30A3EF54C5EBF8B4BE222` |
| after-flash-gap-online.png | `F945A592919BCF39D2C533C110A295E8FCEBDAB6BB9F6E60F6EC3707C0960BEA` |
| after-group-tools.png | `1507EA5411B9E4F0763336CAE44D92B2EDC70F15C6C32AE04984E89E68CA7E12` |

原始设备日志、请求计数和脚本保存在工单 `real-chain-audit/fixed-verification-final/`，不提交口令、token 或数据库。
