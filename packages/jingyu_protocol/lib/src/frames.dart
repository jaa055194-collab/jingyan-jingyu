/// 线协议帧定义。
///
/// 约定：
/// * 每个帧都带 `id`（幂等键/请求号）与 `at`（发送时刻），服务端据此回执；
/// * 客户端上行消息必须带 `clientMsgId`，服务端按它去重（FR-14）；
/// * 消息序号 `seq` 由服务端单调分配，客户端只读。
library;

import 'package:jingyu_core/jingyu_core.dart';

import 'error_codes.dart';

/// 信封版本。破坏性变更时递增，并保留旧版解析器一个版本周期。
const int protocolVersion = 1;

/// 帧类型。
enum FrameType {
  hello('hello'),
  ready('ready'),
  ping('ping'),
  pong('pong'),
  sendMessage('message.send'),
  messageEvent('message.event'),
  ack('message.ack'),
  syncRequest('sync.request'),
  syncChunk('sync.chunk'),
  error('error'),

  /// AI 回复增量（宿主 → 客户端）。
  ///
  /// 仅追加的帧类型：`protocolVersion` 不变；不认识它的旧客户端解析失败后
  /// 按"未知帧"忽略即可。
  aiReplyDelta('ai.reply.delta'),

  /// 世界状态快照（宿主 → 客户端，v2.1 §5.6 多人实时动作同步）。
  ///
  /// 仅追加帧类型：`protocolVersion` 不变；不订阅 world 的旧客户端不会收到，
  /// 收到也不认识它的旧客户端按"未知帧"忽略。每空间单调 `seq`、latest-wins。
  worldSnapshot('world.snapshot'),

  /// 世界离散事件（宿主 → 客户端，v2.1 §5.6）。
  ///
  /// 仅追加帧类型。事件是即时表现提示，权威状态以快照收敛；`eventId` 去重。
  worldEvent('world.event'),

  /// 已落库消息的修订（编辑/撤回）事件（宿主 → 客户端，P1-03）。
  ///
  /// 仅追加帧类型：`protocolVersion` 不变；不认识它的旧客户端解析失败后按
  /// "未知帧"忽略即可（旧宿主也不会发送）。编辑与撤回保留原 `seq`，因此不
  /// 走 `message.event` 的游标合并，而是按消息身份 + 单调 `revision` 合并。
  messageRevision('message.revision'),

  /// 账号+会话合并已读上界（宿主 → 客户端，P2-01）。
  ///
  /// 仅追加帧类型：`protocolVersion` 不变；不认识它的旧客户端解析失败后按
  /// "未知帧"忽略即可（旧宿主也不会发送）。已读按设备维度记录，事件携带的是
  /// 该账号所有设备的最大值，客户端只把它当作未读上界，不当作本机设备游标。
  messageRead('message.read');

  const FrameType(this.wire);

  final String wire;

  static FrameType? tryParse(String wire) {
    for (final type in FrameType.values) {
      if (type.wire == wire) return type;
    }
    return null;
  }
}

/// 所有帧的父类型。
sealed class Frame {
  const Frame({
    required this.id,
    required this.at,
  });

  /// 帧标识：请求号或事件号，用于关联回执与排查。
  final String id;

  /// 发送时刻（UTC）。
  final DateTime at;

  /// 帧类型。
  FrameType get type;

  /// 载荷（不含信封字段）。
  Map<String, Object?> payload();

  /// 完整信封。
  Map<String, Object?> toEnvelope() => {
        'v': protocolVersion,
        'type': type.wire,
        'id': id,
        'at': at.toUtc().toIso8601String(),
        'payload': payload(),
      };
}

/// 客户端建立连接时的握手。
class HelloFrame extends Frame {
  const HelloFrame({
    required super.id,
    required super.at,
    required this.deviceId,
    required this.accountId,
    this.lastSeq = const <String, int>{},
  });

  final String deviceId;
  final String accountId;

  /// 每会话已知的最大序号，用于断线后拉差集。
  final Map<String, int> lastSeq;

  @override
  FrameType get type => FrameType.hello;

