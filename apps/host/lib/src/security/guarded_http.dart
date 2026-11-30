/// 请求时校验并固定 DNS 地址的出站传输；HTTPS 推荐，兼容现有 HTTP URL。
///
/// 仅复用 UrlGuard.isBlocked 的现有地址范围，不代表完整 SSRF 范围覆盖。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'url_guard.dart';

/// 可信的连接策略。实现必须连接传入的已校验地址，不得再次解析域名。
abstract interface class PinnedConnector {
  Future<ConnectionTask<Socket>> startConnect(
    InternetAddress address,
    int port, {
    String? secureHost,
    SecurityContext? context,
  });
}

/// 原生连接：传入 InternetAddress 而非 host 字符串，避免连接时二次 DNS。
/// HTTPS 显式 secure(host:) 保留原域证书验证/SNI，绝不接受无效证书。
/// Dart secure() 移交 TCP 后，cancel 不能强制中断单个停滞握手；资源可能
/// 持续至对端断开。共享名额限制此类资源，满额时在 TCP 连接前失败关闭。
final class SocketPinnedConnector implements PinnedConnector {
  const SocketPinnedConnector();

  // Transport resource bound, not a product quota. Shared across connector
  // instances in this isolate; timeout/cancel cannot release a pending handshake.
  static const _maxActiveTlsHandshakes = 8;
  static int _activeTlsHandshakes = 0;

  @override
  Future<ConnectionTask<Socket>> startConnect(
    InternetAddress address,
    int port, {
    String? secureHost,
    SecurityContext? context,
  }) async {
    if (secureHost == null) return Socket.startConnect(address, port);
    if (_activeTlsHandshakes >= _maxActiveTlsHandshakes) {
      throw const SocketException('TLS handshake capacity exhausted');
    }
    _activeTlsHandshakes++;
    ConnectionTask<Socket> task;
    try {
      // Reserve before TCP starts, so rejection cannot create another socket.
      task = await Socket.startConnect(address, port);
    } catch (_) {
      _activeTlsHandshakes--;
      rethrow;
    }
    var cancelled = false;
    final secure = task.socket
        .then<Socket>((socket) async {
          if (cancelled) {
            socket.destroy();
            throw const _RequestExpired();
          }
          final tls = await SecureSocket.secure(
            socket,
            host: secureHost,
            context: context,
          );
          if (cancelled) {
            tls.destroy();
            throw const _RequestExpired();
          }
          return tls;
        })
        .whenComplete(() {
          // Only actual TCP/handshake settlement returns the resource slot.
          _activeTlsHandshakes--;
        });
    return ConnectionTask.fromSocket(secure, () {
      cancelled = true;
      task.cancel();
    });
  }
}

final class GuardedResponse {
  GuardedResponse({
    required this.statusCode,
    required Map<String, List<String>> headers,
    required List<int> body,
  }) : headers = Map.unmodifiable(
         headers.map(
           (key, values) => MapEntry(key, List<String>.unmodifiable(values)),
         ),
       ),
       body = List<int>.unmodifiable(body);

  final int statusCode;
  final Map<String, List<String>> headers;
  final List<int> body;
}

/// 每次请求均独立校验 URL/DNS，不信任保存配置时的校验结果。
///
/// 默认总时限 15 秒（包含 DNS、连接、TLS、响应头及响应流），响应体上限
/// 4 MiB，按交付的字节数限制；默认关闭自动解压，防止压缩后隐式膨胀。
/// 不自动重试、不跟随任何 3xx、不使用代理、不跨请求复用连接。
/// resolver / connector 是可信注入点，供无公网测试使用。
final class GuardedHttpTransport {
  GuardedHttpTransport({
    Resolver? resolver,
    SecurityContext? securityContext,
    PinnedConnector connector = const SocketPinnedConnector(),
    this.timeout = const Duration(seconds: 15),
    this.maxResponseBytes = 4 * 1024 * 1024,
    this.autoUncompress = false,
    this.allowedLocalPorts = const <int>{},
  }) : _resolve = resolver ?? InternetAddress.lookup,
       _securityContext = securityContext,
       _connector = connector {
    if (timeout <= Duration.zero || maxResponseBytes <= 0) {
      throw ArgumentError('请求时限与响应体限额必须大于零');
    }
  }

  final Resolver _resolve;
  final SecurityContext? _securityContext;
  final PinnedConnector _connector;
  final Duration timeout;
  final int maxResponseBytes;

  /// 本机模型窄例外：仅当目标为字面量 `http://127.0.0.1:<port>/...` 且端口
  /// 属于该集合时才跳过“拒绝环回”检查。集合由生产装配按当前 owner 已登记的
  /// `local_model_configs` 注入；默认空集 = 全部拒绝。localhost 别名、https、
  /// 127.0.0.0/8 其它地址、IPv6 环回和重定向仍然拒绝。该例外不绕过
  /// `UrlGuard.checkLocalEndpoint`，后者在网关调用时还会再校验登记端口。
  final Set<int> allowedLocalPorts;

  /// Opt-in transparent decompression for providers that always gzip (PR#93
  /// diagnosis). Default stays false so production responses are never silently
  /// inflated; when true the caller also advertises `Accept-Encoding: gzip` and
  /// the decompressed body is still bounded by [maxResponseBytes] (gzip-bomb
  /// protection). The compressed wire size is bounded by [maxResponseBytes] too.
  final bool autoUncompress;

