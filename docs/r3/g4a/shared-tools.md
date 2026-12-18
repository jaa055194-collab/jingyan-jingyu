# R3/G4a（1/2）：共享工具定义（17+1 逐名）

- 契约：`packages/jingyu_core/lib/src/r3_agent_tools.dart`，由 `package:jingyu_core/jingyu_core.dart` 导出。
- 清单：`jingyuAgentToolDefinitions` 恰 18 项 = 17 个既有应用工具 + `create_document`（D2 注册执行）。
- 每项字段：`name`、`description`、`tier`（保持现网 `ApprovalTier` 分类）、`capability`、`requiresApproval`、`idempotent`、`inputSchema`。写工具强制要求审批与幂等；只读工具不要求。
- 版本化 manifest：`jingyuAgentToolManifest()`，`version=1`，严格 `toJson`/`fromJson`（未知字段、重复名、空清单、不支持的 version、写工具缺少审批/幂等均拒绝）。规范 JSON 摘要固定为 `26ec46c258e1bea60d293c39b0f0e45d36cb7f31aa04044289152717246b753f`。
- 参数校验：`validateJingyuToolArguments` 校验类型、必填、未知字段、枚举、最小/最大值；参数摘要 `jingyuToolArgumentsDigest` 为规范 JSON 的 SHA-256，供后续审批/回执绑定。
- 宿主 17 个工具名常量改由 core 单一导出（`apps/host/lib/src/agent/agent_app_tools.dart` 重导出并隐藏 `flutter_agent_harness` 同名内置 `readFileTool`）；宿主工具描述/schema/tier/capability 由 `agent_tools_test`、`agent_read_tools_test`、`agent_write_tools_test` 与共享定义逐项比对钉住。

验证：`packages/jingyu_core` 全量 `dart analyze --fatal-infos` 无问题、`dart test` 通过（其中 `test/r3_agent_tools_test.dart` 7 项）；`apps/host` 聚焦测试 `agent_tools_test`/`agent_read_tools_test`/`agent_write_tools_test`/`agent_write_policy_test` 101/101 通过。
