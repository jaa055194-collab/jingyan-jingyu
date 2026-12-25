# R3/V1 批次 3 场景验收（阶段验收）

- **基线**：`main@f0110bdc588047baa69a165fa387309ae029922d`（#502 G7 PR2「执行权租约与原子交接」合入后）。
- **验证代码提交**：`3ef21dec1324d4c79fffb08c6debe726ac2e0986`（V1 验证提交；产品行为与基线一致，新增 V1 验收测试、证据、P2-13 纯 Kotlin 编码器抽取及单测）。本文件随后的 docs-only 提交为该提交的验收说明；PR 描述记录最终 PR head。
- **开工批准**：GPT大人 2026-12-26 01:22 确认，在 `main@f0110bdc` 以单 PR 推进 R3 批次 3 阶段验收——七组场景矩阵 + 旧审核 P2-13 语音格式回归 + 自动化回归与验收证据；矩阵每行记录提交 SHA、构建与设备、原始结果、失败后的持久状态；真机/双机/真实模型/私有 DSH/厂商通道缺环境项显式标「未验证」；任何跨用户错误可见均为发布阻断。
- **证据目录**：[`apps/client_flutter/evidence/r3/batch3/V1/`](../../apps/client_flutter/evidence/r3/batch3/V1/README.md)（每行「原始证据」均相对此目录）。
- **阶段结论**：**V1 阶段通过（真机/双机/真实模型/私有 DSH/厂商通道项未验证；已执行自动化 0 失败；无已知跨用户错误可见）**。这不是最终产品发布放行；最终放行按 V2 实测证据裁决。

> 放行规则（GPT大人定稿四条）：① 有执行条件的宿主/客户端/JVM/集成自动化全部通过，记录执行/失败/跳过数，零用例不计通过；② 缺环境项逐行标「未验证」并写原因/环境/补验步骤，允许 V1 明确列缺口后收口交 V2；③ 已执行失败保留「失败」并挂回责任单元，修复后复验；④ 任何跨用户错误可见、撤权后仍可访问、已删除数据复活、重复投递或扣费、双端重复执行外部动作均为发布阻断。

## 1. 执行汇总

| 范围 | 通过 | 跳过 | 失败 | 日志 |
|---|---:|---:|---:|---|
| 宿主（A–H，含新增 A-04、F-03） | **1438** | 3 | 0 | `A-dual-client/host-host1-A.log`、`host-v1-A04.log`、`B-scheduling/host-host1-B.log`、`host-retry-B2.log`、`C-3d/host-host1-C.log`、`D-server-off/host-host1-D.log`、`E-airplane/host-host2-E.log`、`F-persona-history/host-host2-F.log`、`host-v1-F03.log`、`G-migration/host-host2-G.log`、`H-p2-13/host-host2-H.log` |
| 客户端（A–H） | **1949** | 5 | 0 | `A-dual-client/client-*`、`B-scheduling/client-*`、`C-3d/client-client1-C.log`、`D-server-off/client-*`、`E-airplane/client-*`、`F-persona-history/client-client2-F.log`、`G-migration/client-client2-G.log`、`H-p2-13/client-client2-H.log` |
| Kotlin JVM `:app:testDebugUnitTest` 全量（含 8 个新 P2-13 用例） | **256** | 1 | 0 | `H-p2-13/kotlin-gradle-full-unit-final.log`（定向 8/8：`kotlin-gradle-voice-targeted-final2.log`） |
| Node 3D 单元测试 | **291** | 0 | 0 | `C-3d/node-test.log` |
| 3D 浏览器脚本（interior / verify-assets / w3-controls / w5-actions / vrm） | 5 个脚本通过 | 0 | 0 | `C-3d/interior-check.log`、`3d-verify-interior-assets.mjs.log`、`w3-controls.log`、`w5-actions.log`、`3d-vrm-check.mjs.log` |
| **自动化用例合计（去重）** | **3934** | **9** | **0** | 宿主 1438 + 客户端 1949 + Kotlin 256 + Node 291；跳过 3+5+1 |

- Kotlin 定向 8 个用例是全量 256 的子集；Dart 语音定向 29 个用例是客户端 H 组 94 的子集，均不重复计数。
- 跳过项：宿主 E 1、宿主 G 2（真实 `age` opt-in 等）、客户端 C 3、客户端 D 1、客户端 F 1、Kotlin 1（既有 Live2D skip）；跳过均不计通过。
- 已执行失败：**最终 0 失败**。首轮 4 进程并发造成的超时/临时目录清理连锁失败原日志保留；释放并发后隔离复跑全绿（明细见证据 README §2）。失败均来自时序/资源竞争，无产品断言差异。

