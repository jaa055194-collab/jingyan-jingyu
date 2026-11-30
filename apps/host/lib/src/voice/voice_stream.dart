/// 语音实时会话的 WebSocket 承载层（阶段七，FR-32/FR-34）。
///
/// 与 `dart:io` 解耦：业务服务只看到 [VoiceSocket]（文本/二进制帧收发），
/// 传输层负责 upgrade、Bearer 认证与 404/401 的探针防护。
///
/// 只有 `serve(..., voiceStreams: ...)` 在确认是 WebSocket upgrade 且路径命中
/// [VoiceSessionHub] 时才调用 [VoiceStreamServer.handle]；普通 HTTP 路由仍走
/// 既有 [Pipeline]，两条通道互不影响。
library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

/// 一条已建立的实时语音连接。
abstract interface class VoiceSocket {
  /// 收到文本帧（控制 JSON）或二进制帧（数据体）。
  Stream<Object?> get frames;

  Future<void> sendText(String text);

  Future<void> sendBytes(List<int> bytes);

  Future<void> close([int code = 1000, String reason = '']);
}

/// 一个实时语音会话处理器（1v1 通话或群语音房）。
abstract interface class VoiceSessionHandler {
  /// 路由模式，必须取自 `Routes`，参数写作 `{name}`。
  String get routePattern;

  /// 升级前的授权：返回 false 统一按 404 处理，避免探测他人资源。
  Future<bool> authorize({
    required Principal principal,
    required Map<String, String> pathParams,
  });

  /// 升级后的会话循环；抛错由传输层关闭连接并记 1011。
  Future<void> handleSession({
    required VoiceSocket socket,
    required Principal principal,
    required Map<String, String> pathParams,
  });
}

class _VoiceRoute {
  _VoiceRoute(this.method, this.pattern, this.handler)
    : segments = pattern.split('/').where((s) => s.isNotEmpty).toList();

  final String method;
  final String pattern;
  final VoiceSessionHandler handler;
  final List<String> segments;

  Map<String, String>? match(String path) {
    final actual = path.split('/').where((s) => s.isNotEmpty).toList();
    if (actual.length != segments.length) return null;
    final params = <String, String>{};
    for (var i = 0; i < segments.length; i++) {
      final expected = segments[i];
      if (expected.startsWith('{') && expected.endsWith('}')) {
        params[expected.substring(1, expected.length - 1)] = Uri.decodeComponent(
          actual[i],
        );
      } else if (expected != actual[i]) {
        return null;
      }
    }
    return params;
  }
}

/// 实时语音路由表：按路径分发到 [VoiceSessionHandler]。
class VoiceSessionHub {
  final List<_VoiceRoute> _routes = <_VoiceRoute>[];

  void register(VoiceSessionHandler handler) {
    final route = _VoiceRoute('GET', handler.routePattern, handler);
    for (final existing in _routes) {
      if (existing.pattern == route.pattern) {
        throw StateError('实时语音路由重复：${route.pattern}');
      }
    }
    _routes.add(route);
  }

  bool matches(String method, String path) => _match(method, path) != null;

  ({VoiceSessionHandler handler, Map<String, String> pathParams})? _match(
    String method,
    String path,
  ) {
    if (method.toUpperCase() != 'GET') return null;
    for (final route in _routes) {
      final params = route.match(path);
      if (params != null) {
        return (handler: route.handler, pathParams: params);
      }
    }
    return null;
  }

  /// 只为测试与诊断。
  List<String> describe() => [
    for (final route in _routes) '${route.method} ${route.pattern}',
  ];
}

/// 把 `dart:io` WebSocket 适配成 [VoiceSocket]。
class WebSocketVoiceSocket implements VoiceSocket {
  WebSocketVoiceSocket(this._socket);

  final WebSocket _socket;
  Stream<Object?>? _frames;

  @override
  Stream<Object?> get frames => _frames ??= _socket;

  @override
  Future<void> sendText(String text) async => _socket.add(text);

  @override
  Future<void> sendBytes(List<int> bytes) async => _socket.add(bytes);

  @override
  Future<void> close([int code = 1000, String reason = '']) =>
      _socket.close(code, reason);
}

/// WebSocket upgrade 处理器。
class VoiceStreamServer {
  VoiceStreamServer({required this.hub, required this.authenticate});

  final VoiceSessionHub hub;

  /// 与 HTTP 管线同一个 Authenticator（Bearer → Principal）。
  final Authenticator authenticate;

  Future<void> handle(HttpRequest request) async {
    final response = request.response;
    final match = hub._match(request.method, request.uri.path);
    if (match == null || !WebSocketTransformer.isUpgradeRequest(request)) {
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
      principal = await authenticate(hostRequest);
    } catch (_) {
      principal = null;
    }
    if (principal == null) {
      await _reject(response, HttpStatus.unauthorized);
      return;
    }
    bool authorized;
    try {
      authorized = await match.handler.authorize(
        principal: principal,
        pathParams: match.pathParams,
      );
    } catch (_) {
      authorized = false;
    }
    if (!authorized) {
      // 不存在与无权统一 404，避免探测。
      await _reject(response, HttpStatus.notFound);
      return;
    }
    final WebSocket socket;
    try {
      socket = await WebSocketTransformer.upgrade(request);
    } catch (_) {
      // upgrade 失败时 HttpServer 已接管连接。
      return;
    }
    final voiceSocket = WebSocketVoiceSocket(socket);
    try {
      await match.handler.handleSession(
        socket: voiceSocket,
        principal: principal,
        pathParams: match.pathParams,
      );
      await voiceSocket.close(1000, 'session ended');
    } catch (_) {
      await voiceSocket.close(1011, 'session failed');
    }
  }

  Future<void> _reject(HttpResponse response, int status) async {
    try {
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      response.write('{"error":"${status == 401 ? 'unauthenticated' : 'not_found'}"}');
      await response.close();
    } catch (_) {
      // 连接可能已被对端关闭；不影响宿主。
    }
  }
}

/// 平凡实现：没有语音会话时 `serve` 不需要的分发器。
class EmptyVoiceSessionHub extends VoiceSessionHub {}
