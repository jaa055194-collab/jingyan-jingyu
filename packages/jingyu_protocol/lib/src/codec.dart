/// 严格编解码。
///
/// 原则：**解析失败一律返回 Err**，绝不返回"尽力而为"的半成品。
/// 宽松解析是把串数据缺陷放进系统的常见入口，这里不接受。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import 'frames.dart';

/// 把帧编码成 JSON 文本。
String encodeFrame(Frame frame) => jsonEncode(frame.toEnvelope());

/// 从 JSON 文本解码帧。
Result<Frame> decodeFrame(String raw) {
  final Object? parsed;
  try {
    parsed = jsonDecode(raw);
  } on FormatException catch (error) {
    return err<Frame>(FailureCode.invalidArgument, 'JSON 解析失败：${error.message}');
  }
  if (parsed is! Map<String, Object?>) {
    return err<Frame>(FailureCode.invalidArgument, '帧必须是 JSON 对象');
  }
  return decodeFrameMap(parsed);
}

/// 从已解析的 Map 解码帧。
Result<Frame> decodeFrameMap(Map<String, Object?> map) {
  final version = map['v'];
  if (version is! int) {
    return err<Frame>(FailureCode.invalidArgument, '缺少协议版本 v');
  }
  if (version != protocolVersion) {
    return err<Frame>(
      FailureCode.invalidArgument,
      '不支持的协议版本 $version（当前 $protocolVersion）',
    );
  }

  final id = _requireString(map, 'id');
  final atRaw = _requireString(map, 'at');
  final typeRaw = _requireString(map, 'type');
  final payloadRaw = map['payload'];

  if (id is Err<String>) return Err<Frame>(id.failure);
  if (atRaw is Err<String>) return Err<Frame>(atRaw.failure);
  if (typeRaw is Err<String>) return Err<Frame>(typeRaw.failure);
  if (payloadRaw != null && payloadRaw is! Map) {
    return err<Frame>(FailureCode.invalidArgument, 'payload 必须是对象');
  }

  final type = FrameType.tryParse(typeRaw.value);
  if (type == null) {
    return err<Frame>(FailureCode.invalidArgument, '未知帧类型 ${typeRaw.value}');
  }

  final at = DateTime.tryParse(atRaw.value);
  if (at == null) {
    return err<Frame>(FailureCode.invalidArgument, 'at 不是合法时间');
  }

  final payload = <String, Object?>{
    ...?(payloadRaw as Map<String, Object?>?),
  };

  return switch (type) {
    FrameType.hello => _decodeHello(id: id.value, at: at, payload: payload),
    FrameType.ready => _decodeReady(id: id.value, at: at, payload: payload),
    FrameType.ping => Ok<Frame>(PingFrame(id: id.value, at: at)),
    FrameType.pong => Ok<Frame>(PongFrame(id: id.value, at: at)),
    FrameType.sendMessage =>
      _decodeSendMessage(id: id.value, at: at, payload: payload),
    FrameType.messageEvent =>
      _decodeMessageEvent(id: id.value, at: at, payload: payload),
    FrameType.messageRevision => _decodeMessageRevision(
      id: id.value,
      at: at,
      payload: payload,
    ),
    FrameType.messageRead =>
      _decodeMessageRead(id: id.value, at: at, payload: payload),
    FrameType.ack => _decodeAck(id: id.value, at: at, payload: payload),
    FrameType.syncRequest =>
      _decodeSyncRequest(id: id.value, at: at, payload: payload),
    FrameType.syncChunk => _decodeSyncChunk(id: id.value, at: at, payload: payload),
    FrameType.error => _decodeError(id: id.value, at: at, payload: payload),
    FrameType.aiReplyDelta =>
      _decodeAiReplyDelta(id: id.value, at: at, payload: payload),
    FrameType.worldSnapshot =>
      _decodeWorldSnapshot(id: id.value, at: at, payload: payload),
    FrameType.worldEvent =>
      _decodeWorldEvent(id: id.value, at: at, payload: payload),
  };
}

Result<String> _requireString(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is String && value.isNotEmpty) return Ok<String>(value);
  return err<String>(FailureCode.invalidArgument, '字段 $key 缺失或不是字符串');
}

