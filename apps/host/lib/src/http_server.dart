/// dart:io 适配层：HttpRequest ↔ HostRequest/HostResponse。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'stream/stream_hub.dart';
import 'voice/voice_stream.dart';

/// 请求体上限（JSON 接口）。附件走分片上传，不走这里（FR-62）。
const int maxJsonBodyBytes = 1 << 20;

/// 把 [pipeline] 挂到 [server] 上。
///
/// 语音实时会话（1v1 通话/群语音房）走 WebSocket upgrade：只有路径在
/// [VoiceStreamServer.hub] 中命中时才交给它；其它请求（含普通 HTTP）仍走
/// [pipeline]，两条通道互不影响。
///
/// [streams] 是普通消息/AI 增量的实时事件流：只接管 `GET Routes.stream` 的
/// upgrade，其余一律走 [pipeline]。
Future<void> serve(
  HttpServer server,
  Pipeline pipeline, {
  VoiceStreamServer? voiceStreams,
  StreamHub? streams,
}) async {
  await for (final request in server) {
    if (voiceStreams != null &&
        WebSocketTransformer.isUpgradeRequest(request) &&
        voiceStreams.hub.matches(request.method, request.uri.path)) {
      // 不 await：每个通话/语音房连接独立长跑。
      voiceStreams.handle(request);
      continue;
    }
    if (streams != null &&
        WebSocketTransformer.isUpgradeRequest(request) &&
        streams.matches(request.method, request.uri.path)) {
      // 不 await：每条事件流连接独立长跑。
      streams.handle(request);
      continue;
    }
    // 不 await：并发处理请求。
    _handle(request, pipeline);
  }
}

Future<void> _handle(HttpRequest request, Pipeline pipeline) async {
  final response = request.response;
  try {
    Object? body;
    if (request.method != 'GET' && request.method != 'HEAD') {
      final bytes = <int>[];
      await for (final chunk in request) {
        bytes.addAll(chunk);
        if (bytes.length > maxJsonBodyBytes) {
          await _write(response, const HostResponse(413, json: {'error': 'invalid_argument'}));
          return;
        }
      }
      if (bytes.isNotEmpty) {
        try {
          body = jsonDecode(utf8.decode(bytes));
        } on FormatException {
          await _write(response, const HostResponse(400, json: {'error': 'invalid_argument'}));
          return;
        }
      }
    }
    final headers = <String, String>{};
    request.headers.forEach((name, values) => headers[name.toLowerCase()] = values.join(','));
    final result = await pipeline.handle(HostRequest(
      method: request.method,
      path: request.uri.path,
      query: request.uri.queryParameters,
      headers: headers,
      body: body,
      remoteAddress: request.connectionInfo?.remoteAddress.address,
    ));
    await _write(response, result);
  } catch (_) {
    await _write(response, const HostResponse(500, json: {'error': 'internal'}));
  }
}

Future<void> _write(HttpResponse response, HostResponse result) async {
  response.statusCode = result.status;
  response.headers.contentType = ContentType.json;
  result.headers.forEach(response.headers.set);
  response.write(result.encodeBody());
  await response.close();
}
