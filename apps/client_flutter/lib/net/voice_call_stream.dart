/// 客户端 1v1 通话的实时会话传输（阶段七，FR-32/33、AC-13）。
///
/// 与宿主 `VoiceStreamServer` 对称：`dart:io` WebSocket + Bearer 认证，
/// 文本帧是 [VoiceControlFrame]（由 `voice_session.dart` 严格解析），
/// 二进制帧只作为紧邻控制帧的数据体（下行一句合成音频）。
///
/// 诚实边界：
/// * 单条文本 ≤32 KiB、二进制 ≤2 MiB；超限/坏帧/配对错误 → 关闭 1008，
///   由 [VoiceCallStreamClosedEvent.protocolError] 明确标注，不“尽力而为”；
/// * 连接超时 10s（可注入更短用于测试）；
/// * 断开后**不自动重连**，由页面显示诚实状态并让用户重新发起；
/// * 永不接收/渲染转写之外的媒体；原始音频只在内存里交给播放回调。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// 建立 WebSocket 的可注入钩子；生产用 [WebSocket.connect]。
typedef VoiceCallWebSocketConnector =
    Future<WebSocket> Function(Uri uri, Map<String, String> headers);

Future<WebSocket> _connectWebSocket(Uri uri, Map<String, String> headers) =>
    WebSocket.connect(uri.toString(), headers: headers);

/// 连接生命周期。
enum VoiceCallStreamStatus {
  /// 尚未连接。
  idle,

  /// 正在建立连接。
  connecting,

  /// 已连接，可收发帧。
  connected,

  /// 已正常关闭（本端或对端）。
  closed,

  /// 失败（握手/网络/协议）。
  failed,
}

/// 连接失败的诚实分类。
enum VoiceCallStreamFailureKind {
  /// 登录态失效（宿主握手返回 401 或明确未授权）。
  unauthenticated,

  /// 宿主不可用、离线或超时。
  unavailable,

  /// 无法归类：不推测成功。
  unknown,
}

/// 一次连接失败。
class VoiceCallStreamFailure {
  const VoiceCallStreamFailure(this.kind, this.message);

  final VoiceCallStreamFailureKind kind;
  final String message;

  @override
  String toString() => 'VoiceCallStreamFailure(${kind.name}, $message)';
}

/// 房间参与者（群语音房与 1v1 共用协议，1v1 页面忽略）。
class VoiceCallParticipant {
  const VoiceCallParticipant({
    required this.accountId,
    required this.displayName,
    required this.muted,
    required this.joinedAt,
  });

  final String accountId;
  final String displayName;
  final bool muted;
  final DateTime joinedAt;
}

/// 一条已解析的实时事件。
sealed class VoiceCallStreamEvent {
  const VoiceCallStreamEvent(this.frame);

  /// 原始控制帧（二进制事件里是“期待二进制”的那条控制帧）；
  /// [VoiceCallStreamClosedEvent] 没有控制帧，为 null。
  final VoiceControlFrame? frame;
}

/// `ready`：会话建立，带通话状态与当前音色 revision。
class VoiceCallReadyEvent extends VoiceCallStreamEvent {
  const VoiceCallReadyEvent(super.frame, {
    required this.callId,
    required this.conversationId,
    required this.aiId,
    required this.state,
    required this.provider,
    required this.revision,
  });

  final String? callId;
  final String? conversationId;
  final String? aiId;
  final String state;
  final String? provider;

  /// 音色 revision（宿主按 int 下发时转成十进制串；未知为 null）。
  final String? revision;
}

/// `state`：通话状态变更（ringing/active/missed/ended）。
class VoiceCallStateEvent extends VoiceCallStreamEvent {
  const VoiceCallStateEvent(super.frame, {required this.state});

  final String state;
}

/// 转写角色。
enum VoiceCallTranscriptRole { user, ai }