  @override
  Map<String, Object?> payload() => {
        'deviceId': deviceId,
        'accountId': accountId,
        'lastSeq': lastSeq,
      };
}

/// 服务端握手确认。
class ReadyFrame extends Frame {
  const ReadyFrame({
    required super.id,
    required super.at,
    required this.serverTime,
    required this.hostVersion,
  });

  final DateTime serverTime;
  final String hostVersion;

  @override
  FrameType get type => FrameType.ready;

  @override
  Map<String, Object?> payload() => {
        'serverTime': serverTime.toUtc().toIso8601String(),
        'hostVersion': hostVersion,
      };
}

/// 心跳。
class PingFrame extends Frame {
  const PingFrame({required super.id, required super.at});

  @override
  FrameType get type => FrameType.ping;

  @override
  Map<String, Object?> payload() => const <String, Object?>{};
}

/// 心跳回执。
class PongFrame extends Frame {
  const PongFrame({required super.id, required super.at});

  @override
  FrameType get type => FrameType.pong;

  @override
  Map<String, Object?> payload() => const <String, Object?>{};
}

/// 消息种类。
enum MessageKind {
  text('text'),
  image('image'),
  file('file'),
  audio('audio'),
  generatedImage('generated_image'),
  card('card'),

  /// 闪照（FR-20 / C-6）：body 只含 attachmentId；图片字节只在查看者显式
  /// 打开时经专用路由下发，5 秒后按查看者销毁，不进历史/搜索/记忆/模型。
  flash('flash');

  const MessageKind(this.wire);

  final String wire;

  static MessageKind? tryParse(String wire) {
    for (final kind in MessageKind.values) {
      if (kind.wire == wire) return kind;
    }
    return null;
  }
}

/// 客户端提交消息。
class SendMessageFrame extends Frame {
  const SendMessageFrame({
    required super.id,
    required super.at,
    required this.conversationId,
    required this.clientMsgId,
    required this.kind,
    required this.body,
  });

  final String conversationId;

  /// 客户端生成的幂等键。
  final String clientMsgId;

  final MessageKind kind;

  /// 文本正文或附件引用；具体结构由消息模块定义。
  final Map<String, Object?> body;

  @override
  FrameType get type => FrameType.sendMessage;

  @override
  Map<String, Object?> payload() => {
        'conversationId': conversationId,
        'clientMsgId': clientMsgId,
        'kind': kind.wire,
        'body': body,
      };
}

/// 服务端下发的新消息事件。
class MessageEventFrame extends Frame {
  const MessageEventFrame({
    required super.id,
    required super.at,
    required this.conversationId,
    required this.seq,
    required this.messageId,
    required this.senderId,
    required this.kind,
    required this.body,
    required this.sentAt,
    this.revision = 0,
  });

  final String conversationId;

  /// 服务端分配的会话内单调序号。
  final int seq;

  final String messageId;
  final String senderId;
  final MessageKind kind;
  final Map<String, Object?> body;
  final DateTime sentAt;

  /// 会话内单调修订号（P1-03）；0 表示该行从未编辑/撤回。
  ///
  /// 编辑与撤回原地更新正文并保留 [seq]，因此客户端必须按修订号合并；
  /// 旧宿主的载荷没有该字段，解析为 0（等价于"无修订信息"）。
  final int revision;

  @override
  FrameType get type => FrameType.messageEvent;

  @override
  Map<String, Object?> payload() => {
        'conversationId': conversationId,
        'seq': seq,
        'messageId': messageId,
        'senderId': senderId,
        'kind': kind.wire,
        'body': body,
        'sentAt': sentAt.toUtc().toIso8601String(),
        if (revision > 0) 'revision': revision,
      };
}

/// 一条已落库消息的修订事件：载荷与 `message.event` 同构，额外带 [revision]。
///
/// 只在消息被编辑或撤回后发送；撤回是终态，乱序到达的旧事件不能复活正文。
class MessageRevisionFrame extends MessageEventFrame {
  const MessageRevisionFrame({
    required super.id,
    required super.at,
    required super.conversationId,
    required super.seq,
    required super.messageId,
    required super.senderId,
    required super.kind,
    required super.body,
    required super.sentAt,
    required super.revision,
  });

