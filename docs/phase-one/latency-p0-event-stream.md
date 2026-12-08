# 宿主实时事件流（latency P0：消息推送 + AI 回复增量）

对应审计 `latency-audit.md` 第 2 节（普通消息实时通道目前是前台轮询）与 P0 第 3 项
（宿主 AI 流式回复 + 事件推送）。宿主此前只有语音 WebSocket，普通消息事件没有可升级的
宿主实现，客户端靠 1.2s/15s 轮询。

本切片只加**宿主侧**通道：路由、认证、帧、限流与发布端口。客户端订阅与乐观回显由另一
工单完成；`messages` / `brain` 侧的发布接线由装配层完成。

## 路由与认证

- 路径：`Routes.stream` = `GET /api/v1/stream`，仅 WebSocket upgrade。
- 认证：与 HTTP 管线**同一个** `Authenticator`（`DbAuthenticator` → Bearer → `Principal`）。
  缺失或无效 Bearer 在 upgrade 前返回 `401 {"error":"unauthenticated"}`，不建立连接；
  不接受 query token，不新增第二套机制。
- 其它路径/方法的 upgrade 一律走既有 `Pipeline`（语音通道优先判定，行为不变）。
- 连接上限：默认 64 条总量、16 条/账号，超限在 upgrade 前返回
  `503 {"error":"unavailable"}`。

## 帧

所有下行帧都是 `encodeFrame(frame)` 产生的 JSON **文本帧**（信封 `v/type/id/at/payload`，
`protocolVersion` 仍为 1）。

| 方向 | 帧 | 说明 |
| --- | --- | --- |
| 客户端 → 宿主 | `hello` | `deviceId` / `accountId` / `lastSeq`（`{conversationId: seq}`，仅参考，宿主不重放） |
| 宿主 → 客户端 | `ready` | `id` 回显 hello 的 `id`；`serverTime`、`hostVersion` |
| 双向 | `ping` / `pong` | 宿主每 30s 发 `ping`（`id` 形如 `hb-<n>`）；客户端必须回 `pong` |
| 宿主 → 客户端 | `message.event` | `MessageEventFrame`，载荷与 `StoredMessage.toPayload()` 同构；帧 `id` = `messageId` |
| 宿主 → 客户端 | `ai.reply.delta` | `AiReplyDeltaFrame`，帧 `id` = `requestId` |
| 宿主 → 客户端 | `error` | 只带错误码与 `requestId`，**不含正文、路径与 key** |

`ai.reply.delta` 载荷键（严格解码，缺一即失败）：

```json
{
  "v": 1,
  "type": "ai.reply.delta",
  "id": "req-1",
  "at": "2026-12-09T00:00:00.000Z",
  "payload": {
    "conversationId": "c1",
    "requestId": "req-1",
    "senderId": "ai-1",
    "delta": "你好",
    "done": false
  }
}
```

- 增量片：`done:false`，`delta` 为本次增量文本，客户端按 `requestId` 顺序拼接。
- 终止帧：`done:true`，`delta` 为空串；失败时带 `errorCode`（例如 `model_unavailable`），
  客户端丢弃预览并渲染失败态。成功终止帧**不带** `errorCode` 键。
- 长度上限（解码端拒绝，不截断）：`delta` ≤ 32768、`requestId` ≤ 128、`errorCode` ≤ 64。
- 只追加：新增 `FrameType.aiReplyDelta('ai.reply.delta')`；不认识它的旧客户端解析失败后按
  "未知帧"忽略（`HostConnection.connectStream` 已是 `result.isOk` 才回调）。

## 生命周期

1. upgrade 成功后宿主等待 `hello`，默认 15s（`helloTimeout`）内没有则关闭（`1002`）。
2. `hello.accountId` 必须等于认证账号，否则一帧 `error{code:'forbidden'}` 后关闭（`1008`）。
3. 握手完成后宿主回 `ready`；**握手前不投递任何事件**。
4. 协议错误（非法 JSON、未知帧类型、二进制帧、入站帧超过 64 KiB、重复 hello、握手前发
   非 hello 帧、本通道不受理的帧如 `message.ack` / `sync.request` / `message.send`）：
   **只回一帧** `error{code:'invalid_argument', requestId}` 后关闭（`1002`）。
   客户端的 ack / 差集同步继续走既有 HTTP 路由。
5. 心跳与空闲：宿主每 30s 发 `ping`；超过 `idleTimeout`（默认 120s）没有收到客户端任何帧
   则关闭（`1011`）。注意：WebSocket 控制层 ping（`socket.pingInterval`）由 `dart:io` 自动
   应答，但**不会**重置空闲计时，客户端必须回应用层 `pong`。

## 边界与限流

| 项 | 默认 | 超限行为 |
| --- | --- | --- |
| 连接数 | 64（16/账号） | upgrade 前 503 |
| 单连接出站队列 | 256 帧 | 关闭 `1008 slow consumer`（不无限缓冲） |
| 单连接出站字节预算 | 16 MiB / 60s 窗口 | 关闭 `1008 outbound budget exceeded` |
| 入站帧长度 | 64 Ki（UTF-16 码元） | 一帧错误后关闭 `1002` |
| 可见性缓存 | 每连接 256 条、TTL 30s | 过期重新判定；判定抛错按不可见处理 |
| 握手超时 | 15s | 关闭 `1002` |

已知限制：`dart:io` 的 `WebSocket.add` 不暴露写缓冲背压，宿主无法直接观测"对端读不动"。
因此除有界队列外再加一层出站字节预算兜底；`StreamSocket` 抽象允许测试注入卡住的传输层来
验证队列上界。

## 发布端口

```dart
abstract interface class MessageEventPublisher {
  void publishMessageEvent(Map<String, Object?> messagePayload);
  void publishAiReplyDelta({
    required String conversationId,
    required String requestId,
    required String senderId,
    required String delta,
    required bool done,
    String? errorCode,
  });
}
```

- 实现在 `apps/host/lib/src/stream/stream_hub.dart` 的 `StreamHub`，由 `buildHost` 在
  `registry.boot()` 之后创建并 `provide<MessageEventPublisher>(..., owner: 'stream')`；
  调用方用 `services.maybeGet<MessageEventPublisher>()` 取用，已登记替身时不会被覆盖。
- `publishMessageEvent` 的载荷是 `StoredMessage.toPayload()`，已含 `conversationId`；
  缺字段、未知 `kind`、不可 JSON 编码的正文一律整帧丢弃。
- **绝不抛错、绝不阻塞调用方**：扇出挂在内部顺序链上，投递失败只上报固定原因码。
- 可见性来自 `MembershipCheck.canRead(accountId, conversationId)`（社交模块登记）；缺席时
  fail closed（谁都收不到）。
- 诊断只上报固定原因码（`queue_overflow` / `outbound_budget` / `invalid_message_payload` /
  `invalid_delta_payload` / `oversized_frame` / `idle_timeout` / `connection_limit` …），
  **不带消息正文、增量文本或 token**。

## 验证

```bash
cd apps/host && dart analyze --fatal-infos
cd apps/host && dart test test/stream_hub_test.dart test/stream_backpressure_test.dart
cd packages/jingyu_protocol && dart test test/protocol_test.dart
```
