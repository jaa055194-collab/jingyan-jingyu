import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/android_private_model_api.dart';
import 'package:flutter_test/flutter_test.dart';

const _key = 'sk-stream-fixture-secret';

ContentType get _eventStreamType =>
    ContentType('text', 'event-stream', charset: 'utf-8');

void main() {
  group('streaming provider reply', () {
    test(
      'emits deltas across arbitrary byte boundaries and reuses the connection',
      () async {
        final bodies = <Map<String, Object?>>[];
        final server = await _serve((request) async {
          bodies.add(jsonDecode(await utf8.decoder.bind(request).join()));
          final events = [
            'event: message\n',
            ': keep-alive\n',
            'data: {"choices":[{"delta":{"role":"assistant"},"finish_reason":null}]}\n\n',
            'data: {"choices":[{"delta":{"content":"你好，"},"finish_reason":null}]}\n\n',
            'data: {"choices":[],"usage":{"total_tokens":3}}\n\n',
            'data: {"choices":[{"delta":{"content":"我在"},"finish_reason":null}]}\n\n',
            'data: {"choices":[{"delta":{"content":"听。"},"finish_reason":"stop"}]}\n\n',
            'data: [DONE]\n\n',
          ].join();
          final bytes = utf8.encode(events);
          request.response.headers.contentType = _eventStreamType;
          // Odd-sized writes split lines, frames and multi-byte characters.
          for (var offset = 0; offset < bytes.length; offset += 3) {
            final end = offset + 3 > bytes.length ? bytes.length : offset + 3;
            request.response.add(Uint8List.sublistView(bytes, offset, end));
            await request.response.flush();
          }
          await request.response.close();
        });
        final transport = _LoopbackTransport(server);
        final api = AndroidPrivateModelApi();
        addTearDown(api.close);

        for (var turn = 0; turn < 2; turn++) {
          final deltas = await transport.run(
            () => _stream(api, server).toList(),
          );
          expect(deltas, ['你好，', '我在', '听。']);
        }
        expect(transport.clients, 1);
        expect(transport.proxyLookups, 0);
        expect(bodies, hasLength(2));
        for (final body in bodies) {
          expect(body['stream'], isTrue);
          expect(body['model'], 'local-model');
          expect((body['messages'] as List).last, {
            'role': 'user',
            'content': '当前私聊',
          });
        }
      },
    );

    test('accepts a finish_reason without a [DONE] marker', () async {
      final server = await _serve((request) async {
        await request.drain<void>();
        await _sse(request.response, [
          'data: {"choices":[{"delta":{"content":"完整"},"finish_reason":"stop"}]}\n\n',
        ]);
      });
      final transport = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      addTearDown(api.close);
      expect(await transport.run(() => _stream(api, server).toList()), ['完整']);
    });

    test(
      'a server that ignores stream:true still yields its validated body',
      () async {
        final server = await _serve((request) async {
          await request.drain<void>();
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            '{"choices":[{"message":{"role":"assistant","content":"整段回答"}}]}',
          );
          await request.response.close();
        });
        final transport = _LoopbackTransport(server);
        final api = AndroidPrivateModelApi();
        addTearDown(api.close);
        expect(await transport.run(() => _stream(api, server).toList()), [
          '整段回答',
        ]);
      },
    );

    test('rejects truncation, blank text, tool calls and credential echoes', () async {
      final server = await _serve((request) async {
        await request.drain<void>();
        switch (request.uri.path.split('/')[1]) {
          case 'truncated':
            await _sse(request.response, [
              'data: {"choices":[{"delta":{"content":"半截"},"finish_reason":null}]}\n\n',
            ]);
          case 'blank':
            await _sse(request.response, [
              'data: {"choices":[{"delta":{"content":"   "},"finish_reason":"stop"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'tools':
            await _sse(request.response, [
              'data: {"choices":[{"delta":{"tool_calls":[{"id":"tool"}]},"finish_reason":"tool_calls"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'echo':
            await _sse(request.response, [
              'data: {"choices":[{"delta":{"content":"前缀 $_key"},"finish_reason":"stop"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'broken':
            await _sse(request.response, [
              'data: {"choices":[{"delta":{"content":"$_key',
            ]);
          default:
            request.response.statusCode = HttpStatus.tooManyRequests;
            await request.response.close();
        }
      });
      final transport = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      addTearDown(api.close);
      for (final route in ['truncated', 'blank', 'tools', 'echo', 'broken']) {
        await expectLater(
          transport.run(
            () =>
                _stream(api, server, path: '/$route/chat/completions').toList(),
          ),
          throwsA(_failure(AndroidPrivateModelFailure.invalidResponse)),
          reason: route,
        );
      }
      await expectLater(
        transport.run(
          () =>
              _stream(api, server, path: '/limited/chat/completions').toList(),
        ),
        throwsA(_failure(AndroidPrivateModelFailure.rejected)),
      );
    });

    test('invalid input never opens a connection', () async {
      final server = await _serve((request) => request.response.close());
      final transport = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      addTearDown(api.close);
      await expectLater(
        transport.run(
          () => _stream(api, server, text: 'do not send $_key').toList(),
        ),
        throwsA(_failure(AndroidPrivateModelFailure.invalidInput)),
      );
      expect(transport.clients, 0);
    });

    test('one deadline covers a stream that never terminates', () async {
      final server = await _serve((request) async {
        await request.drain<void>();
        request.response.headers.contentType = _eventStreamType;
        request.response.write(
          'data: {"choices":[{"delta":{"content":"未完成的片段"},"finish_reason":null}]}\n\n',
        );
        await request.response.flush();
        await Future<void>.delayed(const Duration(seconds: 10));
      });
      final transport = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi(timeout: const Duration(seconds: 1));
      addTearDown(api.close);
      await expectLater(
        transport.run(() => _stream(api, server).toList()),
        throwsA(_failure(AndroidPrivateModelFailure.timeout)),
      );
    });

    test('close aborts an in-flight stream', () async {
      final server = await _serve((request) async {
        await request.drain<void>();
        request.response.headers.contentType = _eventStreamType;
        request.response.write(
          'data: {"choices":[{"delta":{"content":"片段"},"finish_reason":null}]}\n\n',
        );
        await request.response.flush();
        await Future<void>.delayed(const Duration(seconds: 10));
      });
      final transport = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      final pending = transport.run(() => _stream(api, server).toList());
      final rejected = expectLater(
        pending,
        throwsA(_failure(AndroidPrivateModelFailure.closed)),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      api.close();
      await rejected;
      await expectLater(
        transport.run(() => _stream(api, server).toList()),
        throwsA(_failure(AndroidPrivateModelFailure.closed)),
      );
    });

    test('6+ 轮历史原样进入流式请求体（传输层不截断）', () async {
      final bodies = <Map<String, Object?>>[];
      final server = await _serve((request) async {
        bodies.add(jsonDecode(await utf8.decoder.bind(request).join()));
        await _sse(request.response, [
          'data: {"choices":[{"delta":{"content":"收到"},"finish_reason":"stop"}]}\n\n',
          'data: [DONE]\n\n',
        ]);
      });
      final transport = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      addTearDown(api.close);
      final history = [
        for (var turn = 1; turn <= 7; turn++)
          (user: '问题$turn', assistant: '回答$turn'),
      ];
      final deltas = await transport.run(
        () => _stream(api, server, history: history).toList(),
      );
      expect(deltas, ['收到']);
      final messages = bodies.single['messages'] as List;
      // system 人格 + 7×2 历史 + 当前用户消息 = 16。
      expect(messages, hasLength(16));
      expect(messages[1], {'role': 'user', 'content': '问题1'});
      expect(messages[2], {'role': 'assistant', 'content': '回答1'});
      expect(messages[14], {'role': 'assistant', 'content': '回答7'});
      expect(messages.last, {'role': 'user', 'content': '当前私聊'});
    });
  });
}

Matcher _failure(AndroidPrivateModelFailure kind) =>
    isA<AndroidPrivateModelException>()
        .having((error) => error.kind, 'kind', kind)
        .having(
          (error) => error.toString(),
          'message',
          isNot(anyOf(contains(_key), contains('127.0.0.1'))),
        );

Stream<String> _stream(
  AndroidPrivateModelApi api,
  HttpServer server, {
  String path = '/custom/v1/chat/completions',
  String text = '当前私聊',
  List<({String user, String assistant})> history = const [
    (user: '前一轮', assistant: '前一轮回答'),
  ],
}) => api.replyStream(
  endpoint: 'https://127.0.0.1:${server.port}$path',
  model: 'local-model',
  apiKey: _key,
  persona: '你是这次选择的人格',
  text: text,
  history: history,
);

Future<HttpServer> _serve(Future<void> Function(HttpRequest) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handler);
  return server;
}

Future<void> _sse(HttpResponse response, List<String> frames) async {
  response.headers.contentType = _eventStreamType;
  for (final frame in frames) {
    response.write(frame);
    await response.flush();
  }
  await response.close();
}

/// Same loopback-only transport as the non-streaming adapter tests: production
/// code still validates an HTTPS endpoint while bytes stay on this machine.
class _LoopbackTransport extends HttpOverrides {
  _LoopbackTransport(this.server);

  final HttpServer server;
  int clients = 0;
  int proxyLookups = 0;

  Future<T> run<T>(Future<T> Function() action) =>
      HttpOverrides.runWithHttpOverrides(action, this);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    clients++;
    return super.createHttpClient(context)
      ..connectionFactory = (uri, proxyHost, proxyPort) {
        if (proxyHost != null || proxyPort != null) {
          throw StateError('Unexpected ambient proxy');
        }
        return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
      };
  }

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) {
    proxyLookups++;
    return 'PROXY 127.0.0.1:1';
  }
}