  @override
  FrameType get type => FrameType.messageRevision;
}

/// 账号+会话合并已读上界事件（宿主 → 客户端，P2-01）。
///
/// 保留每设备 ACK（`POST .../ack`）作为设备维度游标；本帧携带该账号所有
/// 设备的已读最大值，供同账号其它设备直接计算未读上界。它不代表本机用户
/// 已阅读，也不是本机设备游标，只应单调推进。
class MessageReadFrame extends Frame {
  const MessageReadFrame({
    required super.id,
    required super.at,
    required this.conversationId,
    required this.accountReadSeq,
  });

  final String conversationId;

  /// 账号在该会话的合并已读上界（所有设备已读的最大 seq）。
  final int accountReadSeq;

  @override
  FrameType get type => FrameType.messageRead;

  @override
  Map<String, Object?> payload() => {
        'conversationId': conversationId,
        'accountReadSeq': accountReadSeq,
      };
}

/// 客户端确认已收到某个序号（按设备维度取最大值，FR-14）。
class AckFrame extends Frame {
  const AckFrame({
    required super.id,
    required super.at,
    required this.conversationId,
    required this.seq,
  });

  final String conversationId;
  final int seq;

  @override
  FrameType get type => FrameType.ack;

  @override
  Map<String, Object?> payload() => {
        'conversationId': conversationId,
        'seq': seq,
      };
}

/// 请求补差集。
class SyncRequestFrame extends Frame {
  const SyncRequestFrame({
    required super.id,
    required super.at,
    required this.conversationId,
    required this.afterSeq,
    this.limit = 200,
  });

  final String conversationId;
  final int afterSeq;
  final int limit;

  @override
  FrameType get type => FrameType.syncRequest;

  @override
  Map<String, Object?> payload() => {
        'conversationId': conversationId,
        'afterSeq': afterSeq,
        'limit': limit,
      };
}

/// 补差集回包。
class SyncChunkFrame extends Frame {
  const SyncChunkFrame({
    required super.id,
    required super.at,
    required this.conversationId,
    required this.messages,
    required this.hasMore,
  });

  final String conversationId;

  /// 每一项为 `MessageEventFrame.payload()` 的结构。
  final List<Map<String, Object?>> messages;

  final bool hasMore;

  @override
  FrameType get type => FrameType.syncChunk;

  @override
  Map<String, Object?> payload() => {
        'conversationId': conversationId,
        'messages': messages,
        'hasMore': hasMore,
      };
}

/// 错误帧。不含正文、路径与 key。
class ErrorFrame extends Frame {
  const ErrorFrame({
    required super.id,
    required super.at,
    required this.code,
    this.requestId,
  });

  final String code;

  /// 出错的请求号，便于双端对账。
  final String? requestId;

  @override
  FrameType get type => FrameType.error;

  @override
  Map<String, Object?> payload() => {
        'code': code,
        if (requestId != null) 'requestId': requestId,
      };
}

/// `ai.reply.delta` 单帧增量文本上限（UTF-16 码元）。
///
/// 宿主按模型分片转发，超过上限的增量必须拆帧；解码端一律拒绝超限帧，
/// 不做截断（截断会静默丢正文）。
const int maxAiReplyDeltaLength = 32768;

/// `ai.reply.delta` 的 `requestId` 上限（UTF-16 码元）。
const int maxAiReplyRequestIdLength = 128;

/// `ai.reply.delta` 的 `errorCode` 上限（UTF-16 码元）。
const int maxAiReplyErrorCodeLength = 64;

/// 宿主下发的 AI 回复增量（仅追加帧类型）。
///
/// 语义：
/// * `requestId` 标识一次回复尝试；同一 `requestId` 的增量按序拼接成完整回复；
/// * `done: false` 是增量片；`done: true` 是终止帧，`delta` 为空串，可带
///   `errorCode` 表示该次回复失败（客户端据此渲染失败态）；
/// * `senderId` 是产生回复的账号（AI 账号），与消息事件的 `senderId` 同义；
/// * 帧 `id` 由发送方自定，宿主用 `requestId`。
class AiReplyDeltaFrame extends Frame {
  const AiReplyDeltaFrame({
    required super.id,
    required super.at,
    required this.conversationId,
    required this.requestId,
    required this.senderId,
    required this.delta,
    required this.done,
    this.errorCode,
  });