### 构建与设备

- 宿主：Windows x64 + Dart 3.14.0 `dart test -r expanded`；真实 SQLite 文件库/默认迁移、固定时钟、真实 HTTP 管线与测试替身；无真实外部服务。
- 客户端：Flutter 3.50.0 `flutter test --no-pub`（widget/单元/真实 HTTP loopback 夹具）；无真机。
- Kotlin：JDK 21.0.13 + Gradle 9.5.0 `:app:testDebugUnitTest`（JVM，无设备）。
- 3D：Node 22.19.0 `node --test`；Headless Microsoft Edge + SwiftShader（桌面合成场景，不是真机性能证据）。
- 机器：Intel Core i7-8650U（4 核 8 线程），Windows 11 专业版 10.0.26300 x64。

## 2. 场景矩阵

> 每行「提交 SHA」= `3ef21dec1`（验证代码提交）；`f0110bdc` 为产品基线。证据路径相对 `apps/client_flutter/evidence/r3/batch3/V1/`。FR/AC 沿用批次 3 口径。实际结果中的测试数为该行引用的实际执行用例数，完整清单见 `run-summary.json`。

### A. 双端会话（附件/群/可见性一致性）

| 场景ID | 对应FR/AC | 提交SHA | 构建与设备 | 实际结果（实际执行） | 原始证据 | 缺口与责任单元 |
|---|---|---|---|---|---|---|
| A-01 跨群上传下载 | FR-62/14/22；AC-14/18 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：宿主 A 163 passed、客户端 A 247 passed；附件上传/分块/完成、内容读取、完整性、配额、多端 API 与离线附件用例全绿；A-04 综合用例同时断言真实 SQLite + HTTP 管线下列表/搜索/下载/AI 引用/导出一致。 | `A-dual-client/host-host1-A.log`、`host-v1-A04.log`、`client-client1-A.log`、`client-retry-A2.log`、`client-retry-A3.log` | 真机双端上传/下载未验证（2 台 ARM64 + 真实宿主）；责任 A3/A4/U1 |
| A-02 离群后访问与重入 | FR-22/27；AC-01/17 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：`attachments_list_test`、`my_attachments_http_test`、`content_visibility_http_test`、`message_membership_boundary_test`、`conversation_membership_test`、`content_ref_backfill_test` 等全绿；A-04 断言非成员/外部账号 403/不可见，撤权后各面同时消失。 | 同 A-01 | 真实双端离群/重入未验证；责任 A3/U1 |
| A-03 同文件另一引用撤销 | FR-15/62；AC-17 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：A-04 逐一撤销消息引用与群文件引用，断言兄弟引用仍可下载/列出/搜索/导出、物理字节保留；`content_references_test`、`attachment_reclaim_test`、`attachments_list_test` 全绿。 | `host-v1-A04.log`、`host-host1-A.log`、`client-client1-A.log` | 无已知缺口；责任 A3/A4 |
| A-04 列表/搜索/下载/AI引用/导出五面一致 | FR-17/62/65；AC-17/18/29 | 3ef21dec1 | 宿主自动化（真实 SQLite/HTTP） | **通过（自动化）**：新增 `test/v1_a04_five_surface_consistency_test.dart` **1 passed**：A 群一附件（消息引用 + 群文件引用）与 B 群同字节附件；逐次撤销引用，经真实 `AttachmentService`/`MessageSearchService`/`ContentDownloadService`/`AgentReadTools`/`OwnerDataExportSource` 与 Messages/Attachments Router 验证列表、消息/文件搜索、下载、AI 引用（principal-bound `ContentRefVisibleContent`；`AgentReadTools.read_file` 仅 owner_files 不泄露会话附件）与导出 blob 一致；外部账号拒绝；物理行/blob 保留。 | `A-dual-client/host-v1-A04.log` | 局限：生产把附件对象绑定上传会话，非法在同一对象上挂两群（以 A 两来源 + B 同字节对象等价覆盖）；导出走真实 owner 附件源/打包器非完整 lifecycle HTTP 路由。责任 A1/M4/E1 |

### B. 调度中断（定时/主动/静默/费用）

