import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/agent_model_online.dart';
import 'package:client_flutter/net/android_private_model_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_model.dart';

const _key = 'agent-online-fixture-secret-key';
const _path = '/v1/chat/completions';
const _host = '127.0.0.1';
const _promptMarker = 'private-prompt-marker';
const _bodyMarker = 'provider-body-marker';

final _eventStreamType = ContentType('text', 'event-stream', charset: 'utf-8');

const _weatherSpec = AgentToolSpec(
  name: 'mcp__local__weather',
  description: '读取天气',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'city': <String, Object?>{'type': 'string'},
    },
    'required': <Object?>['city'],
    'additionalProperties': false,
  },
);

AgentModelTool _weatherTool() => AgentModelTool(
  name: 'mcp__local__weather',
  description: '读取天气',
  inputSchema: const <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'city': <String, Object?>{'type': 'string'},
    },
    'required': <Object?>['city'],
    'additionalProperties': false,
  },
);

AgentModelRequest _textRequest({
  bool stream = false,
  List<AgentModelTool> tools = const <AgentModelTool>[],
  String text = '你好',
}) => AgentModelRequest(
  model: 'online-model',
  messages: <AgentModelMessage>[
    AgentModelMessage.system('你是助手'),
    AgentModelMessage.user(text),
  ],
  tools: tools,
  stream: stream,
);