/// `transcript`：实时字幕（仅本端内存渲染，不写消息历史）。
class VoiceCallTranscriptEvent extends VoiceCallStreamEvent {
  const VoiceCallTranscriptEvent(
    super.frame, {
    required this.role,
    required this.text,
    required this.seq,
  });

  final VoiceCallTranscriptRole role;
  final String text;
  final int seq;
}

/// `speech` + 二进制：宿主合成的一句音频（mp3/WAV）与口型参数。
class VoiceCallSpeechEvent extends VoiceCallStreamEvent {
  const VoiceCallSpeechEvent(
    super.frame, {
    required this.seq,
    required this.mime,
    required this.durationMs,
    required this.text,
    required this.mouth,
    required this.bytes,
  });

  final int seq;
  final String mime;
  final int durationMs;
  final String text;

  /// 语义口型幅度（0–1），缺失时为空列表。
  final List<double> mouth;

  /// 有界音频字节；只在内存里交给播放回调，不落盘。
  final Uint8List bytes;
}

/// `interrupted`：AI 发言被打断，被截断句标 `中途被打断`。
class VoiceCallInterruptedEvent extends VoiceCallStreamEvent {
  const VoiceCallInterruptedEvent(super.frame, {
    required this.seq,
    required this.marker,
  });

  final int seq;
  final String marker;
}

/// `vision`：画面理解结果或诚实不可用。
class VoiceCallVisionEvent extends VoiceCallStreamEvent {
  const VoiceCallVisionEvent(super.frame, {
    required this.enabled,
    required this.summary,
    required this.evidence,
  });

  final bool enabled;

  /// 临时上下文摘要，可能为 null（未理解/已关闭）。
  final String? summary;

  /// `visual_unverified`（未经事实核验）或 `unavailable`。
  final String evidence;
}

/// `summary`：结束后的通话摘要卡元数据（卡片由宿主写入消息）。
class VoiceCallSummaryEvent extends VoiceCallStreamEvent {
  const VoiceCallSummaryEvent(super.frame, {
    required this.messageId,
    required this.durationMs,
    required this.topic,
    required this.visionEvidence,
    required this.voiceRevision,
  });

  final String messageId;
  final int durationMs;
  final String topic;
  final String visionEvidence;
  final String? voiceRevision;
}

/// `participants`：群语音房成员快照（1v1 页面不使用）。
class VoiceCallParticipantsEvent extends VoiceCallStreamEvent {
  const VoiceCallParticipantsEvent(super.frame, {required this.participants});

  final List<VoiceCallParticipant> participants;
}

