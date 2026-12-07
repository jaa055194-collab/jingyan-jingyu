# M05 · models：provider、绑定矩阵、用量、生图

> 依据：v4.2 FR-57/58/59、NFR-05/06、AC-10/12；口径 A-9、B-5、C-8。依赖：storage、accounts。

## 要写的文件

```text
apps/host/lib/src/models/
  models_module.dart       name 'models'
  provider_registry.dart   provider 增删改查、测试连接、模型发现
  binding_matrix.dart      AI × 能力 绑定，含 chat.fast（S1）子绑定
  usage_meter.dart         用量计量、FR-58 硬停、FR-48 分层预算
  model_gateway.dart       abstract class ModelGateway：统一调用入口
  adapters/openai_compatible.dart   第一个适配器（OpenAI 兼容协议）
  balance.dart             官方余额查询入口（口径 A-9），先留接口
  models_migrations.dart   迁移 500–599
apps/host/test/models_test.dart
```

## 接口

```dart
enum Capability { chat, chatFast, vision, imageGen, tts, asr, embedding }

abstract class ModelGateway {
  /// 统一调用。内部依次：查绑定 → 查预算层（LayerBudget.level）→ 查硬停 → UrlGuard → 调适配器 → 记用量。
  Future<Result<ChatResult>> chat(AiId ai, ChatRequest request, {required BudgetLayer layer});
  Stream<Result<ChatDelta>> chatStream(AiId ai, ChatRequest request, {required BudgetLayer layer});
  Future<Result<ImageResult>> generateImage(AiId ai, ImageRequest request);
}

abstract class BalanceProbe {
  /// 查询 provider 官方余额。不支持的 provider 返回 modelUnavailable。
  Future<Result<Balance>> balanceOf(String providerId);
}
```

## 规则

1. 保存或测试 base_url 前必须过 `UrlGuard.check`；`127.0.0.1`、私有地址被拒属预期（AC-10）。HTTP 客户端关闭自动重定向，每一跳手动重查。
2. API key 用 M01 的 `ColumnCipher` 加密存；任何响应、日志、审计、导出里不出现明文（NFR-06）。只返回掩码（末 4 位）。
3. 绑定：文本必填；文本可配有序 fallback 链；**语音不 fallback**；provider 停用后绑定它的 AI 显示"模型不可用"，不自动改绑（FR-58）。
4. 预算：每 AI 每日总额由用户编辑（口径 A-9），按 `splitDailyBudget` 切层，层比例可调。先按层降级（FR-48），再按能力硬停（FR-58）。80% 提示，100% 硬停。
5. `chat.fast` 的规则见 `02-decisions.md` B-5：未配置时调用方走规则引擎，网关不得拿 S2 顶替。
6. 生图：未绑定时工具不可见；各开关默认值按 v4.2 FR-59 表；`to_friends` 需逐好友授权，授权后可自由私聊发送（口径 C-8）。生成结果必须带"生成"标注。

## 验收

- [ ] AC-10 6 类能力的 provider 可增删改；绑定矩阵读写正确。
- [ ] AC-10 key 保存后，任何接口响应、日志、导出中搜不到明文。
- [ ] AC-10 base_url 为 `127.0.0.1`、`10.x`、`localhost` 时保存失败；重定向到私有地址时请求失败。
- [ ] FR-58 达 100% 后 chat 返回 `budgetExhausted`；入站消息仍保存。
- [ ] FR-48 B2 层耗尽时只回主人私聊。
- [ ] B-5 `chat.fast` 未配置时 `ModelGateway` 不调用 S2 模型。
- [x] AC-12 未绑定生图时 `/画图` 不可见；`daily_cap` 生效；`to_friends` 未授权时拒绝。真实设备/厂商、日记/朋友圈/礼物审批与统一收件箱仍未闭环。
- [ ] 语音 provider 故障时返回 `modelUnavailable`，不切换到其他语音 provider。

## AC-12 首片与生产者接入（2026-12-07，非完整验收）

Migration 506/507 与 `image_generation*` 路由提供宿主控制面首片：FR-59 默认开关持久化、
未绑定/未开启时工具不可见、`to_friends` 保持硬关、`approval_required` 保持开启、
每 AI 日上限、OpenAI-compatible Images b64 出站、PNG/JPEG 边界校验、生成记录
加密请求载荷、审计只记 id/provider/status。生成图通过既有附件库以 owner 资产保存。

生产者切片（Migration 508，本票）：

- `image_generations.scene` 区分 `user_request` 与六类生产者场景；每场景只在
  `image_enabled` + 生图绑定 + 对应细开关开启时生成，`daily_cap` 对全部场景共用。
- `ImageProducerService`（模块 `image_producers`，60s 心跳）按场景选择：自拍/贴纸/
  聊天主动图/主动发主人图经 `GeneratedImageDeliveryService.deliverToOwner` 以 AI 作者
  写入主人私聊并标注「生成」；静默窗、全局停止与 L0 社交等级直接跳过，不重试消耗额度。
- 日记/朋友圈场景只生成并进入 FR-56 统一收件箱的 `image_approval` 待审项；批准前
  不写日记配图、不发朋友圈。
- 原图字节只经 owner 认证的
  `GET /api/v1/ai-profiles/{aiId}/image-generations/{generationId}/attachment` 返回。

明确缺口，不得据此勾选上方 AC-12：

- 真实生图厂商、提供商审核能力与输出边界仍未实测；`RuleBasedImagePromptPolicy`
  只是词面基线，不构成语义保证（2026-12-06 用户决定由响应厂商负责审核）。
- 生产者提示词为确定性模板，不接 LLM；尚未接入 FR-58 预算层。
- CR-09 礼物仍是既有的登记/审批状态机，`generationVerified=false` 不因本片改变。
- 生成台账尚未纳入用户导出清单；真实设备验收（含 Android 真机）未完成。