void main() {
  final noLeak = isNot(
    anyOf(
      contains(_key),
      contains(_host),
      contains(_promptMarker),
      contains(_bodyMarker),
    ),
  );

  Matcher agentError(AgentModelFailure kind, {String? code}) =>
      isA<AgentModelException>()
          .having((error) => error.kind, 'kind', kind)
          .having((error) => error.code, 'code', code)
          .having((error) => error.toString(), 'toString', noLeak);

  group('endpoint contract', () {
    test(
      'canonical HTTPS endpoint rules are shared with AndroidPrivateModelApi',
      () {
        const valid =
            'https://api.example.test:8443/custom/v1/chat/completions';
        final parsed = parseAgentModelEndpoint(valid);
        expect(parsed.toString(), valid);
        expect(parsed.host, 'api.example.test');
        expect(parsed.port, 8443);
        expect(AndroidPrivateModelApi.parseEndpoint(valid), parsed);

        for (final invalid in <String>[
          '',
          'http://127.0.0.1/v1/chat/completions',
          '//api.example.test/v1/chat/completions',
          'https:///v1/chat/completions',
          'https://api.example.test/v1',
          'https://api.example.test/v1/chat/completions/',
          'https://$_key@api.example.test/v1/chat/completions',
          'https://@api.example.test/v1/chat/completions',
          'https://api.example.test/v1/chat/completions?',
          'https://api.example.test/v1/chat/completions?key=$_key',
          'https://api.example.test/v1/chat/completions#',
          'https://api.example.test:0/v1/chat/completions',
          'https://api.example.test:65536/v1/chat/completions',
          'https://api.example.test:/v1/chat/completions',
          'https://api.example.test/v1/../chat/completions',
          'https://api.example.test/%2e%2e/chat/completions',
          'https://api.example.test/%2Fprefix/chat/completions',
          r'https://api.example.test\another.test/v1/chat/completions',
          'https://api.example.test/v1/chat/completions\n',
          'https://api.example.test/v1/chat/completions ',
        ]) {
          expect(
            () => parseAgentModelEndpoint(invalid),
            throwsA(
              isA<FormatException>().having((e) => e.source, 'source', isNull),
            ),
            reason: invalid,
          );
          expect(
            () => AndroidPrivateModelApi.parseEndpoint(invalid),
            throwsA(
              isA<FormatException>().having((e) => e.source, 'source', isNull),
            ),
            reason: invalid,
          );
        }
      },
    );
  });

  group('buffered single-turn transport', () {
    test(
      'complete sends one direct POST and decodes the structured text turn',
      () async {
        final requests = <Map<String, Object?>>[];
        final server = await _serve((request) async {
          final body = await _readBody(request);
          requests.add(<String, Object?>{
            'method': request.method,
            'path': request.uri.toString(),
            'authorization': request.headers.value(
              HttpHeaders.authorizationHeader,
            ),
            'accept': request.headers.value(HttpHeaders.acceptHeader),
            'acceptEncoding': request.headers.value(
              HttpHeaders.acceptEncodingHeader,
            ),
            'contentType': request.headers.contentType?.mimeType,
            'body': body,
          });
          await _json(
            request.response,
            _stopResponse(
              '整段回答',
              usage: <String, Object?>{
                'prompt_tokens': 5,
                'completion_tokens': 7,
                'total_tokens': 12,
              },
            ),
          );
        });
        final traffic = _LoopbackTransport(server);
        final adapter = AgentModelOnlineAdapter();
        addTearDown(adapter.close);

        final result = await traffic.run(
          () => adapter.complete(
            endpoint: _uri(server),
            apiKey: _key,
            request: _textRequest(text: _promptMarker),
          ),
        );

        expect(result.text, '整段回答');
        expect(result.finishReason, AgentModelFinishReason.stop);
        expect(result.toolCalls, isEmpty);
        expect(result.isComplete, isTrue);
        expect(result.usage?.totalTokens, 12);
        expect(requests, hasLength(1));
        expect(requests.single, <String, Object?>{
          'method': 'POST',
          'path': _path,
          'authorization': 'Bearer $_key',
          'accept': 'application/json, text/event-stream',
          'acceptEncoding': 'identity',
          'contentType': 'application/json',
          'body': <String, Object?>{
            'model': 'online-model',
            'stream': false,
            'messages': <Object?>[
              <String, Object?>{'role': 'system', 'content': '你是助手'},
              <String, Object?>{'role': 'user', 'content': _promptMarker},
            ],
            'max_tokens': 512,
            'temperature': 0,
          },
        });
        expect(traffic.proxyLookups, 0);
        expect(traffic.clients, 1);
      },
    );

    test('complete with request.stream consumes the SSE path and returns the result', () async {
      final bodies = <Map<String, Object?>>[];
      final server = await _serve((request) async {
        bodies.add(await _readBody(request));
        await _sse(request.response, <String>[
          'data: {"choices":[{"delta":{"content":"流式"},"finish_reason":null}]}\n\n',
          'data: {"choices":[{"delta":{"content":"回答"},"finish_reason":"stop"}]}\n\n',
          'data: [DONE]\n\n',
        ]);
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);

      final result = await traffic.run(
        () => adapter.complete(
          endpoint: _uri(server),
          apiKey: _key,
          request: _textRequest(stream: true),
        ),
      );

      expect(result.text, '流式回答');
      expect(result.finishReason, AgentModelFinishReason.stop);
      expect(bodies.single['stream'], isTrue);
    });

    test(
      'one direct client is reused across turns with no proxy or other host',
      () async {
        final seen = <String>[];
        final server = await _serve((request) async {
          seen.add(request.uri.toString());
          await _readBody(request);
          await _json(request.response, _stopResponse('ok'));
        });
        final traffic = _LoopbackTransport(server);
        final adapter = AgentModelOnlineAdapter();
        addTearDown(adapter.close);

        await traffic.run(() async {
          final first = await adapter.complete(
            endpoint: _uri(server),
            apiKey: _key,
            request: _textRequest(),
          );
          final second = await adapter.complete(
            endpoint: _uri(server),
            apiKey: _key,
            request: _textRequest(),
          );
          expect(first.text, 'ok');
          expect(second.text, 'ok');
        });

        expect(seen, <String>[_path, _path]);
        expect(traffic.clients, 1);
        expect(traffic.proxyLookups, 0);
        // The second turn reuses the pooled connection: one factory call only.
        expect(traffic.requestedUris, <Uri>[_uri(server)]);
      },
    );
  });

  group('streaming single-turn transport', () {
    test(
      'non-SSE JSON body falls back to the core decoder with tools',
      () async {
        final bodies = <Map<String, Object?>>[];
        final server = await _serve((request) async {
          bodies.add(await _readBody(request));
          await _json(
            request.response,
            _toolCallsResponse(<Map<String, Object?>>[
              _wireCall('call-weather', 'mcp__local__weather', '{"city":"上海"}'),
            ], content: '先查天气。'),
          );
        });
        final traffic = _LoopbackTransport(server);
        final adapter = AgentModelOnlineAdapter();
        addTearDown(adapter.close);

        final events = await traffic.run(
          () => adapter
              .stream(
                endpoint: _uri(server),
                apiKey: _key,
                request: _textRequest(
                  stream: true,
                  tools: <AgentModelTool>[_weatherTool()],
                ),
              )
              .toList(),
        );

        final completed = _completedWith(events);
        expect(events, hasLength(1), reason: 'a buffered body has no deltas');
        expect(completed.result.text, '先查天气。');
        expect(completed.result.finishReason, AgentModelFinishReason.toolCalls);
        final call = completed.result.toolCalls.single;
        expect(call.id, 'call-weather');
        expect(call.name, 'mcp__local__weather');
        expect(call.argumentsJson, '{"city":"上海"}');
        expect(bodies.single['stream'], isTrue);
        expect(bodies.single['tools'], hasLength(1));
        expect(bodies.single['tool_choice'], 'auto');
      },
    );

    test('streamed text handles CRLF, comments, event fields, multi-line data, usage and split UTF-8', () async {
      final server = await _serve((request) async {
        await _readBody(request);
        await _sse(request.response, <String>[
          ': keep-alive\r\n\r\n',
          'event: message\r\nid: 7\r\nretry: 1000\r\n',
          'data: {"choices":[{"delta":{"role":"assistant"},"finish_reason":null}]}\r\n\r\n',
          'data: {"choices":[{"delta":{"content":"你好，"}}]}\r\n\r\n',
          'data: {"choices":[{"delta":\r\ndata: {"content":"世界"}}]}\r\n\r\n',
          'data: {"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":4,"total_tokens":7}}\r\n\r\n',
          'data: {"choices":[{"delta":{"content":"！"},"finish_reason":"stop"}]}\r\n\r\n',
          'data: [DONE]\r\n\r\n',
        ], chunk: 3);
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);

      final events = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server),
              apiKey: _key,
              request: _textRequest(stream: true),
            )
            .toList(),
      );

      expect(_textDeltas(events), <String>['你好，', '世界', '！']);
      expect(_terminalCount(events), 1);
      final completed = _completedWith(events);
      expect(completed.result.text, '你好，世界！');
      expect(completed.result.finishReason, AgentModelFinishReason.stop);
      expect(completed.result.toolCalls, isEmpty);
      expect(completed.result.usage?.promptTokens, 3);
      expect(completed.result.usage?.completionTokens, 4);
      expect(completed.result.usage?.totalTokens, 7);
      final usageEvents = events.whereType<AgentModelUsageEvent>().toList();
      expect(usageEvents, hasLength(1));
      expect(usageEvents.single.usage.totalTokens, 7);
    });

    test('streamed tool calls aggregate id/name/argument fragments across interleaved indexes', () async {
      final server = await _serve((request) async {
        await _readBody(request);
        await _sse(request.response, <String>[
          'data: {"choices":[{"delta":{"content":"先查两个城市。"}}]}\n\n',
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-shanghai","type":"function","function":{"name":"mcp__local__"}},{"index":1,"id":"call-beijing","type":"function","function":{"name":"mcp__local__weather"}}]}}]}\n\n',
          'data: {"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{\\"city\\":\\"北"}}]}}]}\n\n',
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"weather","arguments":"{\\"ci"}}]}}]}\n\n',
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"ty\\":\\"上海\\"}"}},{"index":1,"function":{"arguments":"京\\"}"}}]}}]}\n\n',
          'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n',
          'data: [DONE]\n\n',
        ]);
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);

      final events = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server),
              apiKey: _key,
              request: _textRequest(
                stream: true,
                tools: <AgentModelTool>[_weatherTool()],
              ),
            )
            .toList(),
      );

      expect(_textDeltas(events), <String>['先查两个城市。']);
      final fragments = events
          .whereType<AgentModelToolCallDelta>()
          .map((e) => (e.index, e.id, e.name, e.argumentsDelta))
          .toList();
      expect(fragments, <(int, String?, String?, String)>[
        (0, 'call-shanghai', 'mcp__local__', ''),
        (1, 'call-beijing', 'mcp__local__weather', ''),
        (1, null, null, '{"city":"北'),
        (0, null, 'weather', '{"ci'),
        (0, null, null, 'ty":"上海"}'),
        (1, null, null, '京"}'),
      ]);
      final completed = _completedWith(events);
      expect(completed.result.text, '先查两个城市。');
      expect(completed.result.finishReason, AgentModelFinishReason.toolCalls);
      expect(completed.result.isComplete, isTrue);
      expect(completed.result.toolCalls.map((c) => c.toJson()), <Object?>[
        <String, Object?>{
          'id': 'call-shanghai',
          'name': 'mcp__local__weather',
          'argumentsJson': '{"city":"上海"}',
          'index': 0,
        },
        <String, Object?>{
          'id': 'call-beijing',
          'name': 'mcp__local__weather',
          'argumentsJson': '{"city":"北京"}',
          'index': 1,
        },
      ]);
    });

    test(
      'finish_reason is the semantic end while a bare [DONE] is truncated',
      () async {
        final server = await _serve((request) async {
          await _readBody(request);
          switch (request.uri.path.split('/')[1]) {
            case 'done-only':
              await _sse(request.response, <String>['data: [DONE]\n\n']);
            case 'finish-no-done':
              // No trailing newline and no [DONE]: the pending final event is
              // still parsed and the finish reason ends the turn.
              await _sse(request.response, <String>[
                'data: {"choices":[{"delta":{"content":"完整"},"finish_reason":"stop"}]}',
              ]);
            default:
              await _sse(request.response, <String>[
                'data: {"choices":[{"delta":{"content":"半截"}}]}\n\n',
              ]);
          }
        });
        final traffic = _LoopbackTransport(server);
        final adapter = AgentModelOnlineAdapter();
        addTearDown(adapter.close);

        final doneOnly = await traffic.run(
          () => adapter
              .stream(
                endpoint: _uri(server, path: '/done-only/chat/completions'),
                apiKey: _key,
                request: _textRequest(stream: true),
              )
              .toList(),
        );
        final doneOnlyFailure = _failedWith(
          doneOnly,
          AgentModelFailure.truncated,
        );
        expect(doneOnlyFailure.toString(), noLeak);

        final finishNoDone = await traffic.run(
          () => adapter
              .stream(
                endpoint: _uri(
                  server,
                  path: '/finish-no-done/chat/completions',
                ),
                apiKey: _key,
                request: _textRequest(stream: true),
              )
              .toList(),
        );
        expect(_textDeltas(finishNoDone), <String>['完整']);
        expect(_completedWith(finishNoDone).result.text, '完整');

        final dropped = await traffic.run(
          () => adapter
              .stream(
                endpoint: _uri(server, path: '/dropped/chat/completions'),
                apiKey: _key,
                request: _textRequest(stream: true),
              )
              .toList(),
        );
        expect(_textDeltas(dropped), <String>['半截']);
        _failedWith(dropped, AgentModelFailure.truncated);
      },
    );

    test('length and content_filter complete as incomplete turns and never report tool calls', () async {
      final server = await _serve((request) async {
        await _readBody(request);
        switch (request.uri.path.split('/')[1]) {
          case 'length':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-cut","type":"function","function":{"name":"mcp__local__weather","arguments":"{\\"city\\":\\"上"}}]}}]}\n\n',
              'data: {"choices":[{"delta":{"content":"被截断的回答"},"finish_reason":"length"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'filter':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"被过滤的回答"},"finish_reason":"content_filter"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'refusal':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"拒绝"},"finish_reason":"refusal"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          default:
            // Non-stream body with a complete-looking tool call under length.
            await _json(
              request.response,
              _toolCallsResponse(
                <Map<String, Object?>>[
                  _wireCall(
                    'call-json-cut',
                    'mcp__local__weather',
                    '{"city":"上海"}',
                  ),
                ],
                finish: 'length',
                content: '半截',
              ),
            );
        }
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);

      for (final (route, reason) in <(String, AgentModelFinishReason)>[
        ('length', AgentModelFinishReason.length),
        ('filter', AgentModelFinishReason.contentFilter),
        ('refusal', AgentModelFinishReason.contentFilter),
      ]) {
        final events = await traffic.run(
          () => adapter
              .stream(
                endpoint: _uri(server, path: '/$route/chat/completions'),
                apiKey: _key,
                request: _textRequest(stream: true, text: _promptMarker),
              )
              .toList(),
        );
        final completed = _completedWith(events);
        expect(completed.result.finishReason, reason, reason: route);
        expect(
          completed.result.toolCalls,
          isEmpty,
          reason: 'truncated tool calls must never be reported',
        );
        expect(completed.result.isComplete, isFalse, reason: route);
      }

      final buffered = await traffic.run(
        () => adapter.complete(
          endpoint: _uri(server),
          apiKey: _key,
          request: _textRequest(),
        ),
      );
      expect(buffered.finishReason, AgentModelFinishReason.length);
      expect(buffered.toolCalls, isEmpty);
      expect(buffered.text, '半截');
    });

    test('malformed JSON, bad finish reasons, truncated arguments, unregistered tools and schema mismatches fail closed', () async {
      final server = await _serve((request) async {
        await request.drain<void>();
        switch (request.uri.path.split('/')[1]) {
          case 'truncated-args':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-1","type":"function","function":{"name":"mcp__local__weather","arguments":"{\\"city\\":\\"上"}}]}}]}\n\n',
              'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'bad-type':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-1","type":"function","function":{"name":"mcp__local__weather","arguments":"{\\"city\\":1}"}}]}}]}\n\n',
              'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'unregistered':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-1","type":"function","function":{"name":"mcp__local__unknown","arguments":"{\\"city\\":\\"上海\\"}"}}]}}]}\n\n',
              'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'malformed':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"半截"}}]}\n\n',
              'data: {not-json\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'unknown-finish':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"答案"},"finish_reason":"weird"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'stop-with-tools':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-1","type":"function","function":{"name":"mcp__local__weather","arguments":"{\\"city\\":\\"上海\\"}"}}]}}]}\n\n',
              'data: {"choices":[{"delta":{"content":"答案"},"finish_reason":"stop"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'blank-stop':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"   "},"finish_reason":"stop"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          case 'after-done':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"答案"},"finish_reason":"stop"}]}\n\n',
              'data: [DONE]\n\n',
              'data: {"choices":[{"delta":{"content":"再来"}}]}\n\n',
            ]);
          case 'json-missing-finish':
            await _json(request.response, <String, Object?>{
              'choices': <Object?>[
                <String, Object?>{
                  'message': <String, Object?>{
                    'role': 'assistant',
                    'content': '回答',
                  },
                },
              ],
            });
          case 'broken-json':
            request.response.headers.contentType = ContentType.json;
            request.response.write('{"choices":[{$_bodyMarker');
            await request.response.close();
          default:
            // `[DONE]` with no finish reason at all.
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"半截"}}]}\n\n',
              'data: [DONE]\n\n',
            ]);
        }
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);

      for (final (route, kind) in <(String, AgentModelFailure)>[
        ('truncated-args', AgentModelFailure.toolArgumentsInvalid),
        ('bad-type', AgentModelFailure.toolArgumentsInvalid),
        ('unregistered', AgentModelFailure.toolUnregistered),
        ('malformed', AgentModelFailure.invalidResponse),
        ('unknown-finish', AgentModelFailure.invalidResponse),
        ('stop-with-tools', AgentModelFailure.invalidResponse),
        ('blank-stop', AgentModelFailure.invalidResponse),
        ('after-done', AgentModelFailure.invalidResponse),
        ('missing-finish', AgentModelFailure.truncated),
        ('json-missing-finish', AgentModelFailure.invalidResponse),
        ('broken-json', AgentModelFailure.invalidResponse),
      ]) {
        final events = await traffic.run(
          () => adapter
              .stream(
                endpoint: _uri(server, path: '/$route/chat/completions'),
                apiKey: _key,
                request: _textRequest(
                  stream: true,
                  text: _promptMarker,
                  tools: <AgentModelTool>[_weatherTool()],
                ),
              )
              .toList(),
        );
        _failedWith(events, kind);
        await expectLater(
          traffic.run(
            () => adapter.complete(
              endpoint: _uri(server, path: '/$route/chat/completions'),
              apiKey: _key,
              request: _textRequest(
                stream: true,
                text: _promptMarker,
                tools: <AgentModelTool>[_weatherTool()],
              ),
            ),
          ),
          throwsA(agentError(kind)),
          reason: route,
        );
      }
    });

    test('a pending frame or non-SSE body beyond 1 MiB fails closed', () async {
      final server = await _serve((request) async {
        await request.drain<void>();
        try {
          if (request.uri.path.startsWith('/json/')) {
            request.response.headers.contentType = ContentType.json;
            request.response.add(Uint8List(1024 * 1024 + 1));
            await request.response.close();
          } else {
            request.response.headers.contentType = _eventStreamType;
            request.response.write('data: ');
            request.response.add(Uint8List(1024 * 1024 + 1));
            request.response.write('\n\n');
            await request.response.close();
          }
        } on Object {
          // The client aborts as soon as the cap is crossed.
        }
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);

      final oversizedBody = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server, path: '/json/chat/completions'),
              apiKey: _key,
              request: _textRequest(stream: true),
            )
            .toList(),
      );
      _failedWith(oversizedBody, AgentModelFailure.invalidResponse);

      final oversizedFrame = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server, path: '/frame/chat/completions'),
              apiKey: _key,
              request: _textRequest(stream: true),
            )
            .toList(),
      );
      _failedWith(oversizedFrame, AgentModelFailure.invalidResponse);
    });
  });

  group('transport failures and lifecycle', () {
    test('non-200 responses and redirects are rejected once without replay or leaks', () async {
      final seen = <String>[];
      final server = await _serve((request) async {
        seen.add(request.uri.path);
        await _readBody(request);
        if (request.uri.path.startsWith('/redirect/')) {
          request.response.statusCode = HttpStatus.seeOther;
          request.response.headers.set(
            HttpHeaders.locationHeader,
            '/trap/chat/completions',
          );
          await _json(request.response, <String, Object?>{
            'error': '$_bodyMarker $_key',
          });
        } else if (request.uri.path.startsWith('/limited/')) {
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.headers.set(
            HttpHeaders.wwwAuthenticateHeader,
            'Basic realm="trap"',
          );
          await _json(request.response, <String, Object?>{
            'error': '$_bodyMarker $_key',
          });
        } else {
          request.response.statusCode = HttpStatus.internalServerError;
          await _json(request.response, <String, Object?>{
            'error': '$_bodyMarker $_key',
          });
        }
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);

      for (final route in <String>[
        '/redirect/chat/completions',
        '/limited/chat/completions',
        '/error/chat/completions',
      ]) {
        final events = await traffic.run(
          () => adapter
              .stream(
                endpoint: _uri(server, path: route),
                apiKey: _key,
                request: _textRequest(stream: true, text: _promptMarker),
              )
              .toList(),
        );
        final failed = _failedWith(events, AgentModelFailure.rejected);
        expect(events, hasLength(1), reason: route);
        expect(failed.toString(), noLeak);
        await expectLater(
          traffic.run(
            () => adapter.complete(
              endpoint: _uri(server, path: route),
              apiKey: _key,
              request: _textRequest(text: _promptMarker),
            ),
          ),
          throwsA(agentError(AgentModelFailure.rejected)),
          reason: route,
        );
      }
      // Each route is hit exactly once per call (stream + complete) and the
      // redirect target is never requested.
      expect(seen, <String>[
        '/redirect/chat/completions',
        '/redirect/chat/completions',
        '/limited/chat/completions',
        '/limited/chat/completions',
        '/error/chat/completions',
        '/error/chat/completions',
      ]);
      expect(seen.where((path) => path == '/trap/chat/completions'), isEmpty);
      expect(traffic.proxyLookups, 0);
    });

    test('invalid input and credential echo in request input fail before any connection', () async {
      var hits = 0;
      final server = await _serve((request) async {
        hits++;
        await _readBody(request);
        await _json(request.response, _stopResponse('ok'));
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);

      final badEndpoint = await traffic.run(
        () => adapter
            .stream(
              endpoint: Uri.parse('http://$_host:${server.port}$_path'),
              apiKey: _key,
              request: _textRequest(stream: true),
            )
            .toList(),
      );
      _failedWith(badEndpoint, AgentModelFailure.invalidInput);
      await expectLater(
        traffic.run(
          () => adapter.complete(
            endpoint: Uri.parse('http://$_host:${server.port}$_path'),
            apiKey: _key,
            request: _textRequest(),
          ),
        ),
        throwsA(agentError(AgentModelFailure.invalidInput)),
      );

      final injectedKey = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server),
              apiKey: 'bad\r\nkey',
              request: _textRequest(stream: true),
            )
            .toList(),
      );
      _failedWith(injectedKey, AgentModelFailure.invalidInput);

      final echoedPrompt = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server),
              apiKey: _key,
              request: _textRequest(stream: true, text: '泄漏 $_key'),
            )
            .toList(),
      );
      _failedWith(echoedPrompt, AgentModelFailure.invalidInput);
      await expectLater(
        traffic.run(
          () => adapter.complete(
            endpoint: _uri(server),
            apiKey: _key,
            request: _textRequest(text: '泄漏 $_key'),
          ),
        ),
        throwsA(agentError(AgentModelFailure.invalidInput)),
      );

      final echoedTool = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server),
              apiKey: _key,
              request: _textRequest(
                stream: true,
                tools: <AgentModelTool>[
                  AgentModelTool(
                    name: 'mcp__local__weather',
                    description: '读取 $_key',
                  ),
                ],
              ),
            )
            .toList(),
      );
      _failedWith(echoedTool, AgentModelFailure.invalidInput);

      expect(hits, 0);
      expect(traffic.clients, 0);
    });

    test('credential echoes in provider responses are rejected as invalidResponse', () async {
      final server = await _serve((request) async {
        await _readBody(request);
        switch (request.uri.path.split('/')[1]) {
          case 'echo-text':
            await _json(request.response, _stopResponse('前缀 $_key'));
          case 'echo-args':
            await _json(
              request.response,
              _toolCallsResponse(<Map<String, Object?>>[
                _wireCall('call-1', 'mcp__local__weather', '{"city":"$_key"}'),
              ]),
            );
          case 'echo-stream':
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"片段 $_key"},"finish_reason":"stop"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          default:
            await _json(request.response, _stopResponse('ok'));
        }
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);

      for (final (route, tools) in <(String, List<AgentModelTool>)>[
        ('/echo-text/chat/completions', const <AgentModelTool>[]),
        ('/echo-args/chat/completions', <AgentModelTool>[_weatherTool()]),
        ('/echo-stream/chat/completions', const <AgentModelTool>[]),
      ]) {
        final events = await traffic.run(
          () => adapter
              .stream(
                endpoint: _uri(server, path: route),
                apiKey: _key,
                request: _textRequest(stream: true, tools: tools),
              )
              .toList(),
        );
        final failed = _failedWith(events, AgentModelFailure.invalidResponse);
        expect(failed.toString(), noLeak, reason: route);
        await expectLater(
          traffic.run(
            () => adapter.complete(
              endpoint: _uri(server, path: route),
              apiKey: _key,
              request: _textRequest(tools: tools),
            ),
          ),
          throwsA(agentError(AgentModelFailure.invalidResponse)),
          reason: route,
        );
      }
    });

    test('one deadline covers connect+headers+body, aborts the transport and the peer sees the close', () async {
      final closed = Completer<void>();
      final server = await _serve((request) async {
        await request.drain<void>();
        await _holdOpen(
          request.response,
          closed,
          'data: {"choices":[{"delta":{"content":"未完成"}}]}\n\n',
        );
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter(
        timeout: const Duration(milliseconds: 150),
      );
      addTearDown(adapter.close);

      final events = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server),
              apiKey: _key,
              request: _textRequest(stream: true),
            )
            .toList(),
      );

      expect(_textDeltas(events), <String>['未完成']);
      final failed = _failedWith(events, AgentModelFailure.timeout);
      expect(failed.toString(), noLeak);
      expect(events.whereType<AgentModelCompleted>(), isEmpty);
      await closed.future.timeout(const Duration(seconds: 5));
    });

    test('cancelling the subscription aborts the exchange, resets the transport and emits nothing more', () async {
      final closed = Completer<void>();
      final server = await _serve((request) async {
        await _readBody(request);
        if (request.uri.path.startsWith('/slow/')) {
          await _holdOpen(
            request.response,
            closed,
            'data: {"choices":[{"delta":{"content":"片段"}}]}\n\n',
          );
        } else {
          await _json(request.response, _stopResponse('之后的回答'));
        }
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);
      final events = <AgentModelEvent>[];
      final first = Completer<void>();
      var doneCalled = false;

      await traffic.run(() async {
        final subscription = adapter
            .stream(
              endpoint: _uri(server, path: '/slow/chat/completions'),
              apiKey: _key,
              request: _textRequest(stream: true),
            )
            .listen(
              (event) {
                events.add(event);
                if (event is AgentModelTextDelta && !first.isCompleted) {
                  first.complete();
                }
              },
              onDone: () => doneCalled = true,
              onError: (Object error) =>
                  fail('stream must never throw: $error'),
            );
        await first.future.timeout(const Duration(seconds: 5));
        await subscription.cancel();
      });

      await closed.future.timeout(const Duration(seconds: 5));
      expect(doneCalled, isFalse, reason: 'cancel must not complete the turn');
      expect(events.where(_isTerminal), isEmpty);
      expect(_textDeltas(events), <String>['片段']);

      // The transport was reset: the next turn runs on a fresh direct client.
      final next = await traffic.run(
        () => adapter.complete(
          endpoint: _uri(server),
          apiKey: _key,
          request: _textRequest(),
        ),
      );
      expect(next.text, '之后的回答');
      expect(traffic.clients, 2);
      expect(traffic.proxyLookups, 0);
    });

    test('close() ends the active turn with one AgentModelCancelled and rejects later calls', () async {
      final closed = Completer<void>();
      final server = await _serve((request) async {
        await _readBody(request);
        if (request.uri.path.startsWith('/slow/')) {
          await _holdOpen(
            request.response,
            closed,
            'data: {"choices":[{"delta":{"content":"片段"}}]}\n\n',
          );
        } else {
          await _json(request.response, _stopResponse('不应到达'));
        }
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      final events = <AgentModelEvent>[];
      final first = Completer<void>();
      final streamDone = Completer<void>();

      await traffic.run(() async {
        adapter
            .stream(
              endpoint: _uri(server, path: '/slow/chat/completions'),
              apiKey: _key,
              request: _textRequest(stream: true),
            )
            .listen(
              (event) {
                events.add(event);
                if (event is AgentModelTextDelta && !first.isCompleted) {
                  first.complete();
                }
              },
              onDone: () {
                if (!streamDone.isCompleted) streamDone.complete();
              },
              onError: (Object error) =>
                  fail('stream must never throw: $error'),
            );
        await first.future.timeout(const Duration(seconds: 5));
        adapter.close();
      });

      await streamDone.future.timeout(const Duration(seconds: 5));
      await closed.future.timeout(const Duration(seconds: 5));
      expect(_textDeltas(events), <String>['片段']);
      expect(_singleTerminal(events), isA<AgentModelCancelled>());
      expect(events.last, isA<AgentModelCancelled>());
      expect(events.whereType<AgentModelCompleted>(), isEmpty);

      final afterStream = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server),
              apiKey: _key,
              request: _textRequest(stream: true),
            )
            .toList(),
      );
      _failedWith(afterStream, AgentModelFailure.unavailable, code: 'closed');
      await expectLater(
        traffic.run(
          () => adapter.complete(
            endpoint: _uri(server),
            apiKey: _key,
            request: _textRequest(),
          ),
        ),
        throwsA(agentError(AgentModelFailure.unavailable, code: 'closed')),
      );
    });

    test('timeline logging fails closed before any request', () async {
      var hits = 0;
      final server = await _serve((request) async {
        hits++;
        await _readBody(request);
        await _json(request.response, _stopResponse('ok'));
      });
      final traffic = _LoopbackTransport(server);
      final adapter = AgentModelOnlineAdapter();
      addTearDown(adapter.close);
      addTearDown(() => HttpClient.enableTimelineLogging = false);

      HttpClient.enableTimelineLogging = true;
      final events = await traffic.run(
        () => adapter
            .stream(
              endpoint: _uri(server),
              apiKey: _key,
              request: _textRequest(stream: true),
            )
            .toList(),
      );
      _failedWith(events, AgentModelFailure.unavailable);
      await expectLater(
        traffic.run(
          () => adapter.complete(
            endpoint: _uri(server),
            apiKey: _key,
            request: _textRequest(),
          ),
        ),
        throwsA(agentError(AgentModelFailure.unavailable)),
      );
      HttpClient.enableTimelineLogging = false;
      expect(hits, 0);
      expect(traffic.clients, 0);
    });
  });

  group('official single-turn API on AndroidPrivateModelApi', () {
    test('completeAgentTurn/streamAgentTurn are single-turn, structured and backfill the next request', () async {
      final bodies = <Map<String, Object?>>[];
      final server = await _serve((request) async {
        bodies.add(await _readBody(request));
        switch (bodies.length) {
          case 1:
            await _json(
              request.response,
              _toolCallsResponse(<Map<String, Object?>>[
                _wireCall('call-a', 'mcp__local__weather', '{"city":"上海"}'),
                _wireCall('call-b', 'mcp__local__weather', '{"city":"北京"}'),
              ], content: '先查两个城市。'),
            );
          case 2:
            await _json(request.response, _stopResponse('上海 26°C，北京 18°C。'));
          default:
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"流式回答"},"finish_reason":"stop"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
        }
      });
      final traffic = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      addTearDown(api.close);
      final tools = <AgentModelTool>[_weatherTool()];

      final first = await traffic.run(
        () => api.completeAgentTurn(
          endpoint: _endpoint(server),
          model: 'online-model',
          apiKey: _key,
          request: AgentModelRequest(
            model: 'online-model',
            messages: <AgentModelMessage>[
              AgentModelMessage.system('你是助手'),
              AgentModelMessage.user('查两个城市的天气'),
            ],
            tools: tools,
          ),
        ),
      );
      expect(bodies, hasLength(1), reason: 'the single-turn API must not loop');
      expect(first.isComplete, isTrue);
      expect(first.text, '先查两个城市。');
      expect(first.toolCalls.map((call) => call.id), <String>[
        'call-a',
        'call-b',
      ]);
      expect(bodies.single['stream'], isFalse);
      expect(bodies.single['tools'], hasLength(1));
      expect(bodies.single['tool_choice'], 'auto');
      expect(bodies.single['max_tokens'], 512);
      expect(bodies.single['temperature'], 0);

      final second = await traffic.run(
        () => api.completeAgentTurn(
          endpoint: _endpoint(server),
          model: 'online-model',
          apiKey: _key,
          request: AgentModelRequest(
            model: 'online-model',
            messages: <AgentModelMessage>[
              AgentModelMessage.system('你是助手'),
              AgentModelMessage.user('查两个城市的天气'),
              AgentModelMessage.assistant(
                first.text,
                toolCalls: first.toolCalls,
              ),
              AgentModelMessage.tool(
                toolCallId: 'call-a',
                content: '{"temperature":26}',
              ),
              AgentModelMessage.tool(
                toolCallId: 'call-b',
                content: '{"temperature":18}',
              ),
            ],
            tools: tools,
          ),
        ),
      );
      expect(second.text, '上海 26°C，北京 18°C。');
      expect(
        bodies,
        hasLength(2),
        reason: 'no request was sent without the caller',
      );
      final followUp = bodies.last['messages']! as List<Object?>;
      expect(followUp[2], <String, Object?>{
        'role': 'assistant',
        'content': '先查两个城市。',
        'tool_calls': <Object?>[
          <String, Object?>{
            'id': 'call-a',
            'type': 'function',
            'function': <String, Object?>{
              'name': 'mcp__local__weather',
              'arguments': '{"city":"上海"}',
            },
          },
          <String, Object?>{
            'id': 'call-b',
            'type': 'function',
            'function': <String, Object?>{
              'name': 'mcp__local__weather',
              'arguments': '{"city":"北京"}',
            },
          },
        ],
      });
      expect(followUp[3], <String, Object?>{
        'role': 'tool',
        'tool_call_id': 'call-a',
        'content': '{"temperature":26}',
      });
      expect(followUp[4], <String, Object?>{
        'role': 'tool',
        'tool_call_id': 'call-b',
        'content': '{"temperature":18}',
      });

      final streamed = await traffic.run(
        () => api
            .streamAgentTurn(
              endpoint: _endpoint(server),
              model: 'online-model',
              apiKey: _key,
              request: AgentModelRequest(
                model: 'online-model',
                messages: <AgentModelMessage>[AgentModelMessage.user('流式问题')],
                tools: tools,
                stream: true,
              ),
            )
            .toList(),
      );
      expect(
        bodies,
        hasLength(3),
        reason:
            'streamAgentTurn performs one POST and never loops on tool calls',
      );
      expect(_textDeltas(streamed), <String>['流式回答']);
      final completed = _completedWith(streamed);
      expect(completed.result.text, '流式回答');
      expect(completed.result.finishReason, AgentModelFinishReason.stop);
      expect(bodies.last['stream'], isTrue);
      expect(bodies.last['tools'], hasLength(1));
    });

    test('streamAgentTurn/completeAgentTurn fail closed on bad endpoint, model mismatch and close', () async {
      var hits = 0;
      final server = await _serve((request) async {
        hits++;
        await _readBody(request);
        await _json(request.response, _stopResponse('不应到达'));
      });
      final traffic = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      addTearDown(api.close);
      final request = AgentModelRequest(
        model: 'online-model',
        messages: <AgentModelMessage>[AgentModelMessage.user('你好')],
      );
      final badEndpoint = 'http://$_host:${server.port}$_path';

      final badStream = await traffic.run(
        () => api
            .streamAgentTurn(
              endpoint: badEndpoint,
              model: 'online-model',
              apiKey: _key,
              request: request,
            )
            .toList(),
      );
      _failedWith(badStream, AgentModelFailure.invalidInput);
      await expectLater(
        traffic.run(
          () => api.completeAgentTurn(
            endpoint: badEndpoint,
            model: 'online-model',
            apiKey: _key,
            request: request,
          ),
        ),
        throwsA(agentError(AgentModelFailure.invalidInput)),
      );

      final mismatch = await traffic.run(
        () => api
            .streamAgentTurn(
              endpoint: _endpoint(server),
              model: 'other-model',
              apiKey: _key,
              request: request,
            )
            .toList(),
      );
      _failedWith(
        mismatch,
        AgentModelFailure.invalidInput,
        code: 'model_mismatch',
      );
      await expectLater(
        traffic.run(
          () => api.completeAgentTurn(
            endpoint: _endpoint(server),
            model: 'other-model',
            apiKey: _key,
            request: request,
          ),
        ),
        throwsA(
          agentError(AgentModelFailure.invalidInput, code: 'model_mismatch'),
        ),
      );
      expect(hits, 0);
      expect(traffic.clients, 0);

      api.close();
      final afterClose = await traffic.run(
        () => api
            .streamAgentTurn(
              endpoint: _endpoint(server),
              model: 'online-model',
              apiKey: _key,
              request: request,
            )
            .toList(),
      );
      _failedWith(afterClose, AgentModelFailure.unavailable, code: 'closed');
      await expectLater(
        traffic.run(
          () => api.completeAgentTurn(
            endpoint: _endpoint(server),
            model: 'online-model',
            apiKey: _key,
            request: request,
          ),
        ),
        throwsA(agentError(AgentModelFailure.unavailable, code: 'closed')),
      );
      expect(hits, 0);
    });
  });

  group('private chat agent loop termination hardening', () {
    test('length/content_filter never execute tool calls and fall back to one plain request', () async {
      for (final finish in <String>['length', 'content_filter']) {
        final bodies = <Map<String, Object?>>[];
        final server = await _serve((request) async {
          final body = await _readBody(request);
          bodies.add(body);
          if (bodies.length == 1) {
            await _json(
              request.response,
              _toolCallsResponse(
                <Map<String, Object?>>[
                  _wireCall(
                    'call-weather',
                    'mcp__local__weather',
                    '{"city":"上海"}',
                  ),
                ],
                finish: finish,
                content: '半截回答',
              ),
            );
          } else {
            await _json(request.response, _stopResponse('普通聊天回答'));
          }
        });
        final traffic = _LoopbackTransport(server);
        final api = AndroidPrivateModelApi();
        addTearDown(api.close);
        var calls = 0;

        final answer = await traffic.run(
          () => api.replyAgent(
            endpoint: _endpoint(server),
            model: 'online-model',
            apiKey: _key,
            persona: '你是助手',
            text: '查天气',
            tools: const <AgentToolSpec>[_weatherSpec],
            callTool: (_, _) async {
              calls++;
              return <String, Object?>{'temperature': 26};
            },
          ),
        );

        expect(calls, 0, reason: '$finish must never execute tool calls');
        expect(answer, '普通聊天回答', reason: finish);
        expect(bodies, hasLength(2), reason: finish);
        expect(bodies.first['stream'], isFalse);
        expect(bodies.first['tools'], hasLength(1));
        expect(bodies.first['tool_choice'], 'auto');
        expect(bodies.first['max_tokens'], 512);
        expect(bodies.first['temperature'], 0);
        expect(
          bodies.last.keys,
          unorderedEquals(<String>['model', 'stream', 'messages']),
          reason: 'the plain fallback keeps the text-only request shape',
        );
      }
    });

    test('unknown/missing finish_reason, truncated arguments, stop-with-tools and unregistered tools fall back without execution', () async {
      final scenarios = <(String, Map<String, Object?>)>[
        (
          'unknown-finish',
          <String, Object?>{
            'choices': <Object?>[
              <String, Object?>{
                'finish_reason': 'weird',
                'message': <String, Object?>{
                  'role': 'assistant',
                  'content': '回答',
                },
              },
            ],
          },
        ),
        (
          'missing-finish',
          <String, Object?>{
            'choices': <Object?>[
              <String, Object?>{
                'message': <String, Object?>{
                  'role': 'assistant',
                  'content': '回答',
                },
              },
            ],
          },
        ),
        (
          'truncated-arguments',
          _toolCallsResponse(<Map<String, Object?>>[
            _wireCall('call-weather', 'mcp__local__weather', '{"city":"上'),
          ]),
        ),
        (
          'stop-with-tools',
          _toolCallsResponse(
            <Map<String, Object?>>[
              _wireCall('call-weather', 'mcp__local__weather', '{"city":"上海"}'),
            ],
            finish: 'stop',
            content: '回答',
          ),
        ),
        (
          'unregistered-tool',
          _toolCallsResponse(<Map<String, Object?>>[
            _wireCall('call-weather', 'mcp__local__unknown', '{"city":"上海"}'),
          ]),
        ),
      ];
      for (final (label, firstResponse) in scenarios) {
        final bodies = <Map<String, Object?>>[];
        final server = await _serve((request) async {
          final body = await _readBody(request);
          bodies.add(body);
          if (bodies.length == 1) {
            await _json(request.response, firstResponse);
          } else {
            await _json(request.response, _stopResponse('普通聊天回答'));
          }
        });
        final traffic = _LoopbackTransport(server);
        final api = AndroidPrivateModelApi();
        addTearDown(api.close);
        var calls = 0;

        final answer = await traffic.run(
          () => api.replyAgent(
            endpoint: _endpoint(server),
            model: 'online-model',
            apiKey: _key,
            persona: '你是助手',
            text: '查天气',
            tools: const <AgentToolSpec>[_weatherSpec],
            callTool: (_, _) async {
              calls++;
              return <String, Object?>{'temperature': 26};
            },
          ),
        );

        expect(calls, 0, reason: label);
        expect(answer, '普通聊天回答', reason: label);
        expect(bodies, hasLength(2), reason: label);
        expect(bodies.first.containsKey('tools'), isTrue, reason: label);
        expect(bodies.last.containsKey('tools'), isFalse, reason: label);
        expect(bodies.last.containsKey('tool_choice'), isFalse, reason: label);
      }
    });

    test('replyAgentStream falls back on [DONE]-without-finish, length-with-tools and malformed frames', () async {
      final scenarios = <(String, List<String>)>[
        (
          'done-without-finish',
          <String>[
            'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-weather","type":"function","function":{"name":"mcp__local__weather","arguments":"{\\"city\\":\\"上海\\"}"}}]}}]}\n\n',
            'data: [DONE]\n\n',
          ],
        ),
        (
          'length-with-tool-call',
          <String>[
            'data: {"choices":[{"delta":{"content":"半截","tool_calls":[{"index":0,"id":"call-weather","type":"function","function":{"name":"mcp__local__weather","arguments":"{\\"city\\":\\"上海\\"}"}}]}}]}\n\n',
            'data: {"choices":[{"delta":{},"finish_reason":"length"}]}\n\n',
            'data: [DONE]\n\n',
          ],
        ),
        (
          'malformed-frame',
          <String>[
            'data: {"choices":[{"delta":{"content":"半截"}}]}\n\n',
            'data: {broken\n\n',
            'data: [DONE]\n\n',
          ],
        ),
      ];
      for (final (label, frames) in scenarios) {
        final bodies = <Map<String, Object?>>[];
        final server = await _serve((request) async {
          final body = await _readBody(request);
          bodies.add(body);
          if (bodies.length == 1) {
            await _sse(request.response, frames);
          } else {
            await _sse(request.response, <String>[
              'data: {"choices":[{"delta":{"content":"普通流式回答"},"finish_reason":"stop"}]}\n\n',
              'data: [DONE]\n\n',
            ]);
          }
        });
        final traffic = _LoopbackTransport(server);
        final api = AndroidPrivateModelApi();
        addTearDown(api.close);
        var calls = 0;

        final deltas = await traffic.run(
          () => api
              .replyAgentStream(
                endpoint: _endpoint(server),
                model: 'online-model',
                apiKey: _key,
                persona: '你是助手',
                text: '查天气',
                tools: const <AgentToolSpec>[_weatherSpec],
                callTool: (_, _) async {
                  calls++;
                  return <String, Object?>{'temperature': 26};
                },
              )
              .toList(),
        );

        expect(calls, 0, reason: label);
        expect(deltas, <String>['普通流式回答'], reason: label);
        expect(bodies, hasLength(2), reason: label);
        expect(
          bodies.every((body) => body['stream'] == true),
          isTrue,
          reason: label,
        );
        expect(bodies.first.containsKey('tools'), isTrue, reason: label);
        expect(
          bodies.last.keys,
          unorderedEquals(<String>['model', 'stream', 'messages']),
          reason: label,
        );
      }
    });

    test('replyAgentStream buffers intermediate text and backfills the tool result for the next turn', () async {
      final bodies = <Map<String, Object?>>[];
      final server = await _serve((request) async {
        final body = await _readBody(request);
        bodies.add(body);
        if (bodies.length == 1) {
          await _sse(request.response, <String>[
            'data: {"choices":[{"delta":{"content":"我先查一下。"}}]}\n\n',
            'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-weather","type":"function","function":{"name":"mcp__local__weather","arguments":"{\\"city\\":\\"上海\\"}"}}]}}]}\n\n',
            'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n',
            'data: [DONE]\n\n',
          ]);
        } else {
          await _sse(request.response, <String>[
            'data: {"choices":[{"delta":{"content":"上海今天 26°C。"},"finish_reason":"stop"}]}\n\n',
            'data: [DONE]\n\n',
          ]);
        }
      });
      final traffic = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      addTearDown(api.close);
      final invocations = <String>[];

      final deltas = await traffic.run(
        () => api
            .replyAgentStream(
              endpoint: _endpoint(server),
              model: 'online-model',
              apiKey: _key,
              persona: '你是助手',
              text: '上海天气如何？',
              history: const <({String user, String assistant})>[
                (user: '前一轮', assistant: '前一轮回答'),
              ],
              tools: const <AgentToolSpec>[_weatherSpec],
              callTool: (name, arguments) async {
                invocations.add('$name:${arguments['city']}');
                return <String, Object?>{'temperature': 26};
              },
            )
            .toList(),
      );

      expect(deltas, <String>['上海今天 26°C。']);
      expect(invocations, <String>['mcp__local__weather:上海']);
      expect(bodies, hasLength(2));
      expect(
        bodies.first.keys,
        unorderedEquals(<String>[
          'model',
          'stream',
          'messages',
          'tools',
          'tool_choice',
          'max_tokens',
          'temperature',
        ]),
      );
      expect(bodies.first['stream'], isTrue);
      expect(bodies.first['tool_choice'], 'auto');
      expect(bodies.first['max_tokens'], 512);
      expect(bodies.first['temperature'], 0);
      expect(bodies.first['messages'], <Object?>[
        <String, Object?>{'role': 'system', 'content': '你是助手'},
        <String, Object?>{'role': 'user', 'content': '前一轮'},
        <String, Object?>{'role': 'assistant', 'content': '前一轮回答'},
        <String, Object?>{'role': 'user', 'content': '上海天气如何？'},
      ]);
      final followUp = bodies.last['messages']! as List<Object?>;
      expect(followUp[followUp.length - 2], <String, Object?>{
        'role': 'assistant',
        'content': '我先查一下。',
        'tool_calls': <Object?>[
          <String, Object?>{
            'id': 'call-weather',
            'type': 'function',
            'function': <String, Object?>{
              'name': 'mcp__local__weather',
              'arguments': '{"city":"上海"}',
            },
          },
        ],
      });
      expect(followUp.last, <String, Object?>{
        'role': 'tool',
        'tool_call_id': 'call-weather',
        'content': '{"temperature":26}',
      });
    });
  });
}

