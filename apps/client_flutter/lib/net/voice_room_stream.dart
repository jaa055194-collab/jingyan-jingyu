/// 客户端群语音房实时会话（阶段七，FR-34、AC-21）。
///
/// `dart:io` WebSocket 客户端：Bearer 头认证，严格复用
/// `packages/jingyu_protocol/lib/src/voice_session.dart` 的信封解析；只接受
/// 群语音房相关的宿主下行帧（ready/state/participants/transcript/speech/
/// room.speech/error/pong），其它类型或坏 payload 一律按协议错误关闭
/// （1008），**不自动重连**，由调用方诚实展示“已断开”。
///
/// 上行：
/// * `room.join` / `room.leave` / `room.ai.prompt` / `ping` 控制帧；
/// * `room.speak` 先发控制帧 `{mime,size}`，紧接着发送原始 WAV 二进制
///   （不转码、不落盘）；
/// * 本类不播放任何声音：收到的音频只是事件字节，由 UI 决定是否交给注入的
///   播放回调。
library;

// 私有字段只能通过初始化列表赋值（命名参数无法使用 initializing formal）。
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'voice_room_api.dart';

/// 宿主下行事件。
sealed class VoiceRoomEvent {
  const VoiceRoomEvent();
}

/// 会话已建立（宿主 `ready`）：携带会话 id 与当前房间状态标签。
class VoiceRoomReady extends VoiceRoomEvent {
  const VoiceRoomReady({required this.conversationId, required this.state});

  final String conversationId;
  final String state;
}

/// 房间状态变化（`state` 帧，例如 active/idle）。
class VoiceRoomStateChanged extends VoiceRoomEvent {
  const VoiceRoomStateChanged(this.state);

  final String state;
}

/// 参与者列表（`participants` 帧）。
class VoiceRoomParticipants extends VoiceRoomEvent {
  const VoiceRoomParticipants(this.participants);

  final List<VoiceRoomParticipant> participants;
}

/// 一条文字转写（`transcript` 帧；房间内只有 AI 回复会走这里）。
class VoiceRoomTranscript extends VoiceRoomEvent {
  const VoiceRoomTranscript({
    required this.role,
    required this.text,
    required this.seq,
  });

  final String role;
  final String text;
  final int seq;
}

/// 宿主下行的 AI 合成语音（`speech` 帧 + 紧随的二进制音频）。
class VoiceRoomSpeech extends VoiceRoomEvent {
  const VoiceRoomSpeech({
    required this.seq,
    required this.mime,
    required this.durationMs,
    required this.text,
    required this.bytes,
  });

  final int seq;
  final String mime;
  final int durationMs;
  final String text;
  final Uint8List bytes;
}

/// 房内其他成员转发来的原始语音（`room.speech` 帧 + 紧随的二进制 WAV）。
class VoiceRoomRelayedSpeech extends VoiceRoomEvent {
  const VoiceRoomRelayedSpeech({
    required this.fromAccountId,
    required this.seq,
    required this.mime,
    required this.bytes,
  });

  final String fromAccountId;
  final int seq;
  final String mime;
  final Uint8List bytes;
}

/// 宿主下发的诚实错误码（`error` 帧）。
class VoiceRoomFailure extends VoiceRoomEvent {
  const VoiceRoomFailure(this.code);

  final String code;
}

/// 连接断开。如实报告断开原因；本类不会自动重连。
class VoiceRoomDisconnected extends VoiceRoomEvent {
  const VoiceRoomDisconnected({this.code, this.reason});

  final int? code;
  final String? reason;
}

/// 群语音房 WebSocket 客户端。
///
/// 构造不发起网络连接；[connect] 才建连。断开后不自动重连，调用方需重新
/// 构造/连接（这是产品上的诚实状态，而不是静默重试）。
class VoiceRoomStream {
  VoiceRoomStream({
    required Uri base,
    required String accessToken,
    required String conversationId,
    this.connectTimeout = const Duration(seconds: 10),
    this.pingInterval = const Duration(seconds: 20),
  }) : _base = base,
       _accessToken = accessToken,
       _conversationId = _validConversation(conversationId);

  final Uri _base;
  final String _accessToken;
  final String _conversationId;

  /// 建连超时。
  final Duration connectTimeout;

  /// WebSocket ping 间隔（只做保活，不是重连）。
  final Duration pingInterval;