| 场景ID | 对应FR/AC | 提交SHA | 构建与设备 | 实际结果（实际执行） | 原始证据 | 缺口与责任单元 |
|---|---|---|---|---|---|---|
| B-01 夜间顺延 | FR-20/44；AC-06/19 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：`owner_rule_greeting_host_test`、`owner_noreply_test`、`message_scheduled_test`、`owner_rule_greeting_ui_test`、`scheduled_messages_*_ui_test` 全绿；静默窗不投递、顺延一次、通知/未读一致。 | `B-scheduling/host-host1-B.log`、`host-retry-B2.log`、`client-client1-B.log`、`client-retry-B2.log`、`client-retry-B3.log` | 真机通知未验证（厂商通道无账号）；责任 T2/T3/G5 |
| B-02 时区与 DST | FR-20/44；AC-06 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`timezone_t3_test`（纽约春缺/秋回拨、跨午夜、15 min 补发窗、切区不重发/不透支）、`context_assembler_test`、`timezone_t3_test` 与 T1 请求时间用例全绿（隔离复跑 34 passed）。 | `B-scheduling/host-retry-B2.log`、`client-client1-B.log` | 无已知缺口；责任 T3 |
| B-03 两 AI 抢槽位 | FR-23/58；AC-04/35 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`owner_model_proactive_v2_test`、`usage_meter_test`、`model_gateway_test`、`group_ai_policy_test` 全绿；每槽至多一条可见消息、尝试/成功分开计费、无自激循环。 | `B-scheduling/host-retry-B2.log`、`host-host1-B.log` | 无已知缺口；责任 T2/T4/M4 |
| B-04 提交后进程退出 | FR-14/20；AC-18 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`messages_append_seam_test`、`message_scheduled_test`、`agent_scheduled_claim_test`、`agent_scheduled_delivery_test`、`runtime_sync_page_atomicity_test` 全绿；恢复后恰好一次投递、索引/未读/去重一致。 | `B-scheduling/host-retry-B2.log`、`client-client1-B.log` | 无已知缺口；责任 M1/M3/G5 |
| B-05 撤权后迟到响应 | FR-44/58；AC-04 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`owner_noreply_test`、`owner_model_proactive_v2_test`、`agent_scheduled_delivery_test`、`agent_execution_lease_test`、`official_agent_writeback_*` 全绿；迟到结果 evidence-only、无消息/无扣费/不复活领取。 | `B-scheduling/host-retry-B2.log`、`F-persona-history/host-host2-F.log`、`G-migration/host-host2-G.log` | 真实外部系统按 operationKey 查询未验证；责任 T2/G5/G7 |
| B-06 第 51 条定时取消+费用对账 | FR-20/58；AC-19 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：`m3_verify_scheduled_pagination_test`（真实文件库：51 条、翻页、重启、取消第 51 条后绝不投递）、`m3_scheduled_pagination_test`、`scheduled_messages_m3_ui_test`、`m3_scheduled_messages_acceptance_test`、`scheduled_messages_t3_ui_test`、`usage_meter_test`、`usage_accounting_test` 全绿。 | `B-scheduling/host-host1-B.log`、`client-client1-B.log`、`client-retry-B2.log`、`client-retry-B3.log` | 费用对账与 51 条取消分属 `usage_meter` 与 `m3_*` 套件，无单一合并用例；真实推送通道未验证；责任 M3/T4 |

### C. 3D 双机（书房→LDK、门、座、断连）