/// Test peer for "the server sees the client close": detaches the response
/// socket, writes a raw chunked `text/event-stream` (the first frame, then
/// keep-alive comments) and reports when the peer closes the connection. A
/// plain `HttpResponse` write loop keeps succeeding into the kernel buffer
/// after the client has gone, so the detached socket is what makes the close
/// observable here.
Future<void> _holdOpen(
  HttpResponse response,
  Completer<void> closed,
  String firstFrame,
) async {
  void markClosed() {
    if (!closed.isCompleted) closed.complete();
  }

  final Socket socket;
  try {
    socket = await response.detachSocket(writeHeaders: false);
  } on Object {
    markClosed();
    return;
  }
  socket.listen(
    (_) {},
    onDone: markClosed,
    onError: (Object _) => markClosed(),
  );
  void sendChunk(String text) {
    final bytes = utf8.encode(text);
    socket.write('${bytes.length.toRadixString(16)}\r\n');
    socket.add(bytes);
    socket.write('\r\n');
  }

  try {
    socket.write(
      'HTTP/1.1 200 OK\r\n'
      'Content-Type: text/event-stream; charset=utf-8\r\n'
      'Transfer-Encoding: chunked\r\n'
      '\r\n',
    );
    sendChunk(firstFrame);
    await socket.flush();
    while (!closed.isCompleted) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
      sendChunk(': keep-alive\n\n');
      await socket.flush();
    }
  } on Object {
    markClosed();
  } finally {
    socket.destroy();
  }
}