  final StreamController<VoiceRoomEvent> _events =
      StreamController<VoiceRoomEvent>.broadcast();
  WebSocket? _socket;
  StreamSubscription<Object?>? _subscription;
  _PendingAudio? _pending;
  bool _connected = false;
  bool _closed = false;

  static final RegExp _codePattern = RegExp(r'^[a-z][a-z_]{0,39}$');
  static const Set<String> _downlinkMimeTypes = {'audio/mpeg', 'audio/wav'};
  static const int _maxParticipants = 32;

  static String _validConversation(String conversationId) {
    try {
      return ConversationId.parse(conversationId).value;
    } on FormatException {
      throw const FormatException('语音房参数无效');
    }
  }

  /// 会话事件流（广播）。协议错误时先发 [VoiceRoomFailure] 再断开。
  Stream<VoiceRoomEvent> get events => _events.stream;

  /// 当前是否已连接（不代表已 join 房间）。
  bool get isConnected => _connected;

  /// 本会话对应的群 id。
  String get conversationId => _conversationId;

  /// 连接目标（供测试断言；不含 token）。
  Uri get uri => _base.replace(
    scheme: _base.scheme == 'https' ? 'wss' : 'ws',
    path: Routes.voiceRoomStream.replaceFirst(
      '{conversationId}',
      Uri.encodeComponent(_conversationId),
    ),
    query: null,
    fragment: null,
  );

  /// 建立连接；失败时抛异常（不自动重试）。
  Future<void> connect() async {
    if (_closed) throw StateError('语音房会话已关闭');
    if (_socket != null) throw StateError('语音房会话已连接');
    final socket = await WebSocket.connect(
      uri.toString(),
      headers: {HttpHeaders.authorizationHeader: 'Bearer $_accessToken'},
    ).timeout(connectTimeout);
    if (_closed) {
      await socket.close(1000, 'closed');
      throw StateError('语音房会话已关闭');
    }
    socket.pingInterval = pingInterval;
    _socket = socket;
    _connected = true;
    _subscription = socket.listen(
      _receive,
      onDone: _onDone,
      onError: (Object error) => _onDone(error),
      cancelOnError: false,
    );
  }

  /// 加入房间（幂等：同一账号重复 join 由宿主兜底）。
  Future<void> joinRoom() => _sendControl(
    VoiceClientFrameType.roomJoin,
    const <String, Object?>{},
  );

  /// 离开房间（连接保持可用，可再次 join）。
  Future<void> leaveRoom() => _sendControl(
    VoiceClientFrameType.roomLeave,
    const <String, Object?>{},
  );

  /// 心跳。
  Future<void> ping() =>
      _sendControl(VoiceClientFrameType.ping, const <String, Object?>{});

  /// 发送一句原始 WAV 语音（先控制帧、后二进制）。
  Future<void> speak(Uint8List wav, {String mime = 'audio/wav'}) async {
    if (!voiceUtteranceMimeTypes.contains(mime)) {
      throw const FormatException('语音房音频参数无效');
    }
    if (wav.isEmpty ||
        wav.length > maxVoiceUtteranceBytes ||
        !_looksLikeWav(wav)) {
      throw const FormatException('语音房音频无效');
    }
    final socket = _socket;
    if (socket == null) throw StateError('语音房未连接');
    await _sendControl(VoiceClientFrameType.roomSpeak, {
      'mime': mime,
      'size': wav.length,
    });
    socket.add(wav);
  }

  /// 点名 AI 参与（宿主按 10 秒房间级限流，超限会回 `rate_limited`）。
  Future<void> promptAi(String text) async {
    final bounded = text.trim();
    if (bounded.isEmpty ||
        bounded.length > 200 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(bounded)) {
      throw const FormatException('点名提示词无效');
    }
    await _sendControl(VoiceClientFrameType.roomAiPrompt, {'text': bounded});
  }

