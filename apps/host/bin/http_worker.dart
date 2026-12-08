/// One request per process. stdin is data, never connection-policy configuration.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_net_guard/jingyu_net_guard.dart';

/// Largest raw response slice relayed in one stdout frame.
const _frameBytes = 32 * 1024;

/// One request per process, in either buffered or streaming mode.
///
/// Streaming mode is a trusted launch option (`--stream`), never request data.
/// It emits newline-delimited JSON frames on stdout:
/// `{"t":"head","statusCode":...,"headers":{...}}`, then zero or more
/// `{"t":"data","b":"<base64>"}` frames, then `{"t":"end"}`. Any rejection,
/// deadline or transport failure emits `{"t":"fail","code":"forbidden"|"unavailable"}`
/// instead. No provider body, credential or exception ever reaches stdout or
/// stderr; the parent protocol is the only observable output.
Future<void> main(List<String> args) async {
  final streaming = args.contains('--stream');
  try {
    final decodeGzip = _flag(args, '--decode-gzip');
    _flag(args, '--stream');
    const maxInput = 8 * 1024 * 1024;
    final bytes = <int>[];
    await for (final chunk in stdin) {
      if (chunk.length > maxInput - bytes.length) {
        throw const FormatException();
      }
      bytes.addAll(chunk);
    }
    final text = utf8.decode(bytes);
    if (!text.endsWith('\n') || '\n'.allMatches(text).length != 1) {
      throw const FormatException();
    }
    final input = jsonDecode(text);
    if (input is! Map<String, dynamic> ||
        input.length != 6 ||
        !input.keys.toSet().containsAll({
          'method',
          'url',
          'headers',
          'body',
          'timeout',
          'maxResponseBytes',
        }) ||
        input['method'] is! String ||
        input['url'] is! String ||
        input['headers'] is! Map<String, dynamic> ||
        (input['body'] != null && input['body'] is! String) ||
        input['timeout'] is! int ||
        (input['timeout'] as int) <= 0 ||
        input['maxResponseBytes'] is! int ||
        (input['maxResponseBytes'] as int) <= 0) {
      throw const FormatException();
    }
    final headers = <String, String>{};
    for (final entry in (input['headers'] as Map<String, dynamic>).entries) {
      if (entry.value is! String) throw const FormatException();
      headers[entry.key] = entry.value as String;
    }
    if (streaming) {
      await _streamRequest(input, headers, decodeGzip);
    } else {
      await _bufferedRequest(input, headers, decodeGzip, maxInput);
    }
  } catch (_) {
    // Never propagate exceptions, request data or stderr to the parent protocol.
    stdout.writeln(
      streaming
          ? '{"t":"fail","code":"unavailable"}'
          : '{"ok":false,"code":"unavailable"}',
    );
  }
  await stdout.flush();
  await stdout.close();
}

/// Trusted launch options only. Unknown or repeated flags are rejected so a
/// request can never smuggle connection policy through argv.
bool _flag(List<String> args, String name) {
  var seen = false;
  for (final argument in args) {
    if (argument != '--decode-gzip' && argument != '--stream') {
      throw const FormatException();
    }
    if (argument == name) {
      if (seen) throw const FormatException();
      seen = true;
    }
  }
  return seen;
}

Future<void> _bufferedRequest(
  Map<String, dynamic> input,
  Map<String, String> headers,
  bool decodeGzip,
  int maxInput,
) async {
  // No resolver, connector, trust store or local-address override is accepted.
  final transport = GuardedHttpTransport(
    timeout: Duration(microseconds: input['timeout'] as int),
    maxResponseBytes: input['maxResponseBytes'] as int,
    autoUncompress: decodeGzip,
  );
  final result = await transport.request(
    input['method'] as String,
    Uri.parse(input['url'] as String),
    headers: headers,
    body: input['body'] == null
        ? null
        : base64Decode(input['body'] as String),
  );
  final Map<String, Object?> response;
  if (result.isOk) {
    final value = result.value;
    response = {
      'ok': true,
      'statusCode': value.statusCode,
      'headers': value.headers,
      'body': base64Encode(value.body),
    };
  } else {
    response = {
      'ok': false,
      'code': result.failureOrNull!.code == FailureCode.forbidden
          ? 'forbidden'
          : 'unavailable',
    };
  }
  final encoded = utf8.encode('${jsonEncode(response)}\n');
  if (encoded.length > maxInput) throw const FormatException();
  stdout.add(encoded);
}