Result<T> _requireField<T>(
  Map<String, Object?> payload,
  String key,
  Result<T> Function(Object? value) parse,
) {
  if (!payload.containsKey(key)) {
    return err<T>(FailureCode.invalidArgument, '载荷缺少字段 $key');
  }
  return parse(payload[key]);
}

Result<String> _asString(Object? value, String key) {
  if (value is String) return Ok<String>(value);
  return err<String>(FailureCode.invalidArgument, '字段 $key 必须是字符串');
}

Result<int> _asInt(Object? value, String key) {
  if (value is int) return Ok<int>(value);
  if (value is double && value.isFinite && value == value.roundToDouble()) {
    return Ok<int>(value.toInt());
  }
  return err<int>(FailureCode.invalidArgument, '字段 $key 必须是整数');
}

Result<bool> _asBool(Object? value, String key) {
  if (value is bool) return Ok<bool>(value);
  return err<bool>(FailureCode.invalidArgument, '字段 $key 必须是布尔值');
}

Result<DateTime> _asTime(Object? value, String key) {
  if (value is String) {
    final parsed = DateTime.tryParse(value);
    if (parsed != null) return Ok<DateTime>(parsed);
  }
  return err<DateTime>(FailureCode.invalidArgument, '字段 $key 不是合法时间');
}

Result<Map<String, Object?>> _asMap(Object? value, String key) {
  if (value is Map<String, Object?>) return Ok<Map<String, Object?>>(value);
  if (value is Map) {
    return Ok<Map<String, Object?>>({...value.cast<String, Object?>()});
  }
  return err<Map<String, Object?>>(FailureCode.invalidArgument, '字段 $key 必须是对象');
}

