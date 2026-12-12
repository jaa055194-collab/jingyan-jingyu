import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show McpTransport, SseParser, mcpProtocolVersion;
import 'package:jingyu_core/jingyu_core.dart';

import '../security/guarded_http.dart';

typedef AgentMcpHttp =
    Future<Result<GuardedResponse>> Function(
      String method,
      Uri uri, {
      Map<String, String> headers,
      List<int>? body,
    });

/// One bounded guarded POST per MCP message; no persistent connection.
final class AgentMcpHttpTransport implements McpTransport {
  AgentMcpHttpTransport({required Uri endpoint, required AgentMcpHttp http})
    : _endpoint = endpoint,
      _http = http;

  final Uri _endpoint;
  final AgentMcpHttp _http;
  final _messages = StreamController<Map<String, dynamic>>();
  final _closed = Completer<void>();
  String? _sessionId;
  String? _protocolVersion;
  final _listCursors = <String>{};
  Future<void> _lastPost = Future<void>.value();

  @override
  Stream<Map<String, dynamic>> get messages => _messages.stream;

  @override
  Future<void> get closed => _closed.future;

  @override
  Future<void> send(Map<String, dynamic> message) {
    // McpClient sends notifications/initialized without awaiting it. Serialize
    // so the server receives it before the first discovery request.
    return _lastPost = _lastPost.then((_) => _post(message));
  }

  Future<void> _post(Map<String, dynamic> message) async {
    if (_closed.isCompleted) return;
    final method = message['method'];
    final id = method is String ? message['id'] : null;
    try {
      if (method == 'tools/list' && message['params'] is Map<String, dynamic>) {
        final params = message['params'] as Map<String, dynamic>;
        final cursor = params['cursor'];
        if (cursor == null) _listCursors.clear();
        if (cursor is String &&
            (cursor.length > 4096 ||
                _listCursors.length >= 8 ||
                !_listCursors.add(cursor))) {
          _fail(id);
          return;
        }
      }
      final result = await _http(
        'POST',
        _endpoint,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json, text/event-stream',
          'mcp-session-id': ?_sessionId,
          'mcp-protocol-version': ?_protocolVersion,
        },
        body: utf8.encode(jsonEncode(message)),
      );
      if (_closed.isCompleted) return;
      if (result.isErr ||
          result.value.statusCode < 200 ||
          result.value.statusCode >= 300) {
        _fail(id);
        if (method == 'notifications/initialized') await close();
        return;
      }
      final response = result.value;
      final session = _header(response, 'mcp-session-id');
      if (session != null && RegExp(r'^[!-~]{1,1024}$').hasMatch(session)) {
        _sessionId ??= session;
      }
      if (response.statusCode == 202 || response.statusCode == 204) return;
      // Replies to server requests cannot start a second chain of requests.
      if (method is! String) return;
      final mediaType = _header(
        response,
        'content-type',
      )?.split(';').first.trim().toLowerCase();
      if (mediaType == 'text/event-stream') {
        final parser = SseParser();
        // Feed complete lines to keep the harness parser's buffer small.
        final body = utf8.decode(response.body, allowMalformed: true);
        var start = 0;
        while (start < body.length) {
          final end = body.indexOf('\n', start);
          if (end < 0) break;
          final line = body.substring(start, end + 1);
          for (final event in parser.push(utf8.encode(line))) {
            _decode(event.data, method, id);
          }
          start = end + 1;
        }
      } else {
        _decode(utf8.decode(response.body), method, id);
      }
    } catch (_) {
      _fail(id);
      if (method == 'notifications/initialized') await close();
    }
  }

  static String? _header(GuardedResponse response, String name) {
    for (final entry in response.headers.entries) {
      if (entry.key.toLowerCase() == name) return entry.value.singleOrNull;
    }
    return null;
  }

  void _decode(String body, String method, Object? id) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return;
    }
    for (final entry in decoded is List ? decoded : [decoded]) {
      if (entry is! Map<String, dynamic> || entry['jsonrpc'] != '2.0') continue;
      if (entry['method'] is! String) {
        final responseId = entry['id'];
        if (id == null || (responseId is! int && responseId is! String)) {
          continue;
        }
        if (entry.containsKey('error')) {
          _fail(responseId);
          continue;
        }
        // Validate the matching response. The client ignores other ids.
        if (responseId != id) {
          if (!_messages.isClosed) _messages.add(entry);
          continue;
        }
        final result = entry['result'];
        if (method == 'initialize') {
          if (result is! Map<String, dynamic> ||
              result['protocolVersion'] != mcpProtocolVersion) {
            _fail(id);
            continue;
          }
          _protocolVersion = mcpProtocolVersion;
        }
        if (method == 'tools/list' && !_validList(result)) {
          _fail(id);
          continue;
        }
      }
      if (!_messages.isClosed) _messages.add(entry);
    }
  }

  static bool _validList(Object? result) {
    if (result is! Map<String, dynamic> || result['tools'] is! List) {
      return false;
    }
    final cursor = result['nextCursor'];
    return (cursor == null || cursor is String) &&
        (result['tools'] as List).every(
          (tool) =>
              tool is Map<String, dynamic> &&
              tool['name'] is String &&
              (tool['name'] as String).isNotEmpty &&
              tool['inputSchema'] is Map<String, dynamic>,
        );
  }

  void _fail(Object? id) {
    if (id == null || _messages.isClosed) return;
    _messages.add({
      'jsonrpc': '2.0',
      'id': id,
      'error': {'code': -32603, 'message': 'MCP request failed'},
    });
  }

  @override
  Future<void> close() async {
    if (_closed.isCompleted) return;
    _sessionId = null;
    _closed.complete();
    unawaited(_messages.close());
  }
}
