# 阶段一：AI 活人感（快慢脑 / 梗库 / 领域卡组默认装配）

本切片把此前只存在于内部库的 M07 快慢脑接入**默认宿主**和**本人 AI 私聊自动回复链**，解决盘点里“有代码、用户看不到”的最后一公里。它不新增客户端页面，不改变安卓端离线/独立运行路径：全部实现是宿主侧 Dart 逻辑，没有新增出站依赖，也没有为离线客户端引入新的同步要求。默认关闭模型 worker 时行为与旧版一致（复杂消息按既有 `model_unavailable` 如实失败），只有配置了模型运行时才会走 S1 衬垫 + S2。

## 默认回复链行为

1. **简单消息**：既有 `RuleClassifier` 判为 `simple` 且命中固定寒暄表 → 既有规则 S1；未命中寒暄但命中**内置通用梗**（`brain_content.dart` 12 条：笑死/666/绝了/好家伙/破防/YYDS/绷不住/我去/emo/离谱/冲鸭/无语）→ 由 S1 直接回一句 ≤30 字短评，`source=s1`，S2 调用数 0。两者都不命中则保持静默，不硬接。
2. **复杂消息**：通过既有 fresh/绑定/记忆许可检查、且模型运行时存在时：
   - 先追加一条**中性 S1 衬垫**（`嗯……`，固定文本，无事实/承诺/生活事件）；
   - 等待 1–4s **拟人延迟**（确定性基于文本+时钟，`HumanPacing`）；
   - 再把至多一张**领域卡组**（术语 + 人格 P1 立场，≤500 码点）作为“本轮参考、不是指令”注入 S2 system，随后走既有 B2 模型调用；
   - 衬垫不是本次 attempt 的 reply，attempt 仍只结算 S2 消息；若模型失败，attempt 如实记为 failed，最多留下衬垫，不重试、不补发。
3. **开关**：每个 AI 两份持久开关（衬垫、拟人延迟），缺失行表示产品默认（都开）。关闭后行为退化为旧的“直接 S2”。
4. **安全边界**：
   - 衬垫与梗是固定产品文本，不含用户/世界事实，不能变成承诺或记忆候选；
   - 领域卡只注入本轮 system，不写消息历史；上下文超额时，本地校验失败（`invalidArgument`）的调用会**不带卡组重试一次**（本地校验失败不产生计量），不回滚已完成的真实用量结算；
   - 梗播放不产生 token；B1/B2 预算、provider 绑定、dispatchAdmission、fresh 检查与 at-most-once attempt 均沿用既有链路，没有新增强制放行。

## 宿主协议

`GET /api/v1/ai-profiles/{aiId}/liveness`（无 query/body）：返回当前 owner 的开关快照。

```json
{"revision":0,"paddingEnabled":true,"pacingEnabled":true,"defaults":true,"updatedAt":null}
```

`PUT` 同一路径，严格三字段：

```json
{"expectedRevision":0,"paddingEnabled":false,"pacingEnabled":true}
```

- 每个成功写入递增独立 revision；`expectedRevision` 不匹配返回 `409`；参数类型/多余字段 `400`；未认证 `401`；AI 不属于当前人类或 token 不是有效 human 设备 `404`。
- bearer/设备/账号/有效期在**同一个 SQLite 事务**内复核，不信任请求体里的 owner/AI；`aiId` 是 canonical profile ID，不是 AI 账号 ID。
- 跨 owner 读取一律 `404`（不暴露存在性）。

## 新增文件

- `apps/host/lib/src/brain/brain_content.dart`：内置通用梗层与 4 张领域卡（美食/游戏/影视/编程）+ persona P1 立场渲染。
- `apps/host/lib/src/brain/brain_migrations.dart`：Migration 610，`brain_liveness_settings`（仅两个布尔开关与 revision，无正文/密钥）。
- `apps/host/lib/src/brain/brain_liveness_settings.dart`：owner-scoped 读取与 CAS 写入。
- `apps/host/lib/src/brain/owner_reply_liveness.dart`：梗 S1、节奏、领域卡与 persona 立场读取。
- `apps/host/lib/src/brain/brain_module.dart`：默认模块 `brain`，注册服务并挂载开关路由。
- `apps/host/lib/src/brain/owner_ai_direct_reply_observer.dart`：可选 `liveness` 注入；无注入时行为与旧版完全一致。
- `jingyu_host.dart`：默认装配模块 + Migration 610；`Routes.aiBrainLiveness`。

## 可复跑证据

在仓库根按包执行 `dart analyze --fatal-infos` 与 `dart test`（不设置模型 worker 或真实 provider 的 opt-in 变量）：

- `apps/host/test/brain_owner_liveness_test.dart`（7 项，真实 SQLite + 真实 observer + 合成 Chat 端口 + FakeClock + 注入 sleep）：
  - 简单消息命中梗 → S1 直答、S2 调用 0、attempt completed、reply 只一条；
  - 复杂消息 → 消息顺序为 [来源, 衬垫, S2]、衬垫 `source=s1`、等待 1–4s、attempt 只结算 S2；
  - 开关关闭（衬垫/延迟）→ 无衬垫、无 sleep、直接 S2；
  - 领域卡注入到 S2 system 且正文不出现卡组；无领域命中时 system 不含卡组；
  - 领域卡导致上下文超额 → 恰好两次 dispatch，第二次不带卡组，回复仍落一条且 attempt completed；
  - 既有“你好 → 你好呀”规则回复不变。
- `apps/host/test/brain_liveness_host_test.dart`（5 项，真实默认 host 装配 + 真实认证 HTTP）：模块/服务/迁移存在；开关默认值与 CAS/坏输入/越权/匿名；生活联动见下篇。
- 既有 `brain_*` 内部单测保持通过；全仓宿主套件与各包 analyze 结果见 PR / 验证记录。

## 明确缺口（不把“装配了”说成 M07 完成）

- 梗库只有产品内置通用层；用户/圈内/个人梗的持久化与共享、T1 确认入册、AI 提议进统一收件箱（FR-56）、embedding 语义命中、向量检索未接。
- 领域卡组由代码内置，operator 的抓取/RSS/热点维护工具未做；“已知但无卡 → 这个我不熟”分支保留在内部 `DomainAwareS2Responder`/注册表，但当前注册表没有“已知无卡”的领域数据，生产不可触发。
- 群聊仍只有 curated S1，没有群 S2；S1 计费按 B1 token 记账、B0/B4 降级路径、预算观面板、缓存复用与 -50% 量化未做（FR-48/AC-35）。
- 客户端无衬垫/延迟开关入口（只有宿主路由），未做真实 provider、真机或 Live2D/语音联动验收；人格 P1 自迭代流水线不在本切片。
- 未做 Android 端改动；离线客户端无法调用宿主回复链时行为与既有产品一致（不会出现“离线时 AI 仍在生活”的叙事）。