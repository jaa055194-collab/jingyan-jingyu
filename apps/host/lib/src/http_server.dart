/// dart:io 适配层：HttpRequest ↔ HostRequest/HostResponse。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'app_update/app_release_response.dart';
import 'agent/agent_event_bus.dart';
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
  AgentEventBus? agentEvents,
}) async {
  await for (final request in server) {
    if (agentEvents != null &&
        agentEvents.matchesSse(request.method, request.uri.path)) {
      // Each Agent SSE connection is independent. Closing it never cancels
      // the broker-owned run.
      agentEvents.handleSse(request);
      continue;
    }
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
          await _write(
            response,
            const HostResponse(413, json: {'error': 'invalid_argument'}),
          );
          return;
        }
      }
      if (bytes.isNotEmpty) {
        try {
          body = jsonDecode(utf8.decode(bytes));
        } on FormatException {
          await _write(
            response,
            const HostResponse(400, json: {'error': 'invalid_argument'}),
          );
          return;
        }
      }
    }
    final headers = <String, String>{};
    request.headers.forEach(
      (name, values) => headers[name.toLowerCase()] = values.join(','),
    );
    final result = await pipeline.handle(
      HostRequest(
        method: request.method,
        path: request.uri.path,
        query: request.uri.queryParameters,
        headers: headers,
        body: body,
        remoteAddress: request.connectionInfo?.remoteAddress.address,
      ),
    );
    await _write(response, result);
  } catch (_) {
    // 下载已开始流式发送时，状态码与正文已部分写出；此时只能尽力关闭，
    // 不能再追加一个 500 响应。
    try {
      await _write(
        response,
        const HostResponse(500, json: {'error': 'internal'}),
      );
    } catch (_) {}
  }
}

Future<void> _write(HttpResponse response, HostResponse result) async {
  final filePath = result.headers[appReleaseFileHeader];
  if (filePath != null) {
    await _writeFile(response, result, filePath);
    return;
  }
  final bytes = result.bytes;
  if (bytes != null) {
    response.statusCode = result.status;
    response.headers.contentType = ContentType.parse(
      result.headers['content-type'] ?? 'application/octet-stream',
    );
    result.headers.forEach((name, value) {
      if (name == 'content-type') return;
      response.headers.set(name, value);
    });
    response.headers.contentLength = bytes.length;
    response.add(bytes);
    await response.close();
    return;
  }
  response.statusCode = result.status;
  response.headers.contentType = ContentType.json;
  result.headers.forEach(response.headers.set);
  response.write(result.encodeBody());
  await response.close();
}

/// 流式发送安装包：内部响应头（含服务器路径）在写出前剥掉，客户端只看到
/// 标准下载头。发送已开始后若读盘失败，只能关闭连接，不能再改状态码。
Future<void> _writeFile(
  HttpResponse response,
  HostResponse result,
  String filePath,
) async {
  final file = File(filePath);
  try {
    if (!await file.exists()) {
      await _write(
        response,
        const HostResponse(404, json: {'error': 'not_found'}),
      );
      return;
    }
    final length = await file.length();
    final name = result.headers[appReleaseFileNameHeader] ?? 'update.apk';
    response.statusCode = 200;
    response.headers.contentType = ContentType.parse(
      result.headers['content-type'] ?? appReleaseMimeType,
    );
    response.headers.contentLength = length;
    response.headers.set(
      'content-disposition',
      'attachment; filename="${_asciiFileName(name)}"',
    );
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.headers.set('x-content-type-options', 'nosniff');
    await response.addStream(file.openRead());
  } catch (_) {
    // 已经写出部分正文时无法再返回错误状态；关闭连接让客户端按不完整下载处理。
  }
  await response.close();
}

/// Content-Disposition 只允许可见 ASCII；不符合约定的名字退回固定文件名。
String _asciiFileName(String name) {
  final safe = name.replaceAll(RegExp(r'[^ -~]'), '_');
  if (safe.isEmpty || safe.contains('"') || safe.contains(r'\')) {
    return 'update.apk';
  }
  return safe;
}
