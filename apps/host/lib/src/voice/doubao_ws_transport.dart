/// 豆包语音 WebSocket 传输注入点（测试用本地假服务器替换真实连接）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

/// 建立 WebSocket 的可信注入点（默认 dart:io WebSocket；测试注入本地假服务器）。
typedef DoubaoWsConnector =
    Future<WebSocket> Function(Uri uri, {Map<String, String> headers});

Future<WebSocket> defaultDoubaoConnect(
  Uri uri, {
  Map<String, String> headers = const {},
}) => WebSocket.connect(uri.toString(), headers: headers);

/// 生成厂商追踪用 UUID v4 形式（随机数，不含任何凭据）。
String doubaoRandomUuid() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0F) | 0x40;
  bytes[8] = (bytes[8] & 0x3F) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}
