# 消息延迟 P0：发送 ACK 解耦、客户端乐观回显、宿主流式回复

对应 `latency-audit.md`（宿主/客户端逐段审计）的 P0 项：①发送 ACK 与 AI 生成解耦；
②客户端乐观回显；③宿主 AI 流式回复 + 实时事件流。本 PR 只做 P0，不改变群聊/语音
通道语义，也不引入推送服务或长驻 worker 池（审计 P1 项留作后续）。事件流的线协议
细节见 [latency-p0-event-stream.md](latency-p0-event-stream.md)。

## 1. 发送 ACK 解耦（P0-1）

### 问题

宿主 `POST /conversations/{id}/messages` 在 append 落库后**同步等待整条 accepted-message
fanout**：连发合并 1.5–3s → 预判最多 1.5s → S1 padding + 1–4s 拟人停顿 → 非流式主模型
完整生成 → 最后事务落 AI 消息。客户端把该 ACK 当作"自己的消息可以出现"的前提，普通
请求超时 15s，于是用户看到自己气泡的时间 4–15s+，慢模型时还会"发送失败但实际已回复"。

### 设计

新增**两阶段、可恢复**的派发队列（`apps/host/lib/src/messages/accepted_message_dispatcher.dart`，
迁移 218）：

1. **意图先落库**：append 前写入 `accepted_message_jobs` 的 `pending` 行（以
   `(conversation_id, sender_id, client_msg_id)` 主键，天然幂等）。
2. **append 提交后提升为 `ready`**：HTTP 响应随即返回 canonical message；搜索盲索引与
   accepted-message fanout（owner AI 回复、S1、自动记忆、便签）改由队列执行。
3. **宿主内 worker 池（默认 3）**：从 DB 领取到期任务（短事务 SELECT+UPDATE 抢占，
   带 lease），执行盲索引（闪照跳过，C-2 不变）与 `AcceptedMessageObserver.onAccepted`，
   成功标记 `done`；存储/回调异常按 2s/8s/18s/32s 有界退避重试，最多 5 次后记
   `failure_code`。失败**永远不回滚已接受消息、不影响发送响应**。
4. **崩溃恢复**：启动时清空陈旧 lease；`pending` 行超过 15s 时按 `clientMsgId` 回查
   canonical message —— 找到则提升为 `ready` 补派发，超过 10 分钟仍无消息则作废。
5. **幂等边界**：HTTP 重发命中 canonical 幂等键时不再入队；观察者自身幂等语义不变
   （owner DM 回复沿用 `owner_reply_attempts` 的 `(source_message_id, ai_profile_id)`
   claim，S1 用确定性 `clientMsgId`，两阶段 fanout 的重放风险已在代码注释中写明）。
6. **兼容回退**：未装配队列的自定义模块列表（老测试/裁剪部署）保留原有同步 fanout
   路径，行为不变。

`messages_module` 只增加 3 个调用点（prepare / commit / cancel）；`conversation_modules`
组装队列。队列存储失败按"可选能力"降级：发送照常成功，恢复扫描负责补派发。

## 2. 客户端乐观回显（P0-2）

- 发送时先由 outbox 的 `clientMsgId` 生成本地 pending 行（"发送中/待确认"）**立即渲染**，
  不再等待 ACK + 一次会话同步。
- 收到 ACK 里的 canonical message 行、或 HTTP 差集/WebSocket `message.event` 中
  `clientMsgId` 相同的行时，原子替换 pending 行（不重复、seq 顺序保持）。
- 永久失败进入"发送失败"状态并提供重试入口；离线/排队发送仍显示 pending，草稿恢复
  与提及消息路径不变。
- pending 行只存在于内存视图模型，不写入本地消息缓存/搜索，避免服务端行到达后重复。

## 3. 宿主实时事件流 + AI 流式回复（P0-3）

- 宿主新增 `GET /api/v1/stream`（WebSocket，`StreamHub`）：与 HTTP 管线**同一
  Authenticator**，握手 `hello→ready`，心跳/空闲超时，按账号会话可见性过滤
  （`MembershipCheck.canRead` 缓存 30s），有界出站队列与字节预算；坏帧一帧错误后关闭；
  不发正文/增量/凭据日志。承载 `message.event`（canonical 行）与新增
  `ai.reply.delta`（临时预览）。