  final String conversationId;

  /// 一次回复尝试的标识；增量按它聚合。
  final String requestId;

  final String senderId;

  /// 本帧增量文本；终止帧为空串。
  final String delta;

  /// 是否为终止帧。
  final bool done;

  /// 终止帧可带的错误码；成功终止时为 null。
  final String? errorCode;

  @override
  FrameType get type => FrameType.aiReplyDelta;

  @override
  Map<String, Object?> payload() => {
        'conversationId': conversationId,
        'requestId': requestId,
        'senderId': senderId,
        'delta': delta,
        'done': done,
        if (errorCode != null) 'errorCode': errorCode,
      };
}

/// `world.snapshot` 单帧居民数上限（与桥接 presence 的 32 一致）。
const int maxWorldResidentsPerSnapshot = 32;

/// R3/W2 室内帧（`home: true`）同屏居民上限：NFR-04「同屏 ≤8」。
const int maxWorldHomeResidentsPerSnapshot = 8;

/// `world.event` 的 `reason` 固定原因码长度上限（UTF-16 码元）。
const int maxWorldEventReasonLength = 64;

/// `world.snapshot.reason` 的固定原因码长度上限（与事件原因码一致）。
const int maxWorldSnapshotReasonLength = 64;

/// R3/W5 撤权/终止原因码（固定枚举，绝不带正文/路径/token）。
abstract final class WorldRevokeReason {
  /// 拜访正常结束（访客/主人请出）。
  static const String visitEnded = 'visit_ended';

  /// 拜访寻路/停留超时回自家。
  static const String visitTimedOut = 'visit_timed_out';

  /// 主人撤销室内邀请，由该邀请建立的室内拜访立即失效。
  static const String invitationRevoked = 'invitation_revoked';

  /// 宿主兜底发现订阅已无权（例如访问策略变化）；fail-closed 停止扇出。
  static const String accessRevoked = 'access_revoked';

  /// R3/W5：宿主重启，拜访由启动恢复结算（访客回安全点）。
  static const String hostRestart = 'host_restart';

  /// R3/W5：访客被拉黑（撤权立即终止拜访/订阅）。
  static const String blocked = 'blocked';
}

/// R3/W5 固定交互动作线值（`interactions` 请求/回执与桥接消息共用）。
abstract final class WorldInteractActions {
  static const String lightToggle = 'light.toggle';
  static const String seatSit = 'seat.sit';
  static const String seatStand = 'seat.stand';
  static const String itemPick = 'item.pick';
  static const String itemPlace = 'item.place';

  static const Set<String> all = {
    lightToggle,
    seatSit,
    seatStand,
    itemPick,
    itemPlace,
  };
}

/// R3/W5 快照对象种类（`world.snapshot.objects[].kind`）。
/// R3/W5 交互失败/拒绝稳定 reason（`/interactions` 400/403/409 body.reason；
/// 与宿主 `WorldInteractReason` 常量一一对应，供客户端按 reason 渲染而非猜文案）。
abstract final class WorldInteractReasons {
  static const seatOccupied = 'seat_occupied';
  static const itemHeld = 'item_held';
  static const objectInUse = 'object_in_use';
  static const wrongRoom = 'wrong_room';
  static const tooFar = 'too_far';
  static const outOfRoom = 'out_of_room';
  static const furnitureCollision = 'furniture_collision';
  static const doorZoneBlocked = 'door_zone_blocked';
  static const objectOverlap = 'object_overlap';
  static const noLanding = 'no_landing';
  static const alreadySeated = 'already_seated';
  static const notSeated = 'not_seated';
  static const notHolding = 'not_holding';
  static const claimExpired = 'claim_expired';
  static const commandReused = 'command_reused';
  static const staleObjectRevision = 'stale_object_revision';
  static const staleLayout = 'stale_layout';
  static const objectNotFound = 'object_not_found';
  static const hostAbsent = 'host_absent';
  static const actionNotSupported = 'action_not_supported';
  static const forbidden = 'forbidden';
  static const blocked = 'blocked';
  static const indoorRequiresInvitation = 'indoor_requires_invitation';
  static const slotNotFound = 'slot_not_found';
}