| 场景ID | 对应FR/AC | 提交SHA | 构建与设备 | 实际结果（实际执行） | 原始证据 | 缺口与责任单元 |
|---|---|---|---|---|---|---|
| C-01 9 门 4 洞与活动映射校验 | FR-35/36；AC-22/38 | 3ef21dec1 | Node + 宿主自动化 | **通过**：`verify-interior-assets.mjs` exit 0（`errors=[]`，12 空间/9 门/4 洞/资产清单）、`interior-check.mjs` 入室 9 门叶且门轴一致、`node --test` 291 passed；宿主 `world_activity_mapping_test`、`world_interior_manifest_contract_test`、`world_layout_bounds_test`、`life_presence_test` 全绿。 | `C-3d/3d-verify-interior-assets.mjs.log`、`C-3d/interior/v1-interior.json`、`C-3d/node-test.log`、`C-3d/host-host1-C.log` | 无已知缺口（真机双机见 C-06）；责任 W1/W4 |
| C-02 书房→走廊→LDK 寻路与门状态 | FR-36/37；AC-22 | 3ef21dec1 | 宿主自动化 + Headless Edge | **通过（自动化/桌面）**：`world_pathfinding_test`、`world_door_sync_test`、`world_journey_test`、`world_door_persistence_test`、`world_door_lock_test`、`world_recovery_test` 全绿；`interior-check` 进入 LDK、开门、穿门切房；`w3-controls-check --requireControls=1` exit 0（`doorOpened=true`、`cellChanged=true`、`finalCell=corridor`、失焦清输入、无 console error）。 | `C-3d/host-host1-C.log`、`C-3d/interior-check.log`、`C-3d/w3-controls.log`、`C-3d/w3/v1-controls.json` | 双机真实门板/碰撞一致未验证（真机）；责任 W3/W4 |
| C-03 抢座/占用释放 | FR-37；AC-23/37 | 3ef21dec1 | 宿主自动化 + Headless Edge | **通过**：`world_journey_test`、`life_presence_actions_test`、`world_interact_persistence_test`、`world_action_study_chair_test`、`world_action_machine_test` 全绿；`w5-actions-check` 动作/占座/重载/重启恢复断言通过（`restartKeepsSafePoint=true`）。 | `C-3d/host-host1-C.log`、`C-3d/w5-actions.log`、`C-3d/w5/v1-w5-actions.json` | 双机同时抢座真实时序未验证；责任 W5 |
| C-04 门前受阻/晚入 | FR-37；AC-23 | 3ef21dec1 | 宿主自动化 | **通过**：`world_visit_access_policy_test`、`world_door_sync_test`、`world_visit_greeting_test`、`world_home_sync_test`、`world_journey_persistence_test` 全绿。 | `C-3d/host-host1-C.log` | 双机实时挡门/晚入未验证；责任 W2/W3 |
| C-05 断网/重连/请出/重启 | FR-37/14；AC-22/23/37 | 3ef21dec1 | 宿主+客户端自动化 | **通过**：`world_sync_test`、`world_recovery_test`、`world_visit_recovery_test`、`world_home_routes_test`、`world_routes_test` 与客户端 `world_offline_test`、`world_sync_test`、`street3d_screen_test`、`runtime_offline_world_test` 全绿（客户端 C 287 passed / 3 skipped）。 | `C-3d/host-host1-C.log`、`C-3d/client-client1-C.log` | 真实双机断网/请出录屏未验证；责任 W2/W3 |
| C-06 双机录屏+动作 P95+性能原始数据 | AC-22/37；NFR-04 | 3ef21dec1 | **真机双机（未验证）** | **未验证**：无两台 ARM64 真机，无法采集双机录屏、同一动作 ID 双端 P95 ≤1 s、中端 Android 30 fps、冷进房 ≤1.5 s 与真机 PSS/温升；不伪造。桌面 W6 证据仅作既有同机基线参考。 | 需 `C-06/*.mp4`、`perf/*.json`；既有桌面基线 `apps/client_flutter/evidence/r3/batch2/W6/` | 原因：无两台 ARM64；环境：2 台 ARM64 + 真实宿主 + `tool/perf/android_capture.ps1`；复验：书房→LDK 全流程录屏，3 轮×120 s，`parse_android_perf.py`；责任 W6/Q |

### D. 关闭鲸言服务器（无连接配置新设备的私有 DSH）

| 场景ID | 对应FR/AC | 提交SHA | 构建与设备 | 实际结果（实际执行） | 原始证据 | 缺口与责任单元 |
|---|---|---|---|---|---|---|
| D-01 新设备无连接配置建档 | FR-09；AC-10/31；NFR-05 | 3ef21dec1 | 客户端自动化 | **通过（自动化）**：`android_private_ai_persona_v2_test`、`android_private_ai_agent_controller_test`、`android_private_ai_chat_controller_test`、`android_private_ai_screen_test`、`official_local_agent_entry_test`、`official_local_backend_test`、`official_local_template_test` 等全绿（客户端 D 625 passed / 1 skipped）。 | `D-server-off/client-client2-D.log`、`client-retry-D.log` | 真机建档与私有 DSH 集成包未验证；责任 G1/G3a |
| D-02 启动官方 UI、读写工具、返回 | FR-09/12；NFR-05/06 | 3ef21dec1 | 客户端自动化（WebView 夹具） | **部分通过（自动化）**：`official_web_entry/controller/screen/identity_gate/policy_gate/models/scripts/screen_text_scaling`、`official_local_*`、`official_agent_lifecycle` 等全绿；四态截图/重入录屏与真机 WebView 未验证。 | `D-server-off/client-client2-D.log` | 真机四态 `D-02/*.png`+录屏未验证（需 ARM64 + 私有 DSH 集成包）；责任 G1/G2 |
| D-03 工具审批与文件生成/修改 | FR-12；AC-29 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：宿主 `agent_tools_test`、`agent_owner_files_test`、`agent_broker_test`、`agent_mcp_test`、`document_d2_test`、`document_d2_http_test`、`document_delivery_test`、`official_agent_writeback_http_test` 等 184 passed；客户端 `agent_approval_card_test`、`shell_agent_approval_test`（隔离复跑 4 passed）、`official_local_tool_loop_test`、`official_local_template_test` 等全绿；同调用只认领一次、改参重授权、产物版本/回执一次、重开一张卡。 | `D-server-off/host-host1-D.log`、`client-client2-D.log`、`client-retry-D.log`、`F-persona-history/host-host2-F.log` | 真机工具/文件系统行为未验证；责任 G4a/G4b/D2 |
| D-04 关闭→重新开启续办 | FR-09；NFR-05 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：`agent_event_bus_test`、`agent_scheduled_delivery_test`、`official_task_recovery_test`、`official_task_recovery_bridge_checkpoints_test`、`official_local_agent_entry_test`、`official_agent_lifecycle_test` 全绿；关闭时恰好批准/拒绝、可恢复回执不重复提交。 | `D-server-off/host-host1-D.log`、`client-client2-D.log`、`B-scheduling/host-host1-B.log` | 真机续办未验证；责任 G1/G5 |