/// Streaming sibling of [GuardedHttpTransport.request] with the same guards:
/// scheme/credential/fragment rejection, no loopback exception at all, DNS
/// results pinned through [SocketPinnedConnector], no proxy, no redirects, a
/// bounded response size and one overall deadline. Only the relay differs: the
/// response body is forwarded frame by frame instead of being buffered.
Future<void> _streamRequest(
  Map<String, dynamic> input,
  Map<String, String> headers,
  bool decodeGzip,
) async {
  final timeout = Duration(microseconds: input['timeout'] as int);
  final maxResponseBytes = input['maxResponseBytes'] as int;
  final uri = Uri.parse(input['url'] as String);
  HttpClient? client;
  ConnectionTask<Socket>? connection;
  var finished = false;

  Future<void> emit(Map<String, Object?> frame) async {
    stdout.add(utf8.encode('${jsonEncode(frame)}\n'));
    await stdout.flush();
  }

  Future<void> fail(String code) async {
    if (finished) return;
    finished = true;
    connection?.cancel();
    client?.close(force: true);
    await emit({'t': 'fail', 'code': code});
  }

  try {
    if ((uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        uri.authority.contains('@')) {
      return await fail('forbidden');
    }
    final host = uri.host.toLowerCase();
    // The streaming worker is the cloud worker: it has no loopback exception.
    if (host == 'localhost' || host.endsWith('.localhost')) {
      return await fail('forbidden');
    }
    final literal = InternetAddress.tryParse(host);
    final addresses = literal == null
        ? await InternetAddress.lookup(host)
        : [literal];
    // A timed-out DNS operation may complete later, but must never connect.
    if (finished) return;
    if (addresses.isEmpty) return await fail('unavailable');
    if (addresses.any(UrlGuard.isBlocked)) return await fail('forbidden');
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
        throw const _WorkerExpired();
      }
      final task = await const SocketPinnedConnector().startConnect(
        pinned,
        uri.port,
        secureHost: uri.scheme == 'https' ? host : null,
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
        throw const _WorkerExpired();
      }
      return task;
    };
    // TLS is established by the factory before any HTTP secrets are written.
    final outgoing = await http.openUrl(input['method'] as String, uri);
    outgoing.followRedirects = false;
    headers.forEach((name, value) => outgoing.headers.set(name, value));
    final body = input['body'] == null
        ? null
        : base64Decode(input['body'] as String);
    if (body != null) outgoing.add(body);
    final incoming = await outgoing.close();
    if (incoming.statusCode >= 300 && incoming.statusCode < 400) {
      return await fail('forbidden');
    }
    if (incoming.contentLength > maxResponseBytes) {
      return await fail('unavailable');
    }
    final responseHeaders = <String, List<String>>{};
    incoming.headers.forEach((name, values) {
      responseHeaders[name] = List.of(values);
    });
    await emit({
      't': 'head',
      'statusCode': incoming.statusCode,
      'headers': responseHeaders,
    });

    var wireBytes = 0;
    Stream<List<int>> source = incoming.map((chunk) {
      wireBytes += chunk.length;
      if (wireBytes > maxResponseBytes) throw const _WorkerExceeded();
      return chunk;
    });
    if (decodeGzip &&
        incoming.headers.value('content-encoding')?.trim().toLowerCase() ==
            'gzip') {
      source = source.transform(gzip.decoder);
    }
    var delivered = 0;
    await for (final chunk in source) {
      if (finished) return;
      if (chunk.length > maxResponseBytes - delivered) {
        return await fail('unavailable');
      }
      delivered += chunk.length;
      for (var offset = 0; offset < chunk.length; offset += _frameBytes) {
        final end = offset + _frameBytes > chunk.length
            ? chunk.length
            : offset + _frameBytes;
        await emit({'t': 'data', 'b': base64Encode(chunk.sublist(offset, end))});
      }
    }
    finished = true;
    await emit({'t': 'end'});
  } on _WorkerExpired {
    return await fail('unavailable');
  } on _WorkerExceeded {
    return await fail('unavailable');
  } catch (_) {
    // Exceptions may embed URL, key or payload: report one safe frame only.
    return await fail('unavailable');
  } finally {
    finished = true;
    connection?.cancel();
    client?.close(force: true);
  }
}

final class _WorkerExpired implements Exception {
  const _WorkerExpired();
}

final class _WorkerExceeded implements Exception {
  const _WorkerExceeded();
}