abstract final class WorldObjectKinds {
  static const String light = 'light';
  static const String seat = 'seat';
  static const String item = 'item';

  static const Set<String> all = {light, seat, item};
}

/// R3/W5 快照对象状态（`world.snapshot.objects[].state`）。
abstract final class WorldObjectStates {
  static const String available = 'available';
  static const String occupied = 'occupied';
  static const String on = 'on';
  static const String off = 'off';
  static const String placed = 'placed';
  static const String held = 'held';

  static const Set<String> all = {
    available,
    occupied,
    on,
    off,
    placed,
    held,
  };
}

/// R3/W5 对象事件/对象快照上限与字段长度。
const int maxWorldSnapshotObjects = 96;
const int maxWorldObjectIdLength = 64;
const int maxWorldClaimIdLength = 64;

/// R3/W5 `world.snapshot.objects[]` 的单对象字段白名单（严格 codec 校验）。
const Set<String> worldObjectFieldNames = {
  'objectId',
  'kind',
  'roomId',
  'revision',
  'state',
  'occupiedBySelf',
  'heldBySelf',
  'x',
  'z',
  'yaw',
};

/// 世界状态快照（宿主 → 客户端，v2.1 §5.6 多人实时动作同步）。
///
/// 语义：
/// * 每空间单调 `seq`，客户端 latest-wins；`epoch` 变化（宿主重启）整场景重置；
/// * `full=true` 为全量快照：不在 `residents` 里的居民从场景移除；
/// * `residents/doors/visits` 为领域对象数组，由客户端严格解析（与 `sync.chunk`
///   的 `messages` 同口径：信封层只校验数组结构，字段语义在消费端校验）；
/// * `tServer` 为服务端 UTC 毫秒，仅用于对账/日志，插值仍用客户端接收时刻；
/// * `home`（R3/W2 新增，可选，缺省 false）为室内帧：来自 enterHome/subscribeHome
///   的订阅，居民按同屏 ≤8 收敛；
/// * `frozen`/`frozenSince`（R3/W2 新增，可选）为宿主离线冻结标记：位置不再推进，
///   `frozenSince` 是冻结起始 UTC 毫秒；恢复在线后的帧 `frozen=false`；
/// * `revoked`/`reason`（R3/W2 新增，可选）为撤权终止帧：`full=true` 且
///   residents/doors/visits 为空，客户端据此立即清内景并停止该空间帧；此后不再
///   有该订阅的帧。`reason` 取 [WorldRevokeReason] 的固定原因码（≤64）。
/// * `objects`（R3/W5 新增，可选）：交互物全量（≤96；`{objectId, kind, roomId,
///   revision, state, occupiedBySelf?, heldBySelf?, x?, z?, yaw?}`），**不含占用者
///   身份**；`occupiedBySelf`/`heldBySelf` 按观看者计算。`revoked=true` 帧必须
///   不带 `objects`。
/// * `generation`（R3/W5 新增，可选）：每空间恢复代次（宿主启动恢复 +1；与进程
///   `epoch` 正交，`epoch` 变重置整场景，`generation` 变以恢复快照重建对象）。
class WorldSnapshotFrame extends Frame {
  const WorldSnapshotFrame({
    required super.id,
    required super.at,
    required this.spaceId,
    required this.epoch,
    required this.seq,
    required this.tServer,
    required this.residents,
    this.full = true,
    this.doors = const <Map<String, Object?>>[],
    this.visits = const <Map<String, Object?>>[],
    this.home = false,
    this.frozen = false,
    this.frozenSince,
    this.revoked = false,
    this.reason,
    this.objects = const <Map<String, Object?>>[],
    this.generation,
  });

  final String spaceId;
  final String epoch;
  final int seq;
  final int tServer;
  final bool full;
  final List<Map<String, Object?>> residents;
  final List<Map<String, Object?>> doors;
  final List<Map<String, Object?>> visits;