### E. 飞行模式（本地模型与离线工具）

| 场景ID | 对应FR/AC | 提交SHA | 构建与设备 | 实际结果（实际执行） | 原始证据 | 缺口与责任单元 |
|---|---|---|---|---|---|---|
| E-01 本地导入模型并推理 | FR-09/45；AC-10 | 3ef21dec1 | 客户端自动化 | **通过（自动化）**：`android_local_model_engine_test`、`android_local_model_controller_test`、`android_local_model_screen_test`、`local_model_api_test`、`local_model_catalog_test`、`local_model_http_test`（隔离复跑 4 passed）、`local_model_weight_store_test`、`runtime_offline_boot_test` 等全绿；缺包显式降级不触网。 | `E-airplane/client-client2-E.log`、`client-retry-E.log` | 真机 ARM64 本地模型推理未验证（需真机+模型包）；责任 G3c |
| E-02 多步工具、真实文件产出与二次修改 | FR-12/45；AC-29 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`agent_read_tools_test`、`agent_owner_files_test`、`agent_write_tools_test`、`agent_tools_test`、`document_d2_test`、`document_d2_http_test`、`official_local_tool_loop_test`、`official_local_template_test` 全绿；工具调用/结果成对、可读文件字节、按产物 ID 二次修改、外部依赖显式提示。 | `E-airplane/host-host2-E.log`、`D-server-off/host-host1-D.log`、`E-airplane/client-client2-E.log` | 真机本地模型多步执行未验证；责任 G4a/G4b/D2 |
| E-03 重启续办 | FR-09；NFR-05 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：`agent_scheduled_claim_test`、`agent_scheduled_delivery_test`、`official_task_recovery_test`、`official_task_recovery_bridge_checkpoints_test`、`official_turn_writeback_*` 全绿；重启续办不重复扣费/不重复写。 | `E-airplane/host-host2-E.log`、`D-server-off/client-client2-D.log` | 真机重启续办未验证；责任 G5 |
| E-04 本机推理零出站 | FR-10/45；NFR-05 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`regression/outbound_test.dart`、`url_guard_local_test`、`model_gateway_test` 全绿；出站守卫拒绝私有地址/未授权外连。 | `E-airplane/host-host2-E.log` | 真实网络抓包/真机飞行模式未验证；责任 G3c/安全加固 |

### F. 人格与历史（注入一次、同文异 ID、换号换 AI、写回去重）