bool _isTerminal(AgentModelEvent event) =>
    event is AgentModelCompleted ||
    event is AgentModelFailed ||
    event is AgentModelCancelled;

int _terminalCount(List<AgentModelEvent> events) =>
    events.where(_isTerminal).length;

AgentModelEvent _singleTerminal(List<AgentModelEvent> events) {
  final terminals = events.where(_isTerminal).toList();
  expect(terminals, hasLength(1), reason: 'exactly one terminal event');
  expect(
    events.last,
    same(terminals.single),
    reason: 'the terminal event must be the last event',
  );
  return terminals.single;
}

AgentModelFailed _failedWith(
  List<AgentModelEvent> events,
  AgentModelFailure kind, {
  String? code,
}) {
  final terminal = _singleTerminal(events);
  expect(
    terminal,
    isA<AgentModelFailed>(),
    reason: 'expected terminal failure',
  );
  final failed = terminal as AgentModelFailed;
  expect(failed.failure, kind);
  if (code != null) expect(failed.code, code);
  return failed;
}

AgentModelCompleted _completedWith(List<AgentModelEvent> events) {
  final terminal = _singleTerminal(events);
  expect(terminal, isA<AgentModelCompleted>(), reason: 'expected completion');
  return terminal as AgentModelCompleted;
}

