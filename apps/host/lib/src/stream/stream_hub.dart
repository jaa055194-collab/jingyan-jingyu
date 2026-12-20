/// 宿主实时事件流（`Routes.stream`）的 WebSocket 承载层。
///
/// 目标：把"新消息 / AI 回复增量"从客户端轮询变成宿主推送（延迟审计 P0 第
/// 2、3 项）。宿主今天只有语音 WebSocket，普通消息事件没有可升级的实现。
///
/// 约束（与语音通道同构）：
/// * 认证复用 HTTP 管线的 [Authenticator]（Bearer → [Principal]），不新增机制；
/// * 事件只投递给 `canRead(accountId, conversationId)` 判定可见的连接；
/// * 每条连接：有界出站队列 + 出站字节预算、握手超时、心跳与空闲超时；
/// * 全局与单账号连接上限；
/// * 诊断只上报固定原因码，绝不带消息正文、增量文本或 token。
///
/// 帧一律用 `encodeFrame` 编码成 JSON 文本帧下发，与其它通道同一套信封。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../message_event_publisher.dart';
import '../../world_frame_sink.dart';

/// 会话可见性判定，签名与 `MembershipCheck.canRead` 一致。
typedef ConversationAccessCheck = Future<bool> Function(
  String accountId,
  String conversationId,
);

/// 一条已升级的事件流连接。与 `dart:io` 解耦，测试可注入慢/断开的传输。
abstract interface class StreamSocket {
  /// 入站帧：文本帧是 JSON 信封，二进制帧一律按协议错误处理。
  Stream<Object?> get frames;

  /// 发送一条文本帧。实现可以在此等待传输层，调用方串行发送。
  Future<void> sendText(String text);

  Future<void> close([int code = 1000, String reason = '']);
}

/// `dart:io` WebSocket 适配。
class WebSocketStreamSocket implements StreamSocket {
  WebSocketStreamSocket(this._socket);

  final WebSocket _socket;
  Stream<Object?>? _frames;

  @override
  Stream<Object?> get frames => _frames ??= _socket;

  @override
  Future<void> sendText(String text) async => _socket.add(text);

  @override
  Future<void> close([int code = 1000, String reason = '']) =>
      _socket.close(code, reason);
}