| 场景ID | 对应FR/AC | 提交SHA | 构建与设备 | 实际结果（实际执行） | 原始证据 | 缺口与责任单元 |
|---|---|---|---|---|---|---|
| F-01 人格/历史/时间各注入一次 | FR-41/51；AC-05/06 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：`context_assembler_test`、`owner_history_context_test`、`owner_history_context_observer_test`、`owner_history_backfill_test`、客户端 `proactive_history_ui_test`、`runtime_read_state_test` 等全绿；长会话装配人格/历史/时间各一次、无默认人设、前缀缓存计数可测。 | `F-persona-history/host-host2-F.log`、`client-client2-F.log` | 真实模型双盲未验证；责任 T1/G3a |
| F-02 同文不同 ID 与工具对 | FR-14/49；AC-18 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`messages_append_seam_test`、`message_revision_sync_test`、`message_legacy_gap_backfill_test`、`message_membership_boundary_test` 全绿；同正文异 ID 不误合并、工具调用/结果成对。 | `F-persona-history/host-host2-F.log` | 无已知缺口；责任 G3b/M2 |
| F-03 切号/换 AI/撤权隔离 | FR-67；AC-01/05 | 3ef21dec1 | 宿主自动化（真实 SQLite/HTTP） | **通过（自动化）**：新增 `test/v1_f03_account_ai_revocation_isolation_test.dart` **3 passed**：A/B 账号与 AI 1/2 在 runs/events/usage/owner-files/attachments/leases/operations/schedules 互不可读；旧代次/撤销 token 拒写；迟到回执 evidence-only（无新消息、无新费用行、不复活租约）；迟到/跨账号 read-state 事件不泄露正文、不推进他账号已读；另有既有 `message_read_state_test`、`runtime_read_state_test`、`agent_broker_test`、`agent_execution_lease_test`、`official_identity_gate_test`、`official_runtime_mode*` 全绿。 | `F-persona-history/host-v1-F03.log`、`F-persona-history/host-host2-F.log`、`F-persona-history/client-client2-F.log` | 局限：F-03 的 run/usage 行为生产 schema/加密种子（不启动真实模型 Provider），无真实 SSE 服务器；真实旧通知经厂商通道未验证；责任 G7/T1/M2 |
| F-04 旧消息编辑与导入中断 | FR-15/65；AC-19/29 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`message_revision_sync_test`、`lifecycle_import_sqlite_test`、`sqlite_import_sink_test`、`e1_import_package_*` 全绿；修订可见、中断可续、同 ID 补关联。 | `F-persona-history/host-host2-F.log`、`G-migration/host-host2-G.log` | 无已知缺口；责任 M2/E1/G3b |
| F-05 写回幂等 | FR-14；AC-18 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`agent_broker_test`、`official_agent_writeback_broker_test`、`official_agent_writeback_http_test`、`official_agent_writeback_attachment_test`、`agent_execution_operations_test`、`agent_execution_routes_test` 全绿；同 operationKey 不二次发送/不重复扣费、迟到回执不复活。 | `F-persona-history/host-host2-F.log`、`G-migration/host-host2-G.log` | 真实外部服务回执未验证（计数执行器替身）；责任 G4b/G7 |

### G. 迁移与恢复（E1/E2/G7）

| 场景ID | 对应FR/AC | 提交SHA | 构建与设备 | 实际结果（实际执行） | 原始证据 | 缺口与责任单元 |
|---|---|---|---|---|---|---|
| G-01 新旧包交叉导入 | FR-65；AC-29 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`export_import_test`、`export_preflight_test`、`owner_data_export_test`、`lifecycle_import_sqlite_test`、`e1_import_package_migration_test`、`e1_import_package_routes_test` 全绿；旧包读域、新包旧宿主升级提示/预检。 | `G-migration/host-host2-G.log`、`A-dual-client/host-host1-A.log` | 无已知缺口；责任 E1 |
| G-02 多 AI 映射与删除水位（E1 PR2 三组 RED） | FR-65/67；AC-01/29 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`e1_memory_conflict_repro_test.dart` 三组 RED 已转绿；`e1_export_package_test`、`e1_import_package_*`、`memory_export_import_test` 全绿；源保留冲突改名、来源缺失、水位命中过滤、B 新会话 1 条 seq=1、重启/二次导出一致。 | `G-migration/host-host2-G.log` | 无已知缺口；责任 E1 |
| G-03 缺模型回默认 | FR-38；AC-25/26 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：`vrm_chunk_contract_test`、`vrm_asset_test`、`vrm_lifecycle_test`、客户端 `public_vrm_service_test`、`vrm_download_test`、`vrm_import_test`、`vrm_import_panel_test` 全绿；`official_migration_restore_test` 缺 AI 绑定如实报告不伪造；导入缺模型记 missing/回默认不阻断。 | `G-migration/host-host2-G.log`、`client-client2-G.log`、`F-persona-history/client-client2-F.log` | 无已知缺口；责任 E1/W7 |
| G-04 磁盘不足与配额拦截 | FR-63；AC-14 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：`quota_service_test`、`cleanup_sqlite_store_test`、客户端 `backup_quota_actions_test`、`backup_quota_package_test`、`backup_quota_recovery_test`、`backup_quota_screen_test` 全绿；80%/100% 配额与回执未决项。 | `G-migration/host-host2-G.log`、`G-migration/client-client2-G.log` | 真实磁盘 <10% 环境未验证；责任 A4/E2 |
| G-05 批次中断续跑 | FR-65；AC-29 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`lifecycle_import_sqlite_test`、`sqlite_import_sink_test`、`e1_import_package_migration_test`、`e1_import_package_routes_test` 全绿；staged→mapped→publishing→published 可续，已发布重试返回原回执。 | `G-migration/host-host2-G.log` | 无已知缺口；责任 E1 PR2 |
| G-06 二次导出对账 | FR-65；AC-29 | 3ef21dec1 | 宿主自动化 | **通过（自动化）**：`owner_data_export_test`（四域导出→干净宿主导入→重启读回/对账）、`memory_export_import_test`、`e1_memory_conflict_repro_test` 全绿；跨域数量/摘要对账一致、记忆归属不变。 | `A-dual-client/host-host1-A.log`、`G-migration/host-host2-G.log`、`A-dual-client/host-v1-A04.log` | 无已知缺口；责任 E1 |
| G-07 删除水位、离开回执与备份恢复 | FR-64/65；AC-15 | 3ef21dec1 | 宿主自动化（真实 SQLite） | **通过（自动化）**：`migration_delete_watermark_test`、`departure_sqlite_store_test`、`cleanup_sqlite_store_test`、`age_sqlite_restore_drill_test`、`storage_extra_migrations_test`、`backup_*`、`e2_*`（备份/轮转/离开 T0–T3/隔离恢复/证据日志/损坏/崩溃续跑）全绿；G 组 297 passed / 2 skipped。 | `G-migration/host-host2-G.log` | 真实外部 `age` 加解密、真实第二物理盘/真实远端未验证（2 项 opt-in/外部条件跳过）；责任 E2/M2 |
| G-08 换机导出导入与双端在线 | FR-06/65；AC-02/18 | 3ef21dec1 | 宿主+客户端自动化 | **通过（自动化）**：`agent_execution_lease_test`（双连接只一胜、freeze→reconcile→switch、跨账号/AI 隔离）、`agent_execution_operations_test`（回执丢失按原键查证、迟到 evidence-only、不重执行）、`agent_execution_routes_test`、`agent_execution_fence_test`、客户端 `official_execution_lease_test`、`official_task_recovery_handover_test`、`official_migration_restore_test`、`official_migration_bundle/flow_test`、`lifecycle_api_export_test` 全绿。 | `G-migration/host-host2-G.log`、`G-migration/client-client2-G.log`、`F-persona-history/client-client2-F.log` | 真机换机、双端同时在线时序、真实远程宿主实例与私有 DSH 真实执行端口未验证；责任 G7 |