List<String> _textDeltas(List<AgentModelEvent> events) => events
    .whereType<AgentModelTextDelta>()
    .map((event) => event.delta)
    .toList();

Map<String, Object?> _stopResponse(
  String text, {
  Map<String, Object?>? usage,
}) => <String, Object?>{
  'choices': <Object?>[
    <String, Object?>{
      'finish_reason': 'stop',
      'message': <String, Object?>{'role': 'assistant', 'content': text},
    },
  ],
  'usage': ?usage,
};

Map<String, Object?> _toolCallsResponse(
  List<Map<String, Object?>> calls, {
  String finish = 'tool_calls',
  Object? content,
}) => <String, Object?>{
  'choices': <Object?>[
    <String, Object?>{
      'finish_reason': finish,
      'message': <String, Object?>{
        'role': 'assistant',
        'content': content,
        'tool_calls': calls,
      },
    },
  ],
};

Map<String, Object?> _wireCall(String id, String name, String arguments) =>
    <String, Object?>{
      'id': id,
      'type': 'function',
      'function': <String, Object?>{'name': name, 'arguments': arguments},
    };

Future<HttpServer> _serve(Future<void> Function(HttpRequest) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handler);
  return server;
}

String _endpoint(HttpServer server, {String path = _path}) =>
    'https://$_host:${server.port}$path';