/// 实时事件流中心：持有已升级连接，并把领域事件按可见性扇出。
class StreamHub
    implements
        MessageEventPublisher,
        MessageRevisionPublisher,
        MessageReadPublisher,
        WorldFrameSink {
  StreamHub({
    required Authenticator authenticate,
    required ConversationAccessCheck canRead,
    required String hostVersion,
    Clock clock = const SystemClock(),
    int maxConnections = 64,
    int maxConnectionsPerAccount = 16,
    int maxQueuedFrames = 256,
    int maxInboundFrameChars = 64 * 1024,
    int maxOutboundBytesPerWindow = 16 << 20,
    Duration outboundWindow = const Duration(minutes: 1),
    Duration helloTimeout = const Duration(seconds: 15),
    Duration heartbeatInterval = const Duration(seconds: 30),
    Duration idleTimeout = const Duration(seconds: 120),
    Duration flushTimeout = const Duration(seconds: 2),
    Duration accessCacheTtl = const Duration(seconds: 30),
    int accessCacheEntries = 256,
    void Function(String reason)? onDrop,
    StreamSocket Function(WebSocket socket)? socketFactory,
  })  : _authenticate = authenticate,
        _canRead = canRead,
        _hostVersion = hostVersion,
        _clock = clock,
        _maxConnections = maxConnections,
        _maxConnectionsPerAccount = maxConnectionsPerAccount,
        _maxQueuedFrames = maxQueuedFrames,
        _maxInboundFrameChars = maxInboundFrameChars,
        _maxOutboundBytesPerWindow = maxOutboundBytesPerWindow,
        _outboundWindow = outboundWindow,
        _helloTimeout = helloTimeout,
        _heartbeatInterval = heartbeatInterval,
        _idleTimeout = idleTimeout,
        _flushTimeout = flushTimeout,
        _accessCacheTtl = accessCacheTtl,
        _accessCacheEntries = accessCacheEntries,
        _onDrop = onDrop,
        _socketFactory = socketFactory {
    if (maxConnections <= 0 ||
        maxConnectionsPerAccount <= 0 ||
        maxQueuedFrames <= 0 ||
        maxInboundFrameChars <= 0 ||
        maxOutboundBytesPerWindow <= 0 ||
        accessCacheEntries <= 0) {
      throw ArgumentError('事件流上限必须为正数');
    }
  }

  final Authenticator _authenticate;
  final ConversationAccessCheck _canRead;
  final String _hostVersion;
  final Clock _clock;
  final int _maxConnections;
  final int _maxConnectionsPerAccount;
  final int _maxQueuedFrames;
  final int _maxInboundFrameChars;
  final int _maxOutboundBytesPerWindow;
  final Duration _outboundWindow;
  final Duration _helloTimeout;
  final Duration _heartbeatInterval;
  final Duration _idleTimeout;
  final Duration _flushTimeout;
  final Duration _accessCacheTtl;
  final int _accessCacheEntries;
  final void Function(String reason)? _onDrop;
  final StreamSocket Function(WebSocket socket)? _socketFactory;

  final Set<_StreamConnection> _connections = <_StreamConnection>{};
  Future<void> _fanoutChain = Future<void>.value();
  int _sequence = 0;
  bool _closed = false;

  /// world 同步服务端口（v2.1 §5.6）；装配后注入，缺席时不推送任何 world 帧。
  WorldSyncPort? _worldSync;

  /// 注入 world 同步服务端口（在 `registry.boot()` 之后调用），并把自己登记为帧投递口。
  void attachWorldSync(WorldSyncPort sync) {
    _worldSync = sync;
    sync.attachSink(this);
  }

  /// 把预编码 world 帧交给匹配账号/设备的就绪连接；无匹配连接即丢弃（不缓冲）。
  @override
  void deliverWorldFrame({
    required String accountId,
    required String deviceId,
    required String encoded,
  }) {
    if (_closed) return;
    for (final connection in List<_StreamConnection>.of(_connections)) {
      if (!connection.isReady || connection.isClosing) continue;
      if (connection.accountId != accountId) continue;
      if (connection.principal.deviceId != deviceId) continue;
      connection.enqueue(encoded);
    }
  }

  /// 当前连接数（诊断用）。
  int get connectionCount => _connections.length;

  /// 是否已停止接收新连接。
  bool get isClosed => _closed;

  /// 只处理 `GET Routes.stream` 的 WebSocket upgrade。
  bool matches(String method, String path) =>
      method.toUpperCase() == 'GET' && path == Routes.stream;

  /// 升级一条连接并跑完它的会话；不向调用方抛错。
  Future<void> handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (_closed) {
        await _reject(response, HttpStatus.serviceUnavailable);
        return;
      }
      if (!matches(request.method, request.uri.path) ||
          !WebSocketTransformer.isUpgradeRequest(request)) {
        await _reject(response, HttpStatus.notFound);
        return;
      }
      final headers = <String, String>{};
      request.headers.forEach(
        (name, values) => headers[name.toLowerCase()] = values.join(','),
      );
      final hostRequest = HostRequest(
        method: 'GET',
        path: request.uri.path,
        query: request.uri.queryParameters,
        headers: headers,
      );
      Principal? principal;
      try {
        principal = await _authenticate(hostRequest);
      } catch (_) {
        principal = null;
      }
      if (principal == null) {
        await _reject(response, HttpStatus.unauthorized);
        return;
      }
      if (_connections.length >= _maxConnections ||
          _accountConnections(principal.accountId) >=
              _maxConnectionsPerAccount) {
        _drop('connection_limit');
        await _reject(response, HttpStatus.serviceUnavailable);
        return;
      }
      final WebSocket raw;
      try {
        raw = await WebSocketTransformer.upgrade(request);
      } catch (_) {
        // upgrade 失败时 HttpServer 已接管连接。
        return;
      }
      final socket = _socketFactory?.call(raw) ?? WebSocketStreamSocket(raw);
      final connection = _StreamConnection(
        hub: this,
        socket: socket,
        principal: principal,
      );
      _connections.add(connection);
      var controlGen = 0;
      try {
        controlGen =
            _worldSync?.onConnectionOpened(
              accountId: connection.accountId,
              deviceId: connection.principal.deviceId,
            ) ??
            0;
        await connection.run();
      } finally {
        _connections.remove(connection);
        _worldSync?.onConnectionClosed(
          accountId: connection.accountId,
          deviceId: connection.principal.deviceId,
          controlGen: controlGen,
        );
      }
    } catch (_) {
      // 承载层故障不影响宿主其它通道。
      _drop('upgrade_failed');
      await _reject(response, HttpStatus.internalServerError);
    }
  }

  /// 停止接收新连接并关闭全部连接（幂等）。
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final pending = List<_StreamConnection>.of(_connections);
    _connections.clear();
    await Future.wait(<Future<void>>[
      for (final connection in pending)
        connection.shutdown(1001, 'host shutdown', flush: false),
    ]);
  }

  @override
  void publishMessageEvent(Map<String, Object?> messagePayload) {
    if (_closed) return;
    final conversationId = messagePayload['conversationId'];
    if (conversationId is! String || conversationId.isEmpty) {
      _drop('invalid_message_payload');
      return;
    }
    final frame = _messageEventFrame(messagePayload, conversationId);
    if (frame == null) {
      _drop('invalid_message_payload');
      return;
    }
    _fanOut(frame, conversationId);
  }

  @override
  void publishMessageRevision(Map<String, Object?> messagePayload) {
    if (_closed) return;
    final conversationId = messagePayload['conversationId'];
    if (conversationId is! String || conversationId.isEmpty) {
      _drop('invalid_message_revision_payload');
      return;
    }
    final revision = messagePayload['revision'];
    final event = _messageEventFrame(messagePayload, conversationId);
    // 闪照正文不得进入任何广播面（C-2），修订事件同样跳过。
    if (event == null || event.kind == MessageKind.flash) {
      _drop('invalid_message_revision_payload');
      return;
    }
    if (revision is! int || revision < 1) {
      _drop('invalid_message_revision_payload');
      return;
    }
    _fanOut(
      MessageRevisionFrame(
        id: event.id,
        at: event.at,
        conversationId: event.conversationId,
        seq: event.seq,
        messageId: event.messageId,
        senderId: event.senderId,
        kind: event.kind,
        body: event.body,
        sentAt: event.sentAt,
        revision: revision,
      ),
      conversationId,
    );
  }

  @override
  void publishMessageRead({
    required String conversationId,
    required String accountId,
    required int accountReadSeq,
  }) {
    if (_closed) return;
    if (conversationId.isEmpty || accountId.isEmpty || accountReadSeq < 1) {
      _drop('invalid_message_read_payload');
      return;
    }
    final frame = MessageReadFrame(
      id: _nextFrameId('read'),
      at: _clock.now().toUtc(),
      conversationId: conversationId,
      accountReadSeq: accountReadSeq,
    );
    _fanOutToAccount(frame, conversationId, accountId);
  }

  @override
  void publishAiReplyDelta({
    required String conversationId,
    required String requestId,
    required String senderId,
    required String delta,
    required bool done,
    String? errorCode,
  }) {
    if (_closed) return;
    if (conversationId.isEmpty ||
        requestId.isEmpty ||
        senderId.isEmpty ||
        requestId.length > maxAiReplyRequestIdLength ||
        delta.length > maxAiReplyDeltaLength ||
        (errorCode != null && errorCode.length > maxAiReplyErrorCodeLength)) {
      _drop('invalid_delta_payload');
      return;
    }
    _fanOut(
      AiReplyDeltaFrame(
        id: requestId,
        at: _clock.now().toUtc(),
        conversationId: conversationId,
        requestId: requestId,
        senderId: senderId,
        delta: delta,
        done: done,
        errorCode: errorCode,
      ),
      conversationId,
    );
  }

  MessageEventFrame? _messageEventFrame(
    Map<String, Object?> payload,
    String conversationId,
  ) {
    final messageId = payload['messageId'];
    final seq = payload['seq'];
    final senderId = payload['senderId'];
    final kindRaw = payload['kind'];
    final body = payload['body'];
    final sentAtRaw = payload['sentAt'];
    if (messageId is! String || messageId.isEmpty) return null;
    if (seq is! int) return null;
    if (senderId is! String || senderId.isEmpty) return null;
    if (kindRaw is! String) return null;
    final kind = MessageKind.tryParse(kindRaw);
    if (kind == null) return null;
    if (body is! Map) return null;
    final DateTime? sentAt = switch (sentAtRaw) {
      final String raw => DateTime.tryParse(raw),
      final DateTime value => value,
      _ => null,
    };
    if (sentAt == null) return null;
    final Map<String, Object?> typedBody;
    try {
      typedBody = <String, Object?>{...body.cast<String, Object?>()};
    } catch (_) {
      return null;
    }
    return MessageEventFrame(
      id: messageId,
      at: _clock.now().toUtc(),
      conversationId: conversationId,
      seq: seq,
      messageId: messageId,
      senderId: senderId,
      kind: kind,
      body: typedBody,
      sentAt: sentAt.toUtc(),
    );
  }

  void _fanOut(Frame frame, String conversationId) {
    final String encoded;
    try {
      encoded = encodeFrame(frame);
    } catch (_) {
      // 正文含不可编码值（例如非有限数值）：整帧丢弃，不做降级。
      _drop('unencodable_frame');
      return;
    }
    _fanoutChain = _fanoutChain
        .then<void>((_) => _deliver(encoded, conversationId))
        .catchError((Object _) {
      _drop('fanout_failed');
    });
  }

  Future<void> _deliver(String encoded, String conversationId) async {
    if (_closed) return;
    for (final connection in List<_StreamConnection>.of(_connections)) {
      if (!connection.isReady || connection.isClosing) continue;
      if (!await connection.canReadConversation(conversationId)) continue;
      connection.enqueue(encoded);
    }
  }

  /// 已读上界只对同一账号可见：同账号的其它设备需要它来收敛未读，其他
  /// 成员设备则不应收到该账号的阅读进度。
  void _fanOutToAccount(
    Frame frame,
    String conversationId,
    String accountId,
  ) {
    final String encoded;
    try {
      encoded = encodeFrame(frame);
    } catch (_) {
      _drop('unencodable_frame');
      return;
    }
    _fanoutChain = _fanoutChain
        .then<void>((_) => _deliverToAccount(encoded, conversationId, accountId))
        .catchError((Object _) {
      _drop('fanout_failed');
    });
  }

  Future<void> _deliverToAccount(
    String encoded,
    String conversationId,
    String accountId,
  ) async {
    if (_closed) return;
    for (final connection in List<_StreamConnection>.of(_connections)) {
      if (!connection.isReady || connection.isClosing) continue;
      if (connection.accountId != accountId) continue;
      if (!await connection.canReadConversation(conversationId)) continue;
      connection.enqueue(encoded);
    }
  }

  int _accountConnections(String accountId) {
    var count = 0;
    for (final connection in _connections) {
      if (connection.accountId == accountId) count++;
    }
    return count;
  }

  String _nextFrameId(String prefix) => '$prefix-${++_sequence}';

  void _drop(String reason) => _onDrop?.call(reason);

  Future<void> _reject(HttpResponse response, int status) async {
    try {
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      final code = switch (status) {
        HttpStatus.unauthorized => 'unauthenticated',
        HttpStatus.serviceUnavailable => 'unavailable',
        HttpStatus.notFound => 'not_found',
        _ => 'internal',
      };
      response.write(jsonEncode(<String, Object?>{'error': code}));
      await response.close();
    } catch (_) {
      // 对端已断开；不影响宿主。
    }
  }
}

