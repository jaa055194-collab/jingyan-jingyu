/// 客户端 1v1 通话生命周期 REST（阶段七，FR-32）。
///
/// 只消费宿主既有写/读路由：
/// * `POST Routes.voiceCalls`（创建，body `{callId, aiId}`）；
/// * `GET Routes.voiceCall`（按 callId 读取状态快照）；
/// * `POST Routes.voiceCallAnswer` / `voiceCallEnd` / `voiceCallInterrupt`（空 body）。
///
/// DTO 严格解析且只含元数据（无音频、无转写正文、无厂商信息）；401 续期
/// 沿用 [HostConnection] 的既有语义，不新增重试。实时媒体走
/// [VoiceCallStream]，本文件只把两者绑成页面可注入的 [VoiceCallHost]。
library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'voice_call_stream.dart';

/// 通话状态（宿主状态机）。
enum VoiceCallState {
  /// 响铃中（未接）。
  ringing,

  /// 已接通。
  active,

  /// 30s 未接转未接来电。
  missed,

  /// 已结束。
  ended;

  /// 解析宿主状态串；未知值返回 null（调用方按无效响应处理）。
  static VoiceCallState? tryParse(String raw) {
    for (final value in VoiceCallState.values) {
      if (value.name == raw) return value;
    }
    return null;
  }

  /// 是否还在进行（响铃或已接通）。
  bool get live => this == ringing || this == active;
}

/// 一通通话的元数据快照（严格 DTO；无音频/正文）。
class VoiceCallSnapshot {
  const VoiceCallSnapshot._({
    required this.callId,
    required this.aiId,
    required this.peerAccountId,
    required this.state,
    required this.startedAt,
    required this.answeredAt,
    required this.endedAt,
  });

  final String callId;
  final String aiId;
  final String peerAccountId;
  final VoiceCallState state;
  final DateTime startedAt;
  final DateTime? answeredAt;
  final DateTime? endedAt;

  static const Set<String> _requiredKeys = {
    'callId',
    'aiId',
    'peerAccountId',
    'state',
    'startedAt',
  };
  static const Set<String> _optionalKeys = {'answeredAt', 'endedAt'};

  /// 严格解析；任何缺失、越界或多余字段都抛 [FormatException]。
  factory VoiceCallSnapshot.fromJson(Map<String, Object?> json) {
    try {
      if (json.keys.any(
            (key) =>
                !_requiredKeys.contains(key) && !_optionalKeys.contains(key),
          ) ||
          _requiredKeys.any((key) => !json.containsKey(key))) {
        throw const FormatException();
      }
      final callId = json['callId'];
      final aiId = json['aiId'];
      final peer = json['peerAccountId'];
      final rawState = json['state'];
      final startedAt = DateTime.tryParse(json['startedAt'] as String? ?? '');
      if (callId is! String ||
          aiId is! String ||
          peer is! String ||
          rawState is! String ||
          startedAt == null) {
        throw const FormatException();
      }
      final state = VoiceCallState.tryParse(rawState);
      if (state == null) throw const FormatException();
      validateId(callId, kind: 'call');
      AiId.parse(aiId);
      validateId(peer, kind: 'account');
      return VoiceCallSnapshot._(
        callId: callId,
        aiId: aiId,
        peerAccountId: peer,
        state: state,
        startedAt: startedAt.toUtc(),
        answeredAt: _optionalTime(json, 'answeredAt'),
        endedAt: _optionalTime(json, 'endedAt'),
      );
    } on FormatException {
      throw const FormatException('通话状态响应无效');
    }
  }

  static DateTime? _optionalTime(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value == null) return null;
    final parsed = DateTime.tryParse(value as String? ?? '');
    if (parsed == null) throw const FormatException();
    return parsed.toUtc();
  }

  /// 通话时长：接听前按 0 计，结束后用 endedAt，进行中用 [now]。
  Duration durationUntil(DateTime now) {
    final start = answeredAt ?? startedAt;
    final end = endedAt ?? now;
    final span = end.difference(start);
    return span.isNegative ? Duration.zero : span;
  }
}

/// 打断结果（宿主 `InterruptionOutcome` 的严格映射）。
class VoiceCallInterruption {
  const VoiceCallInterruption({
    required this.llmCancelled,
    required this.ttsQueueEmpty,
    required this.playbackStopped,
    required this.truncated,
    required this.marker,
  });

  final bool llmCancelled;
  final bool ttsQueueEmpty;
  final bool playbackStopped;
  final bool truncated;
  final String marker;

  /// 三项清理是否都完成（取消 LLM、清 TTS 队列、停播）。
  bool get clean => llmCancelled && ttsQueueEmpty && playbackStopped;

  static const Set<String> _keys = {
    'llmCancelled',
    'ttsQueueEmpty',
    'playbackStopped',
    'truncated',
    'marker',
  };

  /// 严格解析；任何缺失/多余字段或类型不符都抛 [FormatException]。
  factory VoiceCallInterruption.fromJson(Map<String, Object?> json) {
    try {
      if (json.length != _keys.length ||
          json.keys.any((key) => !_keys.contains(key))) {
        throw const FormatException();
      }
      final llmCancelled = json['llmCancelled'];
      final ttsQueueEmpty = json['ttsQueueEmpty'];
      final playbackStopped = json['playbackStopped'];
      final truncated = json['truncated'];
      final marker = json['marker'];
      if (llmCancelled is! bool ||
          ttsQueueEmpty is! bool ||
          playbackStopped is! bool ||
          truncated is! bool ||
          marker is! String ||
          marker.isEmpty ||
          marker.length > 64) {
        throw const FormatException();
      }
      return VoiceCallInterruption(
        llmCancelled: llmCancelled,
        ttsQueueEmpty: ttsQueueEmpty,
        playbackStopped: playbackStopped,
        truncated: truncated,
        marker: marker,
      );
    } on FormatException {
      throw const FormatException('打断结果响应无效');
    }
  }
}