Uri _uri(HttpServer server, {String path = _path}) =>
    Uri.parse(_endpoint(server, path: path));

Future<Map<String, Object?>> _readBody(HttpRequest request) async =>
    jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, Object?>;

Future<void> _json(HttpResponse response, Object body) async {
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(body));
  await response.close();
}

Future<void> _sse(
  HttpResponse response,
  List<String> frames, {
  int chunk = 4,
}) async {
  response.headers.contentType = _eventStreamType;
  final bytes = utf8.encode(frames.join());
  for (var offset = 0; offset < bytes.length; offset += chunk) {
    final end = offset + chunk > bytes.length ? bytes.length : offset + chunk;
    response.add(Uint8List.sublistView(bytes, offset, end));
    await response.flush();
  }
  await response.close();
}

/// Same loopback-only transport as the existing private-model tests: production
/// code still validates an HTTPS endpoint while bytes stay on this machine.
class _LoopbackTransport extends HttpOverrides {
  _LoopbackTransport(this.server);

  final HttpServer server;
  int clients = 0;
  int proxyLookups = 0;
  final List<Uri> requestedUris = <Uri>[];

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
        requestedUris.add(uri);
        return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
      };
  }

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) {
    proxyLookups++;
    return 'PROXY 127.0.0.1:1';
  }
}