  /// 主动关闭会话：取消订阅、关闭 socket 与事件流（不自动重连）。
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _connected = false;
    await _subscription?.cancel();
    _subscription = null;
    final socket = _socket;
    _socket = null;
    try {
      await socket?.close(1000, 'client closed');
    } catch (_) {
      // 对端可能已断开；关闭失败不影响本地状态。
    }
    if (!_events.isClosed) await _events.close();
  }

  Future<void> _sendControl(
    String type,
    Map<String, Object?> payload,
  ) async {
    final socket = _socket;
    if (socket == null) throw StateError('语音房未连接');
    final frame = encodeVoiceControlFrame(type: type, payload: payload);
    if (utf8.encode(frame).length > maxVoiceControlFrameBytes) {
      throw const FormatException('语音房控制帧过大');
    }
    socket.add(frame);
  }

  bool _looksLikeWav(Uint8List bytes) =>
      bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x41 &&
      bytes[10] == 0x56 &&
      bytes[11] == 0x45;

  void _receive(Object? raw) {
    if (_closed) return;
    if (raw is String) {
      _receiveControl(raw);
    } else if (raw is List<int>) {
      _receiveAudio(Uint8List.fromList(raw));
    } else {
      _protocolError();
    }
  }

  void _receiveControl(String raw) {
    if (_pending != null) {
      // 上一帧约定紧跟二进制音频；任何控制帧都算协议违规。
      _protocolError();
      return;
    }
    final decoded = decodeVoiceControlFrame(
      raw,
      allowedTypes: VoiceHostFrameType.all,
    );
    if (decoded.isErr) {
      _protocolError();
      return;
    }
    final frame = decoded.value;
    try {
      switch (frame.type) {
        case VoiceHostFrameType.ready:
          _handleReady(frame.payload);
        case VoiceHostFrameType.state:
          _handleState(frame.payload);
        case VoiceHostFrameType.participants:
          _handleParticipants(frame.payload);
        case VoiceHostFrameType.transcript:
          _handleTranscript(frame.payload);
        case VoiceHostFrameType.speech:
          _handleSpeechControl(frame.payload);
        case VoiceHostFrameType.roomSpeech:
          _handleRoomSpeechControl(frame.payload);
        case VoiceHostFrameType.error:
          _handleError(frame.payload);
        case VoiceHostFrameType.pong:
          if (frame.payload.isNotEmpty) throw const FormatException();
        default:
          // 通话专用帧（interrupted/vision/summary）不应出现在房间连接里。
          throw const FormatException();
      }
    } on FormatException {
      _protocolError();
    } on TypeError {
      _protocolError();
    }
  }

  void _handleReady(Map<String, Object?> payload) {
    const allowed = {'conversationId', 'state', 'voice'};
    if (payload.keys.any((key) => !allowed.contains(key))) {
      throw const FormatException();
    }
    final conversationId = payload['conversationId'];
    final state = payload['state'];
    if (conversationId != _conversationId || !_label(state)) {
      throw const FormatException();
    }
    final voice = payload['voice'];
    if (voice != null) {
      if (voice is! Map ||
          voice.length != 2 ||
          !_label(voice['provider']) ||
          voice['revision'] is! int) {
        throw const FormatException();
      }
    }
    _emit(
      VoiceRoomReady(conversationId: _conversationId, state: state as String),
    );
  }

  void _handleState(Map<String, Object?> payload) {
    if (payload.length != 1) throw const FormatException();
    final state = payload['state'];
    if (!_label(state) || (state as String).length > 32) {
      throw const FormatException();
    }
    _emit(VoiceRoomStateChanged(state));
  }

  void _handleParticipants(Map<String, Object?> payload) {
    if (payload.length != 1) throw const FormatException();
    final raw = payload['participants'];
    if (raw is! List || raw.length > _maxParticipants) {
      throw const FormatException();
    }
    final participants = <VoiceRoomParticipant>[];
    final seen = <String>{};
    for (final item in raw) {
      if (item is! Map) throw const FormatException();
      final participant = VoiceRoomParticipant.fromJson(
        item.cast<String, Object?>(),
      );
      if (!seen.add(participant.accountId)) throw const FormatException();
      participants.add(participant);
    }
    _emit(VoiceRoomParticipants(List<VoiceRoomParticipant>.unmodifiable(participants)));
  }

  void _handleTranscript(Map<String, Object?> payload) {
    const allowed = {'role', 'text', 'seq', 'final'};
    final role = payload['role'];
    final text = payload['text'];
    final seq = payload['seq'];
    if (payload.length != allowed.length ||
        payload.keys.any((key) => !allowed.contains(key)) ||
        (role != 'user' && role != 'ai') ||
        text is! String ||
        text.isEmpty ||
        text.length > maxVoiceTranscriptChars ||
        seq is! int ||
        seq < 1 ||
        payload['final'] != true) {
      throw const FormatException();
    }
    _emit(VoiceRoomTranscript(role: role as String, text: text, seq: seq));
  }

  void _handleSpeechControl(Map<String, Object?> payload) {
    const allowed = {'seq', 'mime', 'durationMs', 'text', 'mouth'};
    final seq = payload['seq'];
    final mime = payload['mime'];
    final durationMs = payload['durationMs'];
    final text = payload['text'];
    final mouth = payload['mouth'];
    if (payload.length != allowed.length ||
        payload.keys.any((key) => !allowed.contains(key)) ||
        seq is! int ||
        seq < 1 ||
        mime is! String ||
        !_downlinkMimeTypes.contains(mime) ||
        durationMs is! int ||
        durationMs < 0 ||
        text is! String ||
        text.isEmpty ||
        text.length > maxVoiceTranscriptChars ||
        mouth is! List ||
        mouth.length > 64 ||
        mouth.any((value) => value is! num)) {
      throw const FormatException();
    }
    _pending = _PendingAudio(
      kind: _PendingKind.speech,
      seq: seq,
      mime: mime,
      durationMs: durationMs,
      text: text,
    );
  }

  void _handleRoomSpeechControl(Map<String, Object?> payload) {
    const allowed = {'fromAccountId', 'seq', 'mime'};
    final from = payload['fromAccountId'];
    final seq = payload['seq'];
    final mime = payload['mime'];
    if (payload.length != allowed.length ||
        payload.keys.any((key) => !allowed.contains(key)) ||
        from is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(from) ||
        seq is! int ||
        seq < 1 ||
        mime is! String ||
        !voiceUtteranceMimeTypes.contains(mime)) {
      throw const FormatException();
    }
    _pending = _PendingAudio(
      kind: _PendingKind.relay,
      seq: seq,
      mime: mime,
      fromAccountId: from,
    );
  }

  void _handleError(Map<String, Object?> payload) {
    if (payload.length != 1) throw const FormatException();
    final code = payload['code'];
    if (code is! String || !_codePattern.hasMatch(code)) {
      throw const FormatException();
    }
    _emit(VoiceRoomFailure(code));
  }

  void _receiveAudio(Uint8List bytes) {
    final pending = _pending;
    if (pending == null) {
      _protocolError();
      return;
    }
    _pending = null;
    if (bytes.isEmpty || bytes.length > maxVoiceUtteranceBytes) {
      _protocolError();
      return;
    }
    if (pending.kind == _PendingKind.speech) {
      _emit(
        VoiceRoomSpeech(
          seq: pending.seq!,
          mime: pending.mime!,
          durationMs: pending.durationMs!,
          text: pending.text!,
          bytes: bytes,
        ),
      );
    } else {
      _emit(
        VoiceRoomRelayedSpeech(
          fromAccountId: pending.fromAccountId!,
          seq: pending.seq!,
          mime: pending.mime!,
          bytes: bytes,
        ),
      );
    }
  }

  void _protocolError() {
    if (_closed) return;
    _emit(const VoiceRoomFailure('protocol_error'));
    unawaited(_abort(1008, 'protocol violation'));
  }

  Future<void> _abort(int code, String reason) async {
    _connected = false;
    await _subscription?.cancel();
    _subscription = null;
    final socket = _socket;
    _socket = null;
    _pending = null;
    try {
      await socket?.close(code, reason);
    } catch (_) {
      // 已断开。
    }
    _finishDisconnected();
  }

  void _onDone([Object? error]) {
    if (_closed) return;
    _connected = false;
    _socket = null;
    _pending = null;
    _finishDisconnected();
  }

  /// 断开事实只上报一次；事件流随之关闭（不自动重连）。
  void _finishDisconnected() {
    if (_closed || _events.isClosed) return;
    _emit(const VoiceRoomDisconnected());
    unawaited(_events.close());
  }

  void _emit(VoiceRoomEvent event) {
    if (_closed || _events.isClosed) return;
    _events.add(event);
  }

  static bool _label(Object? value) =>
      value is String &&
      value.isNotEmpty &&
      value.trim() == value &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);
}

enum _PendingKind { speech, relay }

class _PendingAudio {
  _PendingAudio({
    required this.kind,
    required this.seq,
    required this.mime,
    this.durationMs,
    this.text,
    this.fromAccountId,
  });

  final _PendingKind kind;
  final int? seq;
  final String? mime;
  final int? durationMs;
  final String? text;
  final String? fromAccountId;
}