class _AccessEntry {
  _AccessEntry(this.allowed, this.expiresAt);

  final bool allowed;
  final DateTime expiresAt;
}

class _StreamConnection {
  _StreamConnection({
    required this.hub,
    required this.socket,
    required this.principal,
  }) : _lastInbound = hub._clock.now();

  final StreamHub hub;
  final StreamSocket socket;
  final Principal principal;

  String get accountId => principal.accountId;

  bool get isReady => _ready;
  bool get isClosing => _closing;

  final Queue<String> _outbound = Queue<String>();
  final Queue<Object?> _inbound = Queue<Object?>();
  final LinkedHashMap<String, _AccessEntry> _access =
      LinkedHashMap<String, _AccessEntry>();

  StreamSubscription<Object?>? _subscription;
  Timer? _helloTimer;
  Timer? _heartbeatTimer;

  /// 会话结束信号：传输层断开或宿主主动关闭时完成，让 [run] 退出并被登记处回收。
  final Completer<void> _done = Completer<void>();

  DateTime _lastInbound;
  DateTime? _windowStart;
  int _windowBytes = 0;
  bool _ready = false;
  bool _closing = false;
  bool _pumping = false;
  bool _draining = false;
  bool _finished = false;

  Future<void> run() async {
    _helloTimer = Timer(hub._helloTimeout, () {
      if (!_ready) {
        unawaited(shutdown(1002, 'hello timeout', flush: false));
      }
    });
    _heartbeatTimer = Timer.periodic(hub._heartbeatInterval, (_) => _heartbeat());
    _subscription = socket.frames.listen(
      (Object? frame) {
        _lastInbound = hub._clock.now();
        _inbound.add(frame);
        unawaited(_drainInbound());
      },
      onError: (Object _) {
        if (!_done.isCompleted) _done.complete();
      },
      onDone: () {
        if (!_done.isCompleted) _done.complete();
      },
      cancelOnError: true,
    );
    await _done.future;
    await shutdown(1000, 'closed', flush: false);
  }