/// `room.speech` + 二进制：房内他人语音转发（1v1 页面不使用）。
class VoiceCallRoomSpeechEvent extends VoiceCallStreamEvent {
  const VoiceCallRoomSpeechEvent(
    super.frame, {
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

/// `error`：宿主明确报错（随后通常关闭 1008）。
class VoiceCallErrorEvent extends VoiceCallStreamEvent {
  const VoiceCallErrorEvent(super.frame, {required this.code});

  final String code;
}

/// `pong`：应用层心跳回执。
class VoiceCallPongEvent extends VoiceCallStreamEvent {
  const VoiceCallPongEvent(super.frame);
}

/// 连接结束（本端关闭、对端关闭、网络错误或协议错误）。
///
/// [protocolError] 为 true 时是本端校验失败后主动 1008；[byPeer] 表示对端先关。
class VoiceCallStreamClosedEvent extends VoiceCallStreamEvent {
  const VoiceCallStreamClosedEvent({
    required this.code,
    required this.reason,
    required this.byPeer,
    required this.protocolError,
  }) : super(null);

  /// 关闭码；对端未提供时为 null。
  final int? code;
  final String reason;
  final bool byPeer;
  final bool protocolError;
}

/// 1v1 通话实时连接的抽象（页面注入用；生产实现是 [VoiceCallStream]）。
abstract interface class VoiceCallSessionStream {
  /// 已解析事件流（单订阅）。
  Stream<VoiceCallStreamEvent> get events;

  /// 当前状态。
  VoiceCallStreamStatus get status;

  /// 是否可发送。
  bool get isConnected;

  /// 建立连接；失败返回诚实分类，不抛异常、不自动重连。
  Future<VoiceCallStreamFailure?> connect();

  /// 发送一条不携带二进制的控制帧。
  Future<void> sendControl(String type, Map<String, Object?> payload);

  /// 应答。
  Future<void> sendAnswer();

  /// 结束。
  Future<void> sendEnd();

  /// 打断。
  Future<void> sendInterrupt();

  /// 应用层心跳。
  Future<void> sendPing();

  /// 上行一句 WAV（`call.utterance` + 二进制配对）。
  Future<void> sendUtterance(Uint8List bytes, {String? mime});

  /// 上行一张脱敏帧图（`call.vision` + 二进制配对）。
  Future<void> sendVision(
    Uint8List bytes, {
    String? mime,
    required int longEdge,
  });

  /// 关闭视觉：无数据体的 `call.vision` 控制帧（宿主回 `vision{enabled:false}`）。
  Future<void> sendVisionDisabled();

  /// 本端关闭；不重连。
  Future<void> close(int code, String reason);
}

/// 1v1 通话的实时连接。
///
/// 使用顺序：先 `events.listen(...)` 再 `await connect()`；连接成功后
/// 通过 [sendAnswer]/[sendUtterance]/[sendVision] 等发送，结束后 [close]。
/// 单订阅事件流；事件在监听前会缓冲，不会丢 `ready`。
class VoiceCallStream implements VoiceCallSessionStream {
  VoiceCallStream({
    required this.baseUri,
    required this.token,
    required this.callId,
    this.connectTimeout = const Duration(seconds: 10),
    VoiceCallWebSocketConnector? connector,
  }) : _connector = connector ?? _connectWebSocket {
    validateId(callId, kind: 'call');
    if (token.trim().isEmpty) {
      throw ArgumentError.value(token, 'token', '令牌不能为空');
    }
    if (connectTimeout <= Duration.zero) {
      throw ArgumentError.value(connectTimeout, 'connectTimeout');
    }
    if (baseUri.scheme != 'http' && baseUri.scheme != 'https') {
      throw ArgumentError.value(baseUri, 'baseUri', '仅支持 http/https');
    }
  }

  /// 宿主地址（`http`/`https`）。
  final Uri baseUri;

  /// Bearer 令牌（只在内存里，不进日志）。
  final String token;

  /// 通话标识（已校验）。
  final String callId;

  /// 建立连接的超时。
  final Duration connectTimeout;

  final VoiceCallWebSocketConnector _connector;

  final StreamController<VoiceCallStreamEvent> _controller =
      StreamController<VoiceCallStreamEvent>();
  VoiceCallStreamStatus _status = VoiceCallStreamStatus.idle;
  WebSocket? _socket;
  StreamSubscription<Object?>? _subscription;
  VoiceControlFrame? _pendingBinary;
  Future<void> _sendChain = Future<void>.value();
  bool _closed = false;

  /// 已解析的事件流（单订阅）。
  @override
  Stream<VoiceCallStreamEvent> get events => _controller.stream;

  /// 当前连接状态。
  @override
  VoiceCallStreamStatus get status => _status;

  /// 是否可发送。
  @override
  bool get isConnected =>
      _status == VoiceCallStreamStatus.connected && !_closed;

  /// 本次连接的目标（`ws`/`wss` 由 [baseUri] 的 scheme 决定）。
  Uri get endpointUri => baseUri.replace(
    scheme: baseUri.scheme == 'https' ? 'wss' : 'ws',
    path: Routes.voiceCallStream.replaceAll(
      '{callId}',
      Uri.encodeComponent(callId),
    ),
    query: null,
    fragment: '',
  );

  /// 建立连接；失败返回诚实分类，不抛出、不自动重连。
  @override
  Future<VoiceCallStreamFailure?> connect() async {
    if (_status != VoiceCallStreamStatus.idle) {
      throw StateError('连接只能建立一次');
    }
    _status = VoiceCallStreamStatus.connecting;
    final uri = endpointUri;
    final connecting = _connector(uri, {
      HttpHeaders.authorizationHeader: 'Bearer $token',
    });
    final WebSocket socket;
    try {
      socket = await connecting.timeout(connectTimeout);
    } on TimeoutException {
      _discardLateSocket(connecting);
      _status = VoiceCallStreamStatus.failed;
      _closed = true;
      _closeController();
      return VoiceCallStreamFailure(
        VoiceCallStreamFailureKind.unavailable,
        '实时连接超时（${connectTimeout.inSeconds}s）；不会自动重试。',
      );
    } on WebSocketException {
      _status = VoiceCallStreamStatus.failed;
      _closed = true;
      _closeController();
      return const VoiceCallStreamFailure(
        VoiceCallStreamFailureKind.unavailable,
        '实时连接未建立（可能未登录、通话不存在或宿主不可用）；不会自动重试。',
      );
    } on SocketException {
      _status = VoiceCallStreamStatus.failed;
      _closed = true;
      _closeController();
      return const VoiceCallStreamFailure(
        VoiceCallStreamFailureKind.unavailable,
        '宿主暂不可用或网络离线；不会自动重试。',
      );
    } on HandshakeException {
      _status = VoiceCallStreamStatus.failed;
      _closed = true;
      _closeController();
      return const VoiceCallStreamFailure(
        VoiceCallStreamFailureKind.unavailable,
        '安全连接握手失败；不会自动重试。',
      );
    } catch (_) {
      _status = VoiceCallStreamStatus.failed;
      _closed = true;
      _closeController();
      // 具体异常可能带地址/令牌类信息，不外泄。
      return const VoiceCallStreamFailure(
        VoiceCallStreamFailureKind.unknown,
        '无法建立实时连接；不会自动重试。',
      );
    }
    _socket = socket;
    _status = VoiceCallStreamStatus.connected;
    socket.pingInterval = const Duration(seconds: 20);
    _subscription = socket.listen(
      _onRawFrame,
      onError: _onSocketError,
      onDone: _onSocketDone,
      cancelOnError: false,
    );
    return null;
  }

  static void _discardLateSocket(Future<WebSocket> connecting) {
    connecting.then<void>((socket) {
      socket.close(1000, 'client timed out').ignore();
    }, onError: (Object _) {}).ignore();
  }

  /// 关闭事件控制器；单订阅控制器在没人监听时 `close()` 的 Future 永不完成，
  /// 因此这里只发关闭信号、不等待。
  void _closeController() {
    if (_controller.isClosed) return;
    _controller.close().ignore();
  }

  // ---- 发送 ----

  /// 发送一条不携带二进制的控制帧。
  @override
  Future<void> sendControl(String type, Map<String, Object?> payload) {
    if (!VoiceClientFrameType.all.contains(type)) {
      throw ArgumentError.value(type, 'type', '未知控制帧类型');
    }
    if (VoiceClientFrameType.carriesBinary.contains(type)) {
      throw ArgumentError.value(type, 'type', '该类型必须用 sendUtterance/sendVision');
    }
    return _enqueue(() async {
      _requireOpen().add(
        encodeVoiceControlFrame(type: type, payload: payload),
      );
    });
  }

  /// 应答一通 ringing 通话。
  @override
  Future<void> sendAnswer() =>
      sendControl(VoiceClientFrameType.callAnswer, const {});

  /// 结束通话（宿主随后下行 summary 并关闭）。
  @override
  Future<void> sendEnd() =>
      sendControl(VoiceClientFrameType.callEnd, const {});

  /// 打断 AI 当前发言。
  @override
  Future<void> sendInterrupt() =>
      sendControl(VoiceClientFrameType.callInterrupt, const {});

  /// 应用层心跳。
  @override
  Future<void> sendPing() => sendControl(VoiceClientFrameType.ping, const {});

  /// 上行一句 WAV：`call.utterance` 控制帧后紧跟二进制。
  @override
  Future<void> sendUtterance(Uint8List bytes, {String? mime}) {
    final actualMime = mime ?? 'audio/wav';
    if (!voiceUtteranceMimeTypes.contains(actualMime)) {
      throw ArgumentError.value(actualMime, 'mime', '不支持的语音 MIME');
    }
    if (bytes.isEmpty || bytes.length > maxVoiceUtteranceBytes) {
      throw ArgumentError.value(bytes.length, 'bytes', '语音字节数越界');
    }
    if (actualMime != 'audio/pcm' &&
        actualMime != 'audio/L16' &&
        actualMime != 'audio/raw') {
      _requireWav(bytes);
    }
    return _enqueue(() async {
      final socket = _requireOpen();
      socket.add(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.callUtterance,
          payload: {'mime': actualMime, 'size': bytes.length},
        ),
      );
      socket.add(bytes);
    });
  }

  /// 上行一张脱敏帧图：`call.vision` 控制帧后紧跟二进制。
  ///
  /// [longEdge] 是这张图重编码后的长边（宿主会与图片实际尺寸交叉校验）；
  /// 本端只做范围检查，不重新解码图片。
  @override
  Future<void> sendVision(
    Uint8List bytes, {
    String? mime,
    required int longEdge,
  }) {
    final actualMime = mime ?? 'image/jpeg';
    if (!voiceVisionMimeTypes.contains(actualMime)) {
      throw ArgumentError.value(actualMime, 'mime', '不支持的画面 MIME');
    }
    if (bytes.isEmpty || bytes.length > maxVoiceImageBytes) {
      throw ArgumentError.value(bytes.length, 'bytes', '画面字节数越界');
    }
    if (longEdge < 1 || longEdge > maxVoiceImageEdge) {
      throw ArgumentError.value(longEdge, 'longEdge', '画面长边越界');
    }
    final jpeg = bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xD8;
    final png =
        bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A;
    final matches = actualMime == 'image/jpeg' ? jpeg : png;
    if (!matches) {
      throw ArgumentError.value(actualMime, 'mime', '画面字节与 MIME 不匹配');
    }
    return _enqueue(() async {
      final socket = _requireOpen();
      socket.add(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.callVision,
          payload: {
            'mime': actualMime,
            'size': bytes.length,
            'longEdge': longEdge,
          },
        ),
      );
      socket.add(bytes);
    });
  }

  /// 关闭视觉：发一条无数据体的 `call.vision` 控制帧（宿主回
  /// `vision{enabled:false}`）。关闭后纯语音仍可用。
  @override
  Future<void> sendVisionDisabled() => _enqueue(() async {
    _requireOpen().add(
      encodeVoiceControlFrame(
        type: VoiceClientFrameType.callVision,
        payload: const {'enabled': false},
      ),
    );
  });

  static void _requireWav(Uint8List bytes) {    final riff =
        bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x41 &&
        bytes[10] == 0x56 &&
        bytes[11] == 0x45;
    if (!riff) {
      throw ArgumentError.value(null, 'bytes', 'WAV 头无效');
    }
  }

  Future<void> _enqueue(Future<void> Function() operation) {
    final next = _sendChain.then((_) => operation());
    _sendChain = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  WebSocket _requireOpen() {
    final socket = _socket;
    if (_closed || _status != VoiceCallStreamStatus.connected || socket == null) {
      throw StateError('实时连接未建立或已断开');
    }
    return socket;
  }

  // ---- 接收 ----

  void _onRawFrame(Object? raw) {
    if (_closed) return;
    if (raw is String) {
      _onControlText(raw);
    } else if (raw is List<int>) {
      _onBinary(Uint8List.fromList(raw));
    } else {
      _protocolFailure('不支持的 WebSocket 帧类型');
    }
  }

  void _onControlText(String text) {
    if (_pendingBinary != null) {
      _protocolFailure('数据体缺失：控制帧前仍悬挂着未配对的二进制帧');
      return;
    }
    final decoded = decodeVoiceControlFrame(
      text,
      allowedTypes: VoiceHostFrameType.all,
    );
    if (decoded.isErr) {
      _protocolFailure('控制帧无法解析');
      return;
    }
    final frame = decoded.value;
    if (VoiceHostFrameType.carriesBinary.contains(frame.type)) {
      _pendingBinary = frame;
      return;
    }
    final VoiceCallStreamEvent event;
    try {
      event = _decodeControl(frame);
    } on FormatException {
      _protocolFailure('控制帧字段无效');
      return;
    }
    _emit(event);
  }

  void _onBinary(Uint8List bytes) {
    final pending = _pendingBinary;
    if (pending == null) {
      _protocolFailure('意外的二进制帧');
      return;
    }
    _pendingBinary = null;
    if (bytes.length > maxVoiceUtteranceBytes) {
      _protocolFailure('下行音频超过 2 MiB');
      return;
    }
    final VoiceCallStreamEvent event;
    try {
      event = _decodeBinary(pending, bytes);
    } on FormatException {
      _protocolFailure('二进制帧字段无效');
      return;
    }
    _emit(event);
  }

  void _emit(VoiceCallStreamEvent event) {
    if (_closed || _controller.isClosed) return;
    _controller.add(event);
  }

  static const Set<String> _callStates = {
    'ringing',
    'active',
    'missed',
    'ended',
  };

  static const Set<String> _visionEvidence = {
    'visual_unverified',
    'unavailable',
  };

  VoiceCallStreamEvent _decodeControl(VoiceControlFrame frame) {
    final payload = frame.payload;
    switch (frame.type) {
      case VoiceHostFrameType.ready:
        final state = _requiredString(payload, 'state');
        if (!_callStates.contains(state)) throw const FormatException();
        final voice = payload['voice'];
        if (voice is! Map) throw const FormatException();
        final provider = _optionalString(voice, 'provider');
        final revision = _optionalRevision(voice['revision']);
        return VoiceCallReadyEvent(
          frame,
          callId: _optionalId(payload, 'callId', 'call'),
          conversationId: _optionalId(payload, 'conversationId', 'conversation'),
          aiId: _optionalId(payload, 'aiId', 'ai'),
          state: state,
          provider: provider,
          revision: revision,
        );
      case VoiceHostFrameType.state:
        final state = _requiredString(payload, 'state');
        if (!_callStates.contains(state)) throw const FormatException();
        return VoiceCallStateEvent(frame, state: state);
      case VoiceHostFrameType.transcript:
        final role = _requiredString(payload, 'role');
        if (role != 'user' && role != 'ai') throw const FormatException();
        final text = _requiredString(payload, 'text');
        if (text.length > maxVoiceTranscriptChars) {
          throw const FormatException();
        }
        if (payload['final'] != true) throw const FormatException();
        return VoiceCallTranscriptEvent(
          frame,
          role: role == 'user'
              ? VoiceCallTranscriptRole.user
              : VoiceCallTranscriptRole.ai,
          text: text,
          seq: _requiredSeq(payload),
        );
      case VoiceHostFrameType.interrupted:
        return VoiceCallInterruptedEvent(
          frame,
          seq: _requiredSeq(payload),
          marker: _requiredString(payload, 'marker'),
        );
      case VoiceHostFrameType.vision:
        final enabled = payload['enabled'];
        if (enabled is! bool) throw const FormatException();
        final evidence = _requiredString(payload, 'evidence');
        if (!_visionEvidence.contains(evidence)) throw const FormatException();
        final summary = _optionalString(payload, 'summary');
        if (summary != null && summary.length > maxVoiceTranscriptChars) {
          throw const FormatException();
        }
        return VoiceCallVisionEvent(
          frame,
          enabled: enabled,
          summary: summary,
          evidence: evidence,
        );
      case VoiceHostFrameType.summary:
        final messageId = _requiredId(payload, 'messageId', 'message');
        final duration = payload['durationMs'];
        if (duration is! int || duration < 0) throw const FormatException();
        final visionEvidence = _requiredString(payload, 'visionEvidence');
        if (visionEvidence.length > 64) throw const FormatException();
        return VoiceCallSummaryEvent(
          frame,
          messageId: messageId,
          durationMs: duration,
          // 产品口径：topic 可能为空串（未取到话题），仍然合法。
          topic: _stringAllowEmpty(payload, 'topic'),
          visionEvidence: visionEvidence,
          voiceRevision: _optionalRevision(payload['voiceRevision']),
        );
      case VoiceHostFrameType.participants:
        final raw = payload['participants'];
        if (raw is! List || raw.length > 64) throw const FormatException();
        final participants = <VoiceCallParticipant>[];
        for (final item in raw) {
          if (item is! Map) throw const FormatException();
          final accountId = _requiredId(item, 'accountId', 'account');
          final displayName = item['displayName'];
          final muted = item['muted'];
          final joined = item['joinedAt'];
          final joinedAt = joined is String ? DateTime.tryParse(joined) : null;
          if (displayName is! String ||
              displayName.length > 64 ||
              muted is! bool ||
              joinedAt == null) {
            throw const FormatException();
          }
          participants.add(
            VoiceCallParticipant(
              accountId: accountId,
              displayName: displayName,
              muted: muted,
              joinedAt: joinedAt.toUtc(),
            ),
          );
        }
        return VoiceCallParticipantsEvent(
          frame,
          participants: List<VoiceCallParticipant>.unmodifiable(participants),
        );
      case VoiceHostFrameType.error:
        final code = _requiredString(payload, 'code');
        if (code.length > 64) throw const FormatException();
        return VoiceCallErrorEvent(frame, code: code);
      case VoiceHostFrameType.pong:
        return VoiceCallPongEvent(frame);
      default:
        // carriesBinary 的类型在 _onControlText 已分流；其余类型不在协议内。
        throw const FormatException();
    }
  }

  VoiceCallStreamEvent _decodeBinary(
    VoiceControlFrame frame,
    Uint8List bytes,
  ) {
    final payload = frame.payload;
    // 协议允许控制帧声明数据体大小；声明了就必须与实收字节完全一致。
    final declared = payload['size'];
    if (declared != null && (declared is! int || declared != bytes.length)) {
      throw const FormatException();
    }
    switch (frame.type) {
      case VoiceHostFrameType.speech:
        final mime = _requiredString(payload, 'mime');
        if (mime.length > 64) throw const FormatException();
        final duration = payload['durationMs'];
        if (duration is! int || duration < 0) throw const FormatException();
        final text = _requiredString(payload, 'text');
        if (text.length > maxVoiceTranscriptChars) {
          throw const FormatException();
        }
        final mouth = _optionalMouth(payload['mouth']);
        return VoiceCallSpeechEvent(
          frame,
          seq: _requiredSeq(payload),
          mime: mime,
          durationMs: duration,
          text: text,
          mouth: mouth,
          bytes: bytes,
        );
      case VoiceHostFrameType.roomSpeech:
        final mime = _requiredString(payload, 'mime');
        if (mime.length > 64) throw const FormatException();
        return VoiceCallRoomSpeechEvent(
          frame,
          fromAccountId: _requiredId(payload, 'fromAccountId', 'account'),
          seq: _requiredSeq(payload),
          mime: mime,
          bytes: bytes,
        );
      default:
        throw const FormatException();
    }
  }

  static String _requiredString(Map<Object?, Object?> payload, String key) {
    final value = payload[key];
    if (value is! String || value.isEmpty) throw const FormatException();
    return value;
  }

  static String? _optionalString(Map<Object?, Object?> payload, String key) {
    final value = payload[key];
    if (value == null) return null;
    if (value is! String || value.isEmpty) throw const FormatException();
    return value;
  }

  static String _stringAllowEmpty(Map<Object?, Object?> payload, String key) {
    final value = payload[key];
    if (value is! String || value.length > maxVoiceTranscriptChars) {
      throw const FormatException();
    }
    return value;
  }

  static int _requiredSeq(Map<Object?, Object?> payload) {
    final value = payload['seq'];
    if (value is! int || value < 0) throw const FormatException();
    return value;
  }

  static String _requiredId(
    Map<Object?, Object?> payload,
    String key,
    String kind,
  ) {
    final value = payload[key];
    if (value is! String) throw const FormatException();
    return validateId(value, kind: kind);
  }

  static String? _optionalId(
    Map<Object?, Object?> payload,
    String key,
    String kind,
  ) {
    final value = payload[key];
    if (value == null) return null;
    if (value is! String) throw const FormatException();
    return validateId(value, kind: kind);
  }

  static String? _optionalRevision(Object? value) {
    if (value == null) return null;
    if (value is int && value >= 0) return '$value';
    if (value is String && value.isNotEmpty && value.length <= 64) return value;
    throw const FormatException();
  }

  static List<double> _optionalMouth(Object? value) {
    if (value == null) return const <double>[];
    if (value is! List || value.length > 256) throw const FormatException();
    final mouth = <double>[];
    for (final item in value) {
      final level = item is num ? item.toDouble() : null;
      if (level == null || level.isNaN || level.isInfinite) {
        throw const FormatException();
      }
      mouth.add(level.clamp(0.0, 1.0));
    }
    return List<double>.unmodifiable(mouth);
  }

  // ---- 关闭 ----

  void _protocolFailure(String reason) {
    if (_closed) return;
    _closed = true;
    _status = VoiceCallStreamStatus.failed;
    _pendingBinary = null;
    final socket = _socket;
    _socket = null;
    try {
      socket?.close(1008, 'protocol error').ignore();
    } catch (_) {
      // 连接可能已断；错误分类已足够。
    }
    _subscription?.cancel().ignore();
    _emitClosed(
      code: 1008,
      reason: reason,
      byPeer: false,
      protocolError: true,
    );
  }

  void _onSocketError(Object _) {
    if (_closed) return;
    _closed = true;
    _status = VoiceCallStreamStatus.failed;
    _pendingBinary = null;
    _socket = null;
    _emitClosed(
      code: null,
      reason: '与宿主的实时连接出错',
      byPeer: true,
      protocolError: false,
    );
  }

  void _onSocketDone() {
    if (_closed) return;
    _closed = true;
    _status = VoiceCallStreamStatus.closed;
    _pendingBinary = null;
    final socket = _socket;
    _socket = null;
    _emitClosed(
      code: socket?.closeCode,
      reason: socket?.closeReason ?? '',
      byPeer: true,
      protocolError: false,
    );
  }

  void _emitClosed({
    required int? code,
    required String reason,
    required bool byPeer,
    required bool protocolError,
  }) {
    if (!_controller.isClosed) {
      _controller.add(
        VoiceCallStreamClosedEvent(
          code: code,
          reason: reason,
          byPeer: byPeer,
          protocolError: protocolError,
        ),
      );
      _controller.close().ignore();
    }
  }

  /// 本端关闭：先停发、再关连接，最后发 `closed` 事件（不重连）。
  @override
  Future<void> close([int code = 1000, String reason = '通话结束']) async {
    if (_closed) return;
    _closed = true;
    _status = VoiceCallStreamStatus.closed;
    _pendingBinary = null;
    final socket = _socket;
    _socket = null;
    try {
      await socket?.close(code, reason);
    } catch (_) {
      // 已断的套接字再次关闭没有意义。
    }
    await _subscription?.cancel();
    _emitClosed(code: code, reason: reason, byPeer: false, protocolError: false);
    await _sendChain;
  }
}