- **模型流式链路**：worker 进程以 `--stream` 模式把 provider SSE 按行/帧中继给宿主
  （`process_http.dart` 有界帧、总字节上限、超时/取消必杀子进程，保持 URL guard、
  禁 loopback、禁重定向、无代理，不落明文日志）；`OpenAiCompatibleChatAdapter.streamChat`
  解析 SSE 并沿用非流式路径的完整校验（usage 必须由 provider 最终帧给出，缺失即
  `modelUnavailable`，不虚构用量）；`ModelGateway/ModelRuntime/StatelessOwnerChat.streamChat`
  复用同一条预算/绑定/admission/结算代码。
- **发布边界**：delta 只是 UI 预览；owner DM observer 在生成过程中逐段 publish，
  最终仍在同一事务里追加 canonical AI 消息，提交成功后才 publish `message.event`，
  并结束预览（成功 `done` 无错误码；失败带安全 `errorCode` 让客户端丢弃草稿）。
  预览发布全部 try/catch，慢/缺席订阅者不能影响回复。
- 本地 loopback provider 目前仍走缓冲传输（in-process guarded transport 无流式入口），
  会以一个最终 delta 退化，结算/校验完全一致；长驻 worker 池/keep-alive/二进制分帧
  属审计 P1 项（见"后续"）。

## 4. 验证

本机（Windows，Dart 3.14 / Flutter 3.50）：

- `apps/host`：`dart analyze --fatal-infos` → 0 issue；`dart test` 全量通过（见 PR 描述
  的具体数字）；新增用例：
  - `accepted_message_dispatcher_test.dart`（ACK 先于 observer 返回、幂等不重复入队、
    崩溃后 pending→ready 恢复、失败 append 取消意图、observer 异常重试、盲索引入队、
    闪照不入索引）；
  - `ai_stream_{sse,process,gateway,stateless}_test.dart`（SSE 分片/CRLF/usage 缺失/
    stream_options 回退/超时取消杀进程/超大响应等）；
  - `stream_hub_test.dart` / `stream_backpressure_test.dart`（认证、握手、可见性过滤、
    慢客户端上界、坏帧、关闭）；
  - `owner_ai_direct_reply_observer_test.dart` 新增 streaming 发布用例（增量 delta、
    canonical 行、失败 errorCode、S1 无预览）。
- `packages/jingyu_protocol`：帧/编解码全量测试通过。
- `apps/client_flutter`：`flutter analyze --no-pub` 0 issue；新增
  `latency_p0_optimistic_send_test.dart` / `latency_p0_stream_test.dart` /
  `latency_p0_chat_widget_test.dart` 通过。
- 架构门禁：`tool/architecture/check_imports.py --fail-on-new` 0 新增跨模块边（事件
  发布接口放在 host 包根目录作为公共契约，不属于某个 `src/<module>`）。
- Before/After 截图：`apps/client_flutter/evidence/latency-p0/`（同一场景、392×800、
  浅色主题，before 为 main 纯净快照、after 为本分支）。

## 5. 风险与限制

- 队列为**单宿主进程**语义：lease 由同一进程内 worker 抢占，启动时清空旧 lease；多进程
  同时写同一 DB 的部署不适用（当前宿主本就单进程）。
- fanout 是 at-least-once：崩溃恰好发生在 fanout 中途时，已完成的子观察者可能重放；
  owner DM 回复与 S1 已幂等，新增观察者必须自带幂等键。
- AI 预览文本未经最终长度/完备性校验就下发，仅作临时展示；canonical 行仍走原有校验，
  预览永远不会落库/进记忆/进搜索。
- 事件流只承载 hello/ping/pong + 下发事件；ack/差集同步仍走既有 HTTP 路由。
- 真机网络、真实第三方 provider 的首 token 时延未在本机实测（headless 截图与
  fake-provider 测试为证据边界），后续以埋点（审计 P0 配套项 9）校准。
- 审计 P1 项（长驻 worker 池、keep-alive、prompt caching、上下文快照、后台推送、
  安卓私聊收尾等）不在本 PR 范围。
