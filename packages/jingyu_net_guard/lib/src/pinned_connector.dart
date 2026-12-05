/// Trusted socket connection to an address already approved by UrlGuard.
library;

import 'dart:async';
import 'dart:io';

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

final class _RequestExpired implements Exception {
  const _RequestExpired();
}