  /// R3/W5：交互物全量（≤96；不含占用者身份；revoked 帧必须为空/不携带）。
  final List<Map<String, Object?>> objects;

  /// R3/W5：每空间恢复代次（可选；旧发送方缺省）。
  final int? generation;

  /// R3/W2：室内帧（enterHome/subscribeHome 订阅）。
  final bool home;

  /// R3/W2：宿主离线、位置冻结。
  final bool frozen;

  /// R3/W2：冻结起始 UTC 毫秒；随 [frozen] 携带。
  final int? frozenSince;

  /// R3/W2：撤权终止帧（空内景，订阅随即停止）。
  final bool revoked;

  /// R3/W2：撤权原因码（[WorldRevokeReason]），仅随 [revoked] 携带。
  final String? reason;

  @override
  FrameType get type => FrameType.worldSnapshot;

  @override
  Map<String, Object?> payload() => {
        'spaceId': spaceId,
        'epoch': epoch,
        'seq': seq,
        'tServer': tServer,
        'full': full,
        'residents': residents,
        'doors': doors,
        'visits': visits,
        if (home) 'home': true,
        if (frozen) 'frozen': true,
        if (frozenSince != null) 'frozenSince': frozenSince,
        if (revoked) 'revoked': true,
        if (reason != null) 'reason': reason,
        if (!revoked) 'objects': objects,
        if (generation != null) 'generation': generation,
      };
}

/// 世界离散事件（宿主 → 客户端，v2.1 §5.6）。
///
/// `world.event` 的 `kind` 取固定枚举（`visit.*`/`door.*`/`action`，R3/W5 追加
/// `seat.occupied`/`seat.released`/`object.changed`）；`eventId` 全局唯一供去重；
/// `reason` 只放固定原因码，绝不带正文/路径/token。事件是表现提示，状态以快照收敛。
/// `epoch`（R3/W2 新增，可选）是宿主进程标识：`eventId` 含 epoch，客户端据
/// epoch 变化重置去重表（宿主重启后不复用旧事件身份）。
/// R3/W5 追加可选 `objectId`/`objectRevision`/`claimId`（对象事件；`actorId` 脱敏
/// 为 spaceId，不向非特权观看者暴露占用者身份）。
class WorldEventFrame extends Frame {
  const WorldEventFrame({
    required super.id,
    required super.at,
    required this.spaceId,
    required this.seq,
    required this.eventId,
    required this.kind,
    required this.actorId,
    this.targetId,
    this.visitId,
    this.doorId,
    this.reason,
    this.epoch,
    this.objectId,
    this.objectRevision,
    this.claimId,
  });

  final String spaceId;
  final int seq;
  final String eventId;
  final String kind;
  final String actorId;
  final String? targetId;
  final String? visitId;
  final String? doorId;
  final String? reason;

  /// R3/W2：宿主 epoch；旧宿主/旧实现缺省为 null。
  final String? epoch;

  /// R3/W5：对象事件关联的交互物 id / 对象版本 / claim id（可选）。
  final String? objectId;
  final int? objectRevision;
  final String? claimId;

  @override
  FrameType get type => FrameType.worldEvent;

  @override
  Map<String, Object?> payload() => {
        'spaceId': spaceId,
        'seq': seq,
        'eventId': eventId,
        'kind': kind,
        'actorId': actorId,
        if (targetId != null) 'targetId': targetId,
        if (visitId != null) 'visitId': visitId,
        if (doorId != null) 'doorId': doorId,
        if (reason != null) 'reason': reason,
        if (epoch != null) 'epoch': epoch,
        if (objectId != null) 'objectId': objectId,
        if (objectRevision != null) 'objectRevision': objectRevision,
        if (claimId != null) 'claimId': claimId,
      };
}

/// 便于构造：把领域失败转成错误帧（错误码映射集中在 `error_codes.dart`）。
ErrorFrame errorFrameFrom(
  Failure failure, {
  required String id,
  required DateTime at,
}) =>
    ErrorFrame(
      id: id,
      at: at,
      code: ErrorCode.fromFailure(failure.code).wire,
    );