### H. P2-13 语音消息格式回归（旧审核单列）

| 场景ID | 对应FR/AC | 提交SHA | 构建与设备 | 实际结果（实际执行） | 原始证据 | 缺口与责任单元 |
|---|---|---|---|---|---|---|
| H-01 录制格式 | FR-19；AC-18 | 3ef21dec1 | Kotlin JVM + 客户端自动化 | **通过（自动化）**：新增 `VoiceWaveEncoderTest` **8 passed**（300 ms/60 s WAV 头：PCM、单声道、16 kHz、16-bit、RIFF/data 长度、总长 1,920,044 B；>60 s 截断至 960000 样本；奇数尾字节；空输入）；`message_voice_wav_test` 7 passed、`voice_format_contract_test` 等通过；Kotlin 全量 256 passed / 1 skipped。 | `H-p2-13/kotlin-gradle-voice-targeted-final2.log`、`kotlin-gradle-full-unit-final.log`、`client-client2-H.log`、`kotlin-dart-voice.log` | 真实 `AudioRecord` 麦克风录音线程与真机未验证；责任 C/V1 |
| H-02 旧 AAC 兼容与 60 秒上限 | FR-19 | 3ef21dec1 | Kotlin JVM + 客户端+宿主自动化 | **通过（自动化）**：`message_voice_wav_test`「still accepts the legacy MP4 envelope」（`audio/mp4`、ftyp M4A）通过；Kotlin 60 s 截断与时长测试通过；`voice_message_api_test`、`voice_message_playback_test`、`runtime_voice_playback_test`、宿主 `message_voice_attachment_test` 全绿。 | `H-p2-13/client-client2-H.log`、`kotlin-dart-voice.log`、`H-p2-13/host-host2-H.log` | 历史 AAC 真机播放未验证；责任 C |
| H-03 转写 | FR-19 | 3ef21dec1 | **真机+厂商（未验证）** | **未验证**：无真机录音与 ASR 厂商凭据；自动化仅覆盖 WAV 转写输入/上限/失败状态与适配器契约（`voice_transcription_api_test`、`voice_transcription_ui_test`、`voice_routes_test`、`voice_vendor_adapter_test`、`doubao_asr_adapter_test` 通过），真实录音上传与厂商转写文本未验证。 | `H-p2-13/client-client2-H.log`、`H-p2-13/host-host2-H.log` | 原因：无真机+厂商凭据；环境：真机 + 厂商 ASR；复验：录 60 s→上传→核对转写文本与失败状态；责任 D/N2 |