  Future<Result<GuardedResponse>> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
  }) async {
    HttpClient? client;
    ConnectionTask<Socket>? connection;
    var finished = false;

    Future<Result<GuardedResponse>> perform() async {
      if ((uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty ||
          uri.hasFragment ||
          uri.userInfo.isNotEmpty ||
          uri.authority.contains('@')) {
        return err(FailureCode.forbidden, '拒绝不安全的请求 URL');
      }
      final host = uri.host.toLowerCase();
      final literal = InternetAddress.tryParse(host);
      // Only a literal 127.0.0.1 target on an explicitly allowed registered
      // port may bypass the loopback rejection. Everything else keeps the
      // original policy, including localhost aliases and other 127/8 hosts.
      final localAllowed =
          uri.scheme == 'http' &&
          host == '127.0.0.1' &&
          literal != null &&
          allowedLocalPorts.contains(uri.port);
      if (!localAllowed &&
          (host == 'localhost' || host.endsWith('.localhost'))) {
        return err(FailureCode.forbidden, '拒绝本机地址');
      }
      if (localAllowed &&
          (uri.hasQuery ||
              uri.userInfo.isNotEmpty ||
              uri.authority.contains('@'))) {
        return err(FailureCode.forbidden, '拒绝不安全的请求 URL');
      }
      final addresses = localAllowed
          ? [literal]
          : (literal == null ? await _resolve(host) : [literal]);
      // A timed-out DNS operation may complete later, but must never connect.
      if (finished) throw const _RequestExpired();
      if (addresses.isEmpty) {
        return err(FailureCode.unavailable, 'DNS 无结果');
      }
      if (!localAllowed && addresses.any(UrlGuard.isBlocked)) {
        return err(FailureCode.forbidden, '拒绝私有、环回或保留地址');
      }
      final pinned = addresses.first;
      final http = HttpClient()
        ..findProxy = ((_) => 'DIRECT')
        ..autoUncompress = false
        ..connectionTimeout = timeout;
      client = http;
      http.connectionFactory = (target, proxyHost, proxyPort) async {
        if (finished ||
            target.host.toLowerCase() != host ||
            target.port != uri.port ||
            target.scheme != uri.scheme ||
            proxyHost != null ||
            proxyPort != null) {
          throw const _RequestExpired();
        }
        final task = await _connector.startConnect(
          pinned,
          uri.port,
          secureHost: uri.scheme == 'https' ? host : null,
          context: _securityContext,
        );
        connection = task;
        if (finished) {
          task.cancel();
          // Consume possible cancellation errors on a late connection task.
          unawaited(
            task.socket.then<void>(
              (socket) => socket.destroy(),
              onError: (Object _, StackTrace _) {},
            ),
          );
          throw const _RequestExpired();
        }
        return task;
      };
      // TLS is established by the factory before any HTTP secrets are written.
      final outgoing = await http.openUrl(method, uri);
      outgoing.followRedirects = false;
      headers.forEach((name, value) => outgoing.headers.set(name, value));
      if (body != null) outgoing.add(body);
      final incoming = await outgoing.close();
      if (incoming.statusCode >= 300 && incoming.statusCode < 400) {
        return err(FailureCode.forbidden, '拒绝重定向响应');
      }
      if (incoming.contentLength > maxResponseBytes) {
        return err(FailureCode.unavailable, '响应体超过限额');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in incoming) {
        if (finished) throw const _RequestExpired();
        if (chunk.length > maxResponseBytes - bytes.length) {
          return err(FailureCode.unavailable, '响应体超过限额');
        }
        bytes.add(chunk);
      }
      var wire = bytes.takeBytes();
      // Opt-in decompression. The compressed wire body was already bounded
      // above; the inflated body is re-bounded here so a gzip bomb cannot
      // expand past maxResponseBytes. Only a response that *declares*
      // `content-encoding: gzip` AND carries the gzip magic is inflated; other
      // responses keep their raw bytes, which the caller can still reject.
      final declaredGzip =
          incoming.headers.value('content-encoding')?.trim().toLowerCase() ==
          'gzip';
      if (autoUncompress && declaredGzip && wire.length >= 3 && _isGzip(wire)) {
        try {
          final inflated = gzip.decoder
              .bind(Stream<List<int>>.value(wire))
              .fold<BytesBuilder>(BytesBuilder(), (acc, chunk) {
                if (acc.length + chunk.length > maxResponseBytes) {
                  throw const _InflaterExceeded();
                }
                acc.add(chunk);
                return acc;
              })
              .then((acc) => acc.takeBytes());
          wire = await inflated;
        } on _InflaterExceeded {
          return err(FailureCode.unavailable, '响应体超过限额');
        } catch (_) {
          // Decompression failure never surfaces provider content; callers see
          // the same safe unavailable failure as any other transport error.
          return err(FailureCode.unavailable, '响应解压失败');
        }
      }
      final responseHeaders = <String, List<String>>{};
      incoming.headers.forEach((name, values) {
        responseHeaders[name] = List.of(values);
      });
      return Ok(
        GuardedResponse(
          statusCode: incoming.statusCode,
          headers: responseHeaders,
          body: wire,
        ),
      );
    }

    try {
      return await perform().timeout(timeout);
    } on TimeoutException {
      return err(FailureCode.unavailable, '出站请求超时');
    } catch (_) {
      // Never serialize exceptions: providers may embed URL, key or payload.
      return err(FailureCode.unavailable, '出站请求失败');
    } finally {
      finished = true;
      connection?.cancel();
      client?.close(force: true);
    }
  }
}

bool _isGzip(List<int> bytes) =>
    bytes.length >= 3 &&
    bytes[0] == 0x1f &&
    bytes[1] == 0x8b &&
    bytes[2] == 0x08;

final class _InflaterExceeded implements Exception {
  const _InflaterExceeded();
}

final class _RequestExpired implements Exception {
  const _RequestExpired();
}