  void _heartbeat() {
    if (_closing || _finished) return;
    final now = hub._clock.now();
    if (now.difference(_lastInbound) > hub._idleTimeout) {
      hub._drop('idle_timeout');
      unawaited(shutdown(1011, 'idle timeout', flush: false));
      return;
    }
    if (!_ready) return;
    enqueue(encodeFrame(PingFrame(
      id: hub._nextFrameId('hb'),
      at: now.toUtc(),
    )));
  }

  Future<void> _drainInbound() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_inbound.isNotEmpty && !_closing && !_finished) {
        await _handleInbound(_inbound.removeFirst());
      }
    } finally {
      _draining = false;
    }
  }

  Future<void> _handleInbound(Object? frame) async {
    if (_closing || _finished) return;
    if (frame is! String) {
      await _protocolError(null);
      return;
    }
    if (frame.length > hub._maxInboundFrameChars) {
      hub._drop('oversized_frame');
      await _protocolError(null);
      return;
    }
    final decoded = decodeFrame(frame);
    if (decoded.isErr) {
      await _protocolError(_peekFrameId(frame));
      return;
    }
    final value = decoded.valueOrNull;
    if (value == null) {
      await _protocolError(null);
      return;
    }
    switch (value) {
      case HelloFrame(:final id, :final accountId):
        if (_ready) {
          await _protocolError(id);
          return;
        }
        if (accountId != principal.accountId) {
          await _fatal(ErrorCode.forbidden, id, 1008, 'account mismatch');
          return;
        }
        _ready = true;
        _helloTimer?.cancel();
        _helloTimer = null;
        final now = hub._clock.now().toUtc();
        enqueue(encodeFrame(ReadyFrame(
          id: id,
          at: now,
          serverTime: now,
          hostVersion: hub._hostVersion,
        )));
      case PingFrame(:final id):
        if (!_ready) {
          await _protocolError(id);
          return;
        }
        enqueue(encodeFrame(PongFrame(id: id, at: hub._clock.now().toUtc())));
      case PongFrame(:final id):
        if (!_ready) {
          await _protocolError(id);
          return;
        }
      default:
        // 其它帧（ack/sync.request/message.send/服务端下行帧）在本通道不受理：
        // 客户端必须走既有 HTTP 路由。回一帧错误后关闭，避免"看起来已受理"。
        await _protocolError(value.id);
    }
  }

  Future<void> _protocolError(String? requestId) =>
      _fatal(ErrorCode.invalidArgument, requestId, 1002, 'protocol error');

  Future<void> _fatal(
    ErrorCode code,
    String? requestId,
    int closeCode,
    String reason,
  ) async {
    if (_closing || _finished) return;
    final frame = ErrorFrame(
      id: requestId ?? hub._nextFrameId('err'),
      at: hub._clock.now().toUtc(),
      code: code.wire,
      requestId: requestId,
    );
    // 只回一帧错误：先把帧放进队列，再置 closing，随后排空并关闭。
    final text = encodeFrame(frame);
    if (_outbound.length < hub._maxQueuedFrames) {
      _outbound.add(text);
    } else {
      hub._drop('queue_overflow');
    }
    await shutdown(closeCode, reason, flush: true);
  }

  /// 入队一帧。队列已满说明对端消费不过来：关闭连接，不无限缓冲。
  void enqueue(String text) {
    if (_closing || _finished) return;
    if (_outbound.length >= hub._maxQueuedFrames) {
      hub._drop('queue_overflow');
      unawaited(shutdown(1008, 'slow consumer', flush: false));
      return;
    }
    if (!_chargeBytes(text.length)) {
      hub._drop('outbound_budget');
      unawaited(shutdown(1008, 'outbound budget exceeded', flush: false));
      return;
    }
    _outbound.add(text);
    unawaited(_pump());
  }

  /// 出站字节预算：窗口内超限即视为失控消费者。
  bool _chargeBytes(int chars) {
    final now = hub._clock.now();
    final start = _windowStart;
    if (start == null || now.difference(start) >= hub._outboundWindow) {
      _windowStart = now;
      _windowBytes = 0;
    }
    _windowBytes += chars;
    return _windowBytes <= hub._maxOutboundBytesPerWindow;
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (_outbound.isNotEmpty && !_finished) {
        final text = _outbound.removeFirst();
        try {
          await socket.sendText(text);
        } catch (_) {
          hub._drop('send_failed');
          _outbound.clear();
          break;
        }
      }
    } finally {
      _pumping = false;
    }
  }

  Future<void> _flush() async {
    final deadline = hub._clock.now().add(hub._flushTimeout);
    while (!_finished && (_pumping || _outbound.isNotEmpty)) {
      if (hub._clock.now().isAfter(deadline)) {
        hub._drop('flush_timeout');
        _outbound.clear();
        return;
      }
      if (!_pumping && _outbound.isNotEmpty) {
        await _pump();
      } else {
        await Future<void>.delayed(Duration.zero);
      }
    }
  }

  Future<void> shutdown(
    int code,
    String reason, {
    required bool flush,
  }) async {
    if (_finished) return;
    if (_closing && !flush) return;
    _closing = true;
    _helloTimer?.cancel();
    _helloTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    if (flush) {
      await _flush();
    } else {
      _outbound.clear();
    }
    if (_finished) return;
    _finished = true;
    _inbound.clear();
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel());
    }
    try {
      await socket.close(code, reason);
    } catch (_) {
      // 对端已关闭。
    }
    if (!_done.isCompleted) _done.complete();
  }

  Future<bool> canReadConversation(String conversationId) async {
    final now = hub._clock.now();
    final cached = _access[conversationId];
    if (cached != null && cached.expiresAt.isAfter(now)) {
      return cached.allowed;
    }
    bool allowed;
    try {
      allowed = await hub._canRead(principal.accountId, conversationId);
    } catch (_) {
      allowed = false;
    }
    if (_access.length >= hub._accessCacheEntries) {
      _access.remove(_access.keys.first);
    }
    _access[conversationId] = _AccessEntry(
      allowed,
      now.add(hub._accessCacheTtl),
    );
    return allowed;
  }

  String? _peekFrameId(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['id'] is String) {
        final id = decoded['id'] as String;
        return id.isEmpty || id.length > 128 ? null : id;
      }
    } catch (_) {
      // 不是 JSON：按无 id 处理。
    }
    return null;
  }
}