## 3. 跨用户/发布阻断项结论

- 已执行的跨用户可见/撤权/隔离用例：A-04（A/B 群与外部账号）、F-03（A/B 账号 + AI1/2 + 撤权 + 迟到回执/迟到读状态）、`agent_execution_lease_test`（跨账号/跨 AI）、`official_identity_gate_test`（跨账号/撤权映射）、`owner_visibility_*`、`message_read_state_test`、`message_search_test`（搜索撤权/离群后续页）、`content_visibility_http_test` 全部通过；**未发现跨用户错误可见**。
- 重复投递/重复扣费/已删除数据复活/双端重复执行：`m3_verify_scheduled_pagination_test`、`e1_memory_conflict_repro_test`、`migration_delete_watermark_test`、`e2_restore_blocker_story_test`、`agent_execution_operations_test`、`agent_execution_lease_test`、`official_agent_writeback_*`、F-03 均通过。
- 真实设备/真实模型/私有 DSH/厂商通道相关阻断面**未验证**，不得以桌面证据放行生产切换；最终放行按 V2 实测证据裁决。

## 4. 复跑入口

```powershell
# 0) 完整检出并切到验证提交 3ef21dec1（或 PR head）；apps/host 先 dart pub get --offline
#    本机 sqlite3/onnx native hooks 使用缓存，禁止把联网失败当作测试失败。
# 1) 宿主（在 apps/host；建议单组串行）
dart test -r expanded test/attachments_list_test.dart test/message_attachment_content_test.dart test/message_attachment_integrity_test.dart test/attachment_message_test.dart test/attachment_reclaim_test.dart test/message_search_test.dart test/search_domains_test.dart test/my_attachments_http_test.dart test/content_visibility_http_test.dart test/content_download_http_test.dart test/content_ref_backfill_test.dart test/content_references_test.dart test/attachment_export_import_test.dart test/quota_service_test.dart test/cleanup_sqlite_store_test.dart test/owner_data_export_test.dart test/agent_read_tools_test.dart test/message_membership_boundary_test.dart test/conversation_membership_test.dart test/v1_a04_five_surface_consistency_test.dart
# 其余组文件清单与逐组命令见 apps/client_flutter/evidence/r3/batch3/V1/run-summary.json
# 2) 客户端（在 apps/client_flutter；脱开并发，单组/单文件复跑）
flutter test --no-pub <按 run-summary.json 中 client 各组的 command 字段逐组执行>
# 3) Kotlin（在 apps/client_flutter）
flutter build apk --debug --config-only
cd android; .\gradlew.bat :app:testDebugUnitTest --no-daemon
# 4) 3D（在仓库根）
node --test packages/jingyu_street3d_web/test_node/
node packages/jingyu_street3d_web/scripts/verify-interior-assets.mjs
node packages/jingyu_street3d_web/scripts/interior-check.mjs --pkg=packages/jingyu_street3d_web --out=apps/client_flutter/evidence/r3/batch3/V1/C-3d/interior --prefix=v1 --cell=ldk
node packages/jingyu_street3d_web/scripts/w3-controls-check.mjs --pkg=packages/jingyu_street3d_web --out=apps/client_flutter/evidence/r3/batch3/V1/C-3d/w3 --prefix=v1 --requireControls=1
node packages/jingyu_street3d_web/scripts/w5-actions-check.mjs --pkg=packages/jingyu_street3d_web --out=apps/client_flutter/evidence/r3/batch3/V1/C-3d/w5 --prefix=v1 --requireInteractions=1
# 注意：运行后删除生成的 edge-profile-*，不要提交；w3 脚本不要传 --w3=1（会预置 opened door 导致 doorOpened 断言不成立）。
```

- 新增测试文件：`apps/host/test/v1_a04_five_surface_consistency_test.dart`、`apps/host/test/v1_f03_account_ai_revocation_isolation_test.dart`、`apps/client_flutter/android/app/src/test/kotlin/com/jingyu/client_flutter/VoiceWaveEncoderTest.kt`。
- 生产代码改动仅 P2-13 纯函数抽取：新增 `VoiceWaveEncoder.kt`，`VoiceRecorder.kt` 改为委托（行为/字节数学不变，补单测可测性）；无 UI 改动。
- 证据索引、环境、逐组命令/文件清单/结果：`apps/client_flutter/evidence/r3/batch3/V1/README.md`、`run-summary.json`、`run-environment.json`。