Result<Frame> _decodeHello({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final deviceId = _requireField(payload, 'deviceId', (v) => _asString(v, 'deviceId'));
  final accountId =
      _requireField(payload, 'accountId', (v) => _asString(v, 'accountId'));
  if (deviceId is Err<String>) return Err<Frame>(deviceId.failure);
  if (accountId is Err<String>) return Err<Frame>(accountId.failure);

  final lastSeq = <String, int>{};
  final rawSeq = payload['lastSeq'];
  if (rawSeq != null) {
    final asMap = _asMap(rawSeq, 'lastSeq');
    if (asMap is Err<Map<String, Object?>>) return Err<Frame>(asMap.failure);
    for (final entry in asMap.value.entries) {
      final seq = _asInt(entry.value, 'lastSeq.${entry.key}');
      if (seq is Err<int>) return Err<Frame>(seq.failure);
      lastSeq[entry.key] = seq.value;
    }
  }

  return Ok<Frame>(HelloFrame(
    id: id,
    at: at,
    deviceId: deviceId.value,
    accountId: accountId.value,
    lastSeq: lastSeq,
  ));
}

Result<Frame> _decodeReady({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final serverTime =
      _requireField(payload, 'serverTime', (v) => _asTime(v, 'serverTime'));
  final hostVersion =
      _requireField(payload, 'hostVersion', (v) => _asString(v, 'hostVersion'));
  if (serverTime is Err<DateTime>) return Err<Frame>(serverTime.failure);
  if (hostVersion is Err<String>) return Err<Frame>(hostVersion.failure);
  return Ok<Frame>(ReadyFrame(
    id: id,
    at: at,
    serverTime: serverTime.value,
    hostVersion: hostVersion.value,
  ));
}

Result<Frame> _decodeSendMessage({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final conversationId = _requireField(
      payload, 'conversationId', (v) => _asString(v, 'conversationId'));
  final clientMsgId =
      _requireField(payload, 'clientMsgId', (v) => _asString(v, 'clientMsgId'));
  final kindRaw = _requireField(payload, 'kind', (v) => _asString(v, 'kind'));
  final body = _requireField(payload, 'body', (v) => _asMap(v, 'body'));

  if (conversationId is Err<String>) return Err<Frame>(conversationId.failure);
  if (clientMsgId is Err<String>) return Err<Frame>(clientMsgId.failure);
  if (kindRaw is Err<String>) return Err<Frame>(kindRaw.failure);
  if (body is Err<Map<String, Object?>>) return Err<Frame>(body.failure);

  final kind = MessageKind.tryParse(kindRaw.value);
  if (kind == null) {
    return err<Frame>(FailureCode.invalidArgument, '未知消息类型 ${kindRaw.value}');
  }
  if (clientMsgId.value.length > 64) {
    return err<Frame>(FailureCode.invalidArgument, 'clientMsgId 过长');
  }

  return Ok<Frame>(SendMessageFrame(
    id: id,
    at: at,
    conversationId: conversationId.value,
    clientMsgId: clientMsgId.value,
    kind: kind,
    body: body.value,
  ));
}

Result<Frame> _decodeMessageEvent({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final fields = _messageFields(payload);
  if (fields is Err<_MessageFields>) return Err<Frame>(fields.failure);
  final revision = payload.containsKey('revision')
      ? _asInt(payload['revision'], 'revision')
      : const Ok<int>(0);
  if (revision is Err<int>) return Err<Frame>(revision.failure);
  if (revision.value < 0) {
    return err<Frame>(FailureCode.invalidArgument, '字段 revision 不能为负');
  }
  final value = fields.value;
  return Ok<Frame>(MessageEventFrame(
    id: id,
    at: at,
    conversationId: value.conversationId,
    seq: value.seq,
    messageId: value.messageId,
    senderId: value.senderId,
    kind: value.kind,
    body: value.body,
    sentAt: value.sentAt,
    revision: revision.value,
  ));
}

/// 修订事件的载荷与消息事件同构，但必须带正的 [revision]。
Result<Frame> _decodeMessageRevision({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final fields = _messageFields(payload);
  if (fields is Err<_MessageFields>) return Err<Frame>(fields.failure);
  final revision = _requireField(payload, 'revision', (v) => _asInt(v, 'revision'));
  if (revision is Err<int>) return Err<Frame>(revision.failure);
  if (revision.value < 1) {
    return err<Frame>(FailureCode.invalidArgument, '字段 revision 必须为正');
  }
  final value = fields.value;
  return Ok<Frame>(MessageRevisionFrame(
    id: id,
    at: at,
    conversationId: value.conversationId,
    seq: value.seq,
    messageId: value.messageId,
    senderId: value.senderId,
    kind: value.kind,
    body: value.body,
    sentAt: value.sentAt,
    revision: revision.value,
  ));
}

/// 账号+会话合并已读上界事件：会话 id 非空，已读位点为非负整数。
Result<Frame> _decodeMessageRead({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final conversationId = _requireField(
    payload,
    'conversationId',
    (v) => _asString(v, 'conversationId'),
  );
  final accountReadSeq = _requireField(
    payload,
    'accountReadSeq',
    (v) => _asInt(v, 'accountReadSeq'),
  );
  if (conversationId is Err<String>) return Err<Frame>(conversationId.failure);
  if (accountReadSeq is Err<int>) return Err<Frame>(accountReadSeq.failure);
  if (conversationId.value.isEmpty) {
    return err<Frame>(FailureCode.invalidArgument, '字段 conversationId 不能为空');
  }
  if (accountReadSeq.value < 0) {
    return err<Frame>(FailureCode.invalidArgument, '字段 accountReadSeq 不能为负');
  }
  return Ok<Frame>(MessageReadFrame(
    id: id,
    at: at,
    conversationId: conversationId.value,
    accountReadSeq: accountReadSeq.value,
  ));
}

/// 消息事件与修订事件共用的字段解析。
Result<_MessageFields> _messageFields(Map<String, Object?> payload) {
  final conversationId = _requireField(
      payload, 'conversationId', (v) => _asString(v, 'conversationId'));
  final seq = _requireField(payload, 'seq', (v) => _asInt(v, 'seq'));
  final messageId =
      _requireField(payload, 'messageId', (v) => _asString(v, 'messageId'));
  final senderId =
      _requireField(payload, 'senderId', (v) => _asString(v, 'senderId'));
  final kindRaw = _requireField(payload, 'kind', (v) => _asString(v, 'kind'));
  final body = _requireField(payload, 'body', (v) => _asMap(v, 'body'));
  final sentAt = _requireField(payload, 'sentAt', (v) => _asTime(v, 'sentAt'));

  if (conversationId is Err<String>) {
    return Err<_MessageFields>(conversationId.failure);
  }
  if (seq is Err<int>) return Err<_MessageFields>(seq.failure);
  if (messageId is Err<String>) return Err<_MessageFields>(messageId.failure);
  if (senderId is Err<String>) return Err<_MessageFields>(senderId.failure);
  if (kindRaw is Err<String>) return Err<_MessageFields>(kindRaw.failure);
  if (body is Err<Map<String, Object?>>) {
    return Err<_MessageFields>(body.failure);
  }
  if (sentAt is Err<DateTime>) return Err<_MessageFields>(sentAt.failure);

  final kind = MessageKind.tryParse(kindRaw.value);
  if (kind == null) {
    return err<_MessageFields>(
      FailureCode.invalidArgument,
      '未知消息类型 ${kindRaw.value}',
    );
  }

  return Ok<_MessageFields>(_MessageFields(
    conversationId: conversationId.value,
    seq: seq.value,
    messageId: messageId.value,
    senderId: senderId.value,
    kind: kind,
    body: body.value,
    sentAt: sentAt.value,
  ));
}

class _MessageFields {
  const _MessageFields({
    required this.conversationId,
    required this.seq,
    required this.messageId,
    required this.senderId,
    required this.kind,
    required this.body,
    required this.sentAt,
  });

  final String conversationId;
  final int seq;
  final String messageId;
  final String senderId;
  final MessageKind kind;
  final Map<String, Object?> body;
  final DateTime sentAt;
}

Result<Frame> _decodeAck({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final conversationId = _requireField(
      payload, 'conversationId', (v) => _asString(v, 'conversationId'));
  final seq = _requireField(payload, 'seq', (v) => _asInt(v, 'seq'));
  if (conversationId is Err<String>) return Err<Frame>(conversationId.failure);
  if (seq is Err<int>) return Err<Frame>(seq.failure);
  return Ok<Frame>(AckFrame(
    id: id,
    at: at,
    conversationId: conversationId.value,
    seq: seq.value,
  ));
}

Result<Frame> _decodeSyncRequest({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final conversationId = _requireField(
      payload, 'conversationId', (v) => _asString(v, 'conversationId'));
  final afterSeq = _requireField(payload, 'afterSeq', (v) => _asInt(v, 'afterSeq'));
  final limit = payload.containsKey('limit')
      ? _asInt(payload['limit'], 'limit')
      : const Ok<int>(200);

  if (conversationId is Err<String>) return Err<Frame>(conversationId.failure);
  if (afterSeq is Err<int>) return Err<Frame>(afterSeq.failure);
  if (limit is Err<int>) return Err<Frame>(limit.failure);
  if (limit.value <= 0 || limit.value > 1000) {
    return err<Frame>(FailureCode.invalidArgument, 'limit 必须在 1–1000');
  }

  return Ok<Frame>(SyncRequestFrame(
    id: id,
    at: at,
    conversationId: conversationId.value,
    afterSeq: afterSeq.value,
    limit: limit.value,
  ));
}

Result<Frame> _decodeSyncChunk({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final conversationId = _requireField(
      payload, 'conversationId', (v) => _asString(v, 'conversationId'));
  final hasMore = _requireField(payload, 'hasMore', (v) => _asBool(v, 'hasMore'));
  if (conversationId is Err<String>) return Err<Frame>(conversationId.failure);
  if (hasMore is Err<bool>) return Err<Frame>(hasMore.failure);

  final rawMessages = payload['messages'];
  if (rawMessages is! List) {
    return err<Frame>(FailureCode.invalidArgument, '字段 messages 必须是数组');
  }
  final messages = <Map<String, Object?>>[];
  for (var index = 0; index < rawMessages.length; index++) {
    final item = _asMap(rawMessages[index], 'messages[$index]');
    if (item is Err<Map<String, Object?>>) return Err<Frame>(item.failure);
    messages.add(item.value);
  }

  return Ok<Frame>(SyncChunkFrame(
    id: id,
    at: at,
    conversationId: conversationId.value,
    messages: messages,
    hasMore: hasMore.value,
  ));
}

Result<Frame> _decodeError({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final code = _requireField(payload, 'code', (v) => _asString(v, 'code'));
  if (code is Err<String>) return Err<Frame>(code.failure);
  final requestIdRaw = payload['requestId'];
  String? requestId;
  if (requestIdRaw != null) {
    final parsed = _asString(requestIdRaw, 'requestId');
    if (parsed is Err<String>) return Err<Frame>(parsed.failure);
    requestId = parsed.value;
  }
  return Ok<Frame>(ErrorFrame(
    id: id,
    at: at,
    code: code.value,
    requestId: requestId,
  ));
}

Result<Frame> _decodeAiReplyDelta({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final conversationId = _requireField(
      payload, 'conversationId', (v) => _asString(v, 'conversationId'));
  final requestId =
      _requireField(payload, 'requestId', (v) => _asString(v, 'requestId'));
  final senderId =
      _requireField(payload, 'senderId', (v) => _asString(v, 'senderId'));
  final delta = _requireField(payload, 'delta', (v) => _asString(v, 'delta'));
  final done = _requireField(payload, 'done', (v) => _asBool(v, 'done'));

  if (conversationId is Err<String>) return Err<Frame>(conversationId.failure);
  if (requestId is Err<String>) return Err<Frame>(requestId.failure);
  if (senderId is Err<String>) return Err<Frame>(senderId.failure);
  if (delta is Err<String>) return Err<Frame>(delta.failure);
  if (done is Err<bool>) return Err<Frame>(done.failure);

  // errorCode 可缺省或显式为 null；出现但不是字符串一律失败。
  final errorCodeRaw = payload['errorCode'];
  String? errorCode;
  if (errorCodeRaw != null) {
    final parsed = _asString(errorCodeRaw, 'errorCode');
    if (parsed is Err<String>) return Err<Frame>(parsed.failure);
    errorCode = parsed.value;
  }

  if (delta.value.length > maxAiReplyDeltaLength) {
    return err<Frame>(FailureCode.invalidArgument, 'delta 超过长度上限');
  }
  if (requestId.value.length > maxAiReplyRequestIdLength) {
    return err<Frame>(FailureCode.invalidArgument, 'requestId 超过长度上限');
  }
  if (errorCode != null && errorCode.length > maxAiReplyErrorCodeLength) {
    return err<Frame>(FailureCode.invalidArgument, 'errorCode 超过长度上限');
  }

  return Ok<Frame>(AiReplyDeltaFrame(
    id: id,
    at: at,
    conversationId: conversationId.value,
    requestId: requestId.value,
    senderId: senderId.value,
    delta: delta.value,
    done: done.value,
    errorCode: errorCode,
  ));
}

Result<List<Map<String, Object?>>> _asMapList(Object? value, String key) {
  if (value is! List) {
    return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument, '字段 $key 必须是数组');
  }
  final out = <Map<String, Object?>>[];
  for (var index = 0; index < value.length; index++) {
    final item = _asMap(value[index], '$key[$index]');
    if (item is Err<Map<String, Object?>>) {
      return Err<List<Map<String, Object?>>>(item.failure);
    }
    out.add(item.value);
  }
  return Ok<List<Map<String, Object?>>>(out);
}

final RegExp _worldObjectIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');

/// R3/W5 `world.snapshot.objects[]` 严格校验（字段白名单 + 上限 + 形状约束）。
Result<List<Map<String, Object?>>> _decodeWorldObjects(Object? value) {
  if (value is! List) {
    return err<List<Map<String, Object?>>>(
      FailureCode.invalidArgument,
      'objects 必须是数组',
    );
  }
  if (value.length > maxWorldSnapshotObjects) {
    return err<List<Map<String, Object?>>>(
      FailureCode.invalidArgument,
      'objects 超过单帧上限',
    );
  }
  final out = <Map<String, Object?>>[];
  for (var i = 0; i < value.length; i++) {
    final raw = value[i];
    if (raw is! Map) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i] 必须是对象',
      );
    }
    final map = raw.cast<String, Object?>();
    for (final key in map.keys) {
      if (!worldObjectFieldNames.contains(key)) {
        return err<List<Map<String, Object?>>>(
          FailureCode.invalidArgument,
          'objects[$i] 含未知字段 $key',
        );
      }
    }
    final objectId = map['objectId'];
    final kind = map['kind'];
    final roomId = map['roomId'];
    final revision = map['revision'];
    final state = map['state'];
    if (objectId is! String || !_worldObjectIdPattern.hasMatch(objectId)) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i].objectId 非法',
      );
    }
    if (kind is! String || !WorldObjectKinds.all.contains(kind)) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i].kind 非法',
      );
    }
    if (roomId is! String ||
        roomId.isEmpty ||
        roomId.length > 64 ||
        roomId.codeUnits.any((u) => u < 0x20 || u == 0x7f)) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i].roomId 非法',
      );
    }
    if (revision is! int || revision < 0) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i].revision 必须是非负整数',
      );
    }
    if (state is! String || !WorldObjectStates.all.contains(state)) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i].state 非法',
      );
    }
    final occupiedBySelf = map['occupiedBySelf'];
    final heldBySelf = map['heldBySelf'];
    if (occupiedBySelf != null && occupiedBySelf is! bool) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i].occupiedBySelf 必须是布尔',
      );
    }
    if (heldBySelf != null && heldBySelf is! bool) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i].heldBySelf 必须是布尔',
      );
    }
    if (occupiedBySelf == true && state != WorldObjectStates.occupied) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i].occupiedBySelf 需要 state=occupied',
      );
    }
    if (heldBySelf == true && state != WorldObjectStates.held) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i].heldBySelf 需要 state=held',
      );
    }
    final hasX = map.containsKey('x');
    final hasZ = map.containsKey('z');
    final hasYaw = map.containsKey('yaw');
    if (hasX != hasZ) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i] 的 x/z 必须成对出现',
      );
    }
    if (kind == WorldObjectKinds.light && (hasX || hasYaw)) {
      return err<List<Map<String, Object?>>>(
        FailureCode.invalidArgument,
        'objects[$i] 灯对象不得携带坐标',
      );
    }
    for (final key in const ['x', 'z', 'yaw']) {
      if (!map.containsKey(key)) continue;
      final v = map[key];
      if (v is! num || !v.isFinite) {
        return err<List<Map<String, Object?>>>(
          FailureCode.invalidArgument,
          'objects[$i].$key 必须是有限数值',
        );
      }
    }
    out.add(map);
  }
  return Ok<List<Map<String, Object?>>>(out);
}