/// 1v1 通话生命周期 REST 适配器。
///
/// 只做“发起/读取/接听/结束/打断”，不创建 WebSocket、不播放声音、
/// 不写消息历史。
class VoiceCallMediaApi {
  VoiceCallMediaApi(this.connection);

  final HostConnection connection;

  /// 创建通话（callId 幂等；重复创建同一 id 返回同一通话）。
  Future<VoiceCallSnapshot> createCall({
    required String callId,
    required String aiId,
  }) async {
    final String id;
    final String ai;
    try {
      id = validateId(callId, kind: 'call');
      ai = AiId.parse(aiId).value;
    } on FormatException {
      throw const FormatException('通话参数无效');
    }
    return _call(
      'POST',
      Routes.voiceCalls,
      body: {'callId': id, 'aiId': ai},
    );
  }

  /// 读取一通通话的状态快照。
  Future<VoiceCallSnapshot> readCall(String callId) async =>
      _call('GET', _callPath(Routes.voiceCall, callId));

  /// 接听（ringing → active；30s 未接返回 conflict）。
  Future<VoiceCallSnapshot> answerCall(String callId) async =>
      _call('POST', _callPath(Routes.voiceCallAnswer, callId));

  /// 结束（幂等：已结束再次结束返回当前快照）。
  Future<VoiceCallSnapshot> endCall(String callId) async =>
      _call('POST', _callPath(Routes.voiceCallEnd, callId));

  /// 打断：取消 LLM、清 TTS 队列、停播并标记被截断的话。
  Future<VoiceCallInterruption> interruptCall(String callId) async {
    final json = await _request(
      'POST',
      _callPath(Routes.voiceCallInterrupt, callId),
    );
    return VoiceCallInterruption.fromJson(json);
  }

  static String _callPath(String template, String callId) {
    try {
      return template.replaceAll(
        '{callId}',
        Uri.encodeComponent(validateId(callId, kind: 'call')),
      );
    } on FormatException {
      throw const FormatException('通话标识参数无效');
    }
  }

  Future<VoiceCallSnapshot> _call(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) async {
    final json = await _request(method, path, body: body);
    return VoiceCallSnapshot.fromJson(json);
  }

  Future<Map<String, Object?>> _request(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) async {
    try {
      return await connection.request(method, path, body: body);
    } on HostRequestException {
      // 认证/权限/状态冲突等结构化失败原样上抛。
      rethrow;
    } on FormatException {
      throw const FormatException('通话响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on IOException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }
}

/// 页面所需的全部宿主动作；由 runtime 接真实实现，测试注入 Fake。
abstract interface class VoiceCallHost {
  Future<VoiceCallSnapshot> createCall({
    required String callId,
    required String aiId,
  });

  Future<VoiceCallSnapshot> readCall(String callId);

  Future<VoiceCallSnapshot> answerCall(String callId);

  Future<VoiceCallSnapshot> endCall(String callId);

  Future<VoiceCallInterruption> interruptCall(String callId);

  /// 为 callId 创建一条尚未连接的实时会话。
  VoiceCallSessionStream openStream(String callId);
}

/// 把 [VoiceCallMediaApi] 与 [VoiceCallStream] 绑到同一个认证连接上。
///
/// runtime 侧只需提供 `connection`、`baseUri: connection.base` 和 token
/// 读取器（令牌会轮换，因此用函数）；本类不持有令牌副本之外的任何秘密。
class VoiceCallHostClient implements VoiceCallHost {
  VoiceCallHostClient({
    required this.connection,
    required this.baseUri,
    required this.token,
    this.connectTimeout = const Duration(seconds: 10),
    this.connector,
  }) {
    if (baseUri.scheme != 'http' && baseUri.scheme != 'https') {
      throw ArgumentError.value(baseUri, 'baseUri', '仅支持 http/https');
    }
  }

  final HostConnection connection;
  final Uri baseUri;

  /// 令牌读取器：令牌会轮换，因此每次 openStream 时读取。
  final String Function() token;
  final VoiceCallWebSocketConnector? connector;
  final Duration connectTimeout;

  late final VoiceCallMediaApi media = VoiceCallMediaApi(connection);

  @override
  Future<VoiceCallSnapshot> createCall({
    required String callId,
    required String aiId,
  }) => media.createCall(callId: callId, aiId: aiId);

  @override
  Future<VoiceCallSnapshot> readCall(String callId) => media.readCall(callId);

  @override
  Future<VoiceCallSnapshot> answerCall(String callId) =>
      media.answerCall(callId);

  @override
  Future<VoiceCallSnapshot> endCall(String callId) => media.endCall(callId);

  @override
  Future<VoiceCallInterruption> interruptCall(String callId) =>
      media.interruptCall(callId);

  @override
  VoiceCallSessionStream openStream(String callId) => VoiceCallStream(
    baseUri: baseUri,
    token: token(),
    callId: callId,
    connectTimeout: connectTimeout,
    connector: connector,
  );
}