Result<Frame> _decodeWorldSnapshot({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final spaceId = _requireField(payload, 'spaceId', (v) => _asString(v, 'spaceId'));
  final epoch = _requireField(payload, 'epoch', (v) => _asString(v, 'epoch'));
  final seq = _requireField(payload, 'seq', (v) => _asInt(v, 'seq'));
  final tServer = _requireField(payload, 'tServer', (v) => _asInt(v, 'tServer'));
  if (spaceId is Err<String>) return Err<Frame>(spaceId.failure);
  if (epoch is Err<String>) return Err<Frame>(epoch.failure);
  if (seq is Err<int>) return Err<Frame>(seq.failure);
  if (tServer is Err<int>) return Err<Frame>(tServer.failure);

  final full = payload.containsKey('full')
      ? _asBool(payload['full'], 'full')
      : const Ok<bool>(true);
  if (full is Err<bool>) return Err<Frame>(full.failure);

  final residents =
      _requireField(payload, 'residents', (v) => _asMapList(v, 'residents'));
  if (residents is Err<List<Map<String, Object?>>>) {
    return Err<Frame>(residents.failure);
  }
  if (residents.value.length > maxWorldResidentsPerSnapshot) {
    return err<Frame>(FailureCode.invalidArgument, 'residents 超过单帧上限');
  }
  final doors = payload.containsKey('doors')
      ? _asMapList(payload['doors'], 'doors')
      : const Ok<List<Map<String, Object?>>>(<Map<String, Object?>>[]);
  if (doors is Err<List<Map<String, Object?>>>) return Err<Frame>(doors.failure);
  final visits = payload.containsKey('visits')
      ? _asMapList(payload['visits'], 'visits')
      : const Ok<List<Map<String, Object?>>>(<Map<String, Object?>>[]);
  if (visits is Err<List<Map<String, Object?>>>) return Err<Frame>(visits.failure);

  // R3/W5 仅追加可选字段：objects（≤96，字段白名单）与 generation（非负整数）。
  final objects = payload.containsKey('objects')
      ? _decodeWorldObjects(payload['objects'])
      : const Ok<List<Map<String, Object?>>>(<Map<String, Object?>>[]);
  if (objects is Err<List<Map<String, Object?>>>) {
    return Err<Frame>(objects.failure);
  }
  int? generation;
  final rawGeneration = payload['generation'];
  if (rawGeneration != null) {
    if (rawGeneration is! int || rawGeneration < 0) {
      return err<Frame>(FailureCode.invalidArgument, 'generation 必须是非负整数');
    }
    generation = rawGeneration;
  }

  // R3/W2 仅追加可选字段：旧发送方缺省 => 默认值；类型/取值非法整帧拒绝。
  final home = payload.containsKey('home')
      ? _asBool(payload['home'], 'home')
      : const Ok<bool>(false);
  if (home is Err<bool>) return Err<Frame>(home.failure);
  final frozen = payload.containsKey('frozen')
      ? _asBool(payload['frozen'], 'frozen')
      : const Ok<bool>(false);
  if (frozen is Err<bool>) return Err<Frame>(frozen.failure);
  final revoked = payload.containsKey('revoked')
      ? _asBool(payload['revoked'], 'revoked')
      : const Ok<bool>(false);
  if (revoked is Err<bool>) return Err<Frame>(revoked.failure);
  int? frozenSince;
  final rawFrozenSince = payload['frozenSince'];
  if (rawFrozenSince != null) {
    final parsed = _asInt(rawFrozenSince, 'frozenSince');
    if (parsed is Err<int>) return Err<Frame>(parsed.failure);
    if (parsed.value < 0) {
      return err<Frame>(FailureCode.invalidArgument, 'frozenSince 必须非负');
    }
    if (!frozen.value) {
      return err<Frame>(FailureCode.invalidArgument, 'frozenSince 需要 frozen=true');
    }
    frozenSince = parsed.value;
  }
  String? reason;
  final rawReason = payload['reason'];
  if (rawReason != null) {
    final parsed = _asString(rawReason, 'reason');
    if (parsed is Err<String>) return Err<Frame>(parsed.failure);
    if (parsed.value.length > maxWorldSnapshotReasonLength) {
      return err<Frame>(FailureCode.invalidArgument, 'reason 超过长度上限');
    }
    if (!revoked.value) {
      return err<Frame>(FailureCode.invalidArgument, 'reason 需要 revoked=true');
    }
    reason = parsed.value;
  }
  // R3/W2 形状约束（纵深防御）：室内帧居民 ≤8；撤权终止帧必须 full 且空内景。
  if (home.value &&
      residents.value.length > maxWorldHomeResidentsPerSnapshot) {
    return err<Frame>(FailureCode.invalidArgument, '室内帧 residents 超过同屏上限');
  }
  if (revoked.value &&
      (!full.value ||
          residents.value.isNotEmpty ||
          doors.value.isNotEmpty ||
          visits.value.isNotEmpty)) {
    return err<Frame>(
      FailureCode.invalidArgument,
      'revoked 终止帧必须 full=true 且 residents/doors/visits 为空',
    );
  }
  if (revoked.value && payload.containsKey('objects')) {
    return err<Frame>(
      FailureCode.invalidArgument,
      'revoked 终止帧不得携带 objects',
    );
  }

  return Ok<Frame>(WorldSnapshotFrame(
    id: id,
    at: at,
    spaceId: spaceId.value,
    epoch: epoch.value,
    seq: seq.value,
    tServer: tServer.value,
    full: full.value,
    residents: residents.value,
    doors: doors.value,
    visits: visits.value,
    home: home.value,
    frozen: frozen.value,
    frozenSince: frozenSince,
    revoked: revoked.value,
    reason: reason,
    objects: objects.value,
    generation: generation,
  ));
}

Result<Frame> _decodeWorldEvent({
  required String id,
  required DateTime at,
  required Map<String, Object?> payload,
}) {
  final spaceId = _requireField(payload, 'spaceId', (v) => _asString(v, 'spaceId'));
  final seq = _requireField(payload, 'seq', (v) => _asInt(v, 'seq'));
  final eventId = _requireField(payload, 'eventId', (v) => _asString(v, 'eventId'));
  final kind = _requireField(payload, 'kind', (v) => _asString(v, 'kind'));
  final actorId = _requireField(payload, 'actorId', (v) => _asString(v, 'actorId'));
  if (spaceId is Err<String>) return Err<Frame>(spaceId.failure);
  if (seq is Err<int>) return Err<Frame>(seq.failure);
  if (eventId is Err<String>) return Err<Frame>(eventId.failure);
  if (kind is Err<String>) return Err<Frame>(kind.failure);
  if (actorId is Err<String>) return Err<Frame>(actorId.failure);

  String? optionalString(String key) {
    final raw = payload[key];
    if (raw == null) return null;
    if (raw is! String) throw FormatException('字段 $key 必须是字符串');
    return raw;
  }

  final String? targetId;
  final String? visitId;
  final String? doorId;
  final String? reason;
  final String? epoch;
  final String? objectId;
  final String? claimId;
  int? objectRevision;
  try {
    targetId = optionalString('targetId');
    visitId = optionalString('visitId');
    doorId = optionalString('doorId');
    reason = optionalString('reason');
    epoch = optionalString('epoch');
    objectId = optionalString('objectId');
    claimId = optionalString('claimId');
  } on FormatException catch (error) {
    return err<Frame>(FailureCode.invalidArgument, error.message);
  }
  if (reason != null && reason.length > maxWorldEventReasonLength) {
    return err<Frame>(FailureCode.invalidArgument, 'reason 超过长度上限');
  }
  if (epoch != null && (epoch.isEmpty || epoch.length > 64)) {
    return err<Frame>(FailureCode.invalidArgument, 'epoch 长度非法');
  }
  if (kind.value.isEmpty || kind.value.length > 64) {
    return err<Frame>(FailureCode.invalidArgument, 'kind 长度非法');
  }
  // R3/W5：对象事件可选字段严格校验（objectId/claimId 长度与字符集；revision 非负）。
  if (objectId != null &&
      (objectId.isEmpty ||
          objectId.length > maxWorldObjectIdLength ||
          !_worldObjectIdPattern.hasMatch(objectId))) {
    return err<Frame>(FailureCode.invalidArgument, 'objectId 非法');
  }
  if (claimId != null &&
      (claimId.isEmpty ||
          claimId.length > maxWorldClaimIdLength ||
          claimId.codeUnits.any((u) => u < 0x20 || u == 0x7f))) {
    return err<Frame>(FailureCode.invalidArgument, 'claimId 非法');
  }
  final rawObjectRevision = payload['objectRevision'];
  if (rawObjectRevision != null) {
    if (rawObjectRevision is! int || rawObjectRevision < 0) {
      return err<Frame>(
        FailureCode.invalidArgument,
        'objectRevision 必须是非负整数',
      );
    }
    objectRevision = rawObjectRevision;
  }
  const objectEventKinds = {
    'seat.occupied',
    'seat.released',
    'object.changed',
  };
  if (objectEventKinds.contains(kind.value) &&
      (objectId == null || objectRevision == null)) {
    return err<Frame>(
      FailureCode.invalidArgument,
      '对象事件需要 objectId 与 objectRevision',
    );
  }

  return Ok<Frame>(WorldEventFrame(
    id: id,
    at: at,
    spaceId: spaceId.value,
    seq: seq.value,
    eventId: eventId.value,
    kind: kind.value,
    actorId: actorId.value,
    targetId: targetId,
    visitId: visitId,
    doorId: doorId,
    reason: reason,
    epoch: epoch,
    objectId: objectId,
    objectRevision: objectRevision,
    claimId: claimId,
  ));
}
