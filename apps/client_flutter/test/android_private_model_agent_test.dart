import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/android_private_model_api.dart';
import 'package:flutter_test/flutter_test.dart';

const _key = 'agent-fixture-provider-key';
const _endpointPath = '/v1/chat/completions';
const _weatherTool = AgentToolSpec(
  name: 'mcp__local__weather',
  description: '读取天气',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'city': <String, Object?>{'type': 'string'},
    },
    'required': <Object?>['city'],
  },
);

void main() {
  test('Agent 请求携带受信任工具并回传工具结果', () async {
    final bodies = <Map<String, Object?>>[];
    final server = await _serve((request) async {
      final body = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, Object?>;
      bodies.add(body);
      if (bodies.length == 1) {
        await _json(request.response, <String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'finish_reason': 'tool_calls',
              'message': <String, Object?>{
                'role': 'assistant',
                'content': null,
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
              },
            },
          ],
        });
      } else {
        await _json(request.response, <String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'finish_reason': 'stop',
              'message': <String, Object?>{
                'role': 'assistant',
                'content': '上海今天 26°C。',
              },
            },
          ],
        });
      }
    });
    final transport = _LoopbackTransport(server);
    final api = AndroidPrivateModelApi();
    addTearDown(api.close);
    final invocations = <String>[];

    final answer = await transport.run(
      () => api.replyAgent(
        endpoint: _endpoint(server),
        model: 'agent-model',
        apiKey: _key,
        persona: '你是助手',
        text: '上海天气如何？',
        tools: const <AgentToolSpec>[_weatherTool],
        callTool: (name, arguments) async {
          invocations.add('$name:${arguments['city']}');
          return <String, Object?>{'temperature': 26};
        },
      ),
    );

    expect(answer, '上海今天 26°C。');
    expect(invocations, <String>['mcp__local__weather:上海']);
    expect(bodies, hasLength(2));
    expect(bodies.first['stream'], isFalse);
    expect(bodies.first['tool_choice'], 'auto');
    expect(bodies.first['tools'], <Object?>[
      <String, Object?>{
        'type': 'function',
        'function': <String, Object?>{
          'name': 'mcp__local__weather',
          'description': '读取天气',
          'parameters': _weatherTool.inputSchema,
        },
      },
    ]);
    final messages = bodies.last['messages']! as List<Object?>;
    // The core encoder serializes the assistant content as a string: a
    // tool-call-only turn backfills `content: ''` (previously `null`).
    expect(messages[messages.length - 2], <String, Object?>{
      'role': 'assistant',
      'content': '',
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
    expect(messages.last, <String, Object?>{
      'role': 'tool',
      'tool_call_id': 'call-weather',
      'content': '{"temperature":26}',
    });
    expect(bodies.last['tools'], bodies.first['tools']);
  });

  test('流式 tool_calls 分片按 index 聚合并只输出最终回答', () async {
    final bodies = <Map<String, Object?>>[];
    final server = await _serve((request) async {
      bodies.add(
        jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, Object?>,
      );
      if (bodies.length == 1) {
        await _sse(request.response, <String>[
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-stream","type":"function","function":{"name":"mcp__local__"}}]}}]}\n\n',
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"weather","arguments":"{\\"city\\":\\""}}]}}]}\n\n',
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"上海\\"}"}}]},"finish_reason":"tool_calls"}]}\n\n',
          'data: [DONE]\n\n',
        ]);
      } else {
        await _sse(request.response, <String>[
          'data: {"choices":[{"delta":{"content":"上海今天 26°C。"},"finish_reason":"stop"}]}\n\n',
          'data: [DONE]\n\n',
        ]);
      }
    });
    final transport = _LoopbackTransport(server);
    final api = AndroidPrivateModelApi();
    addTearDown(api.close);
    var calls = 0;

    final deltas = await transport.run(
      () => api
          .replyAgentStream(
            endpoint: _endpoint(server),
            model: 'agent-model',
            apiKey: _key,
            persona: '你是助手',
            text: '上海天气如何？',
            tools: const <AgentToolSpec>[_weatherTool],
            callTool: (name, arguments) async {
              calls++;
              expect(name, 'mcp__local__weather');
              expect(arguments, <String, Object?>{'city': '上海'});
              return <String, Object?>{'temperature': 26};
            },
          )
          .toList(),
    );

    expect(calls, 1);
    expect(deltas, <String>['上海今天 26°C。']);
    expect(bodies, hasLength(2));
    expect(bodies.every((body) => body['stream'] == true), isTrue);
    final followUp = bodies.last['messages']! as List<Object?>;
    final assistant = followUp[followUp.length - 2]! as Map<String, Object?>;
    final callsJson = assistant['tool_calls']! as List<Object?>;
    expect(callsJson, hasLength(1));
    expect(callsJson.single, <String, Object?>{
      'id': 'call-stream',
      'type': 'function',
      'function': <String, Object?>{
        'name': 'mcp__local__weather',
        'arguments': '{"city":"上海"}',
      },
    });
  });

  test('工具失败时降级为不带 tools 的普通聊天', () async {
    final bodies = <Map<String, Object?>>[];
    final server = await _serve((request) async {
      bodies.add(
        jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, Object?>,
      );
      if (bodies.length == 1) {
        await _toolCallResponse(request.response);
      } else {
        await _textResponse(request.response, '普通聊天仍可使用。');
      }
    });
    final transport = _LoopbackTransport(server);
    final api = AndroidPrivateModelApi();
    addTearDown(api.close);

    final answer = await transport.run(
      () => api.replyAgent(
        endpoint: _endpoint(server),
        model: 'agent-model',
        apiKey: _key,
        persona: '你是助手',
        text: '查天气',
        tools: const <AgentToolSpec>[_weatherTool],
        callTool: (_, _) async => throw StateError('敏感工具错误 $_key'),
      ),
    );

    expect(answer, '普通聊天仍可使用。');
    expect(bodies, hasLength(2));
    expect(bodies.first.containsKey('tools'), isTrue);
    expect(bodies.last.containsKey('tools'), isFalse);
    expect(bodies.last.containsKey('tool_choice'), isFalse);
  });

  test('工具超时后降级且不等待工具 future 完成', () async {
    final bodies = <Map<String, Object?>>[];
    final server = await _serve((request) async {
      bodies.add(
        jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, Object?>,
      );
      if (bodies.length == 1) {
        await _toolCallResponse(request.response);
      } else {
        await _textResponse(request.response, '超时后的普通回答。');
      }
    });
    final transport = _LoopbackTransport(server);
    final api = AndroidPrivateModelApi();
    addTearDown(api.close);
    final stuck = Completer<Object?>();

    final answer = await transport
        .run(
          () => api.replyAgent(
            endpoint: _endpoint(server),
            model: 'agent-model',
            apiKey: _key,
            persona: '你是助手',
            text: '查天气',
            tools: const <AgentToolSpec>[_weatherTool],
            toolTimeout: const Duration(milliseconds: 20),
            callTool: (_, _) => stuck.future,
          ),
        )
        .timeout(const Duration(seconds: 2));

    expect(answer, '超时后的普通回答。');
    expect(bodies, hasLength(2));
    expect(bodies.last.containsKey('tools'), isFalse);
  });

  test('达到步骤预算后不再调用工具并降级普通聊天', () async {
    final bodies = <Map<String, Object?>>[];
    final server = await _serve((request) async {
      bodies.add(
        jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, Object?>,
      );
      if (bodies.length == 1) {
        await _toolCallResponse(request.response);
      } else {
        await _textResponse(request.response, '预算耗尽后的普通回答。');
      }
    });
    final transport = _LoopbackTransport(server);
    final api = AndroidPrivateModelApi();
    addTearDown(api.close);
    var calls = 0;

    final answer = await transport.run(
      () => api.replyAgent(
        endpoint: _endpoint(server),
        model: 'agent-model',
        apiKey: _key,
        persona: '你是助手',
        text: '查天气',
        tools: const <AgentToolSpec>[_weatherTool],
        maxSteps: 1,
        callTool: (_, _) async {
          calls++;
          return <String, Object?>{'temperature': 26};
        },
      ),
    );

    expect(answer, '预算耗尽后的普通回答。');
    expect(calls, 0, reason: '没有后续模型 step 时不得执行会被丢弃结果的工具');
    expect(bodies, hasLength(2));
    expect(bodies.last.containsKey('tools'), isFalse);
  });

  test('required/type/additionalProperties 违规时不执行工具并降级', () async {
    final probes = <(AgentToolSpec, String)>[
      (_weatherTool, '{}'),
      (_weatherTool, '{"city":1}'),
      (
        const AgentToolSpec(
          name: 'mcp__local__weather',
          inputSchema: <String, Object?>{
            'type': 'object',
            'properties': <String, Object?>{
              'city': <String, Object?>{'type': 'string'},
            },
            'additionalProperties': false,
          },
        ),
        '{"city":"上海","extra":true}',
      ),
    ];
    for (final (schema, arguments) in probes) {
      final bodies = <Map<String, Object?>>[];
      final server = await _serve((request) async {
        bodies.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, Object?>,
        );
        if (bodies.length == 1) {
          await _toolCallResponse(request.response, arguments: arguments);
        } else {
          await _textResponse(request.response, '参数无效后的普通回答。');
        }
      });
      final transport = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      addTearDown(api.close);
      var calls = 0;

      final answer = await transport.run(
        () => api.replyAgent(
          endpoint: _endpoint(server),
          model: 'agent-model',
          apiKey: _key,
          persona: '你是助手',
          text: '查天气',
          tools: <AgentToolSpec>[schema],
          callTool: (_, _) async {
            calls++;
            return <String, Object?>{'temperature': 26};
          },
        ),
      );

      expect(answer, '参数无效后的普通回答。');
      expect(calls, 0);
      expect(bodies, hasLength(2));
      expect(bodies.last.containsKey('tools'), isFalse);
    }
  });

  test('未知 Schema 关键字或畸形 Schema 在发送工具前 fail-closed', () async {
    final schemas = <AgentToolSpec>[
      const AgentToolSpec(
        name: 'mcp__local__weather',
        inputSchema: <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'city': <String, Object?>{
              'type': 'string',
              'enum': <Object?>['上海'],
            },
          },
        },
      ),
      const AgentToolSpec(
        name: 'mcp__local__weather',
        inputSchema: <String, Object?>{'type': 'object', 'required': 'city'},
      ),
      const AgentToolSpec(
        name: 'mcp__local__weather',
        inputSchema: <String, Object?>{
          'type': 'object',
          'additionalProperties': 'no',
        },
      ),
    ];
    for (final schema in schemas) {
      final bodies = <Map<String, Object?>>[];
      final server = await _serve((request) async {
        bodies.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, Object?>,
        );
        await _textResponse(request.response, '不支持工具时的普通回答。');
      });
      final transport = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi();
      addTearDown(api.close);
      var calls = 0;

      final answer = await transport.run(
        () => api.replyAgent(
          endpoint: _endpoint(server),
          model: 'agent-model',
          apiKey: _key,
          persona: '你是助手',
          text: '查天气',
          tools: <AgentToolSpec>[schema],
          callTool: (_, _) async {
            calls++;
            return null;
          },
        ),
      );

      expect(answer, '不支持工具时的普通回答。');
      expect(calls, 0);
      expect(bodies.single.containsKey('tools'), isFalse);
    }
  });
}

String _endpoint(HttpServer server) =>
    'https://127.0.0.1:${server.port}$_endpointPath';

Future<void> _toolCallResponse(
  HttpResponse response, {
  String arguments = '{"city":"上海"}',
}) => _json(response, <String, Object?>{
  'choices': <Object?>[
    <String, Object?>{
      'finish_reason': 'tool_calls',
      'message': <String, Object?>{
        'role': 'assistant',
        'content': null,
        'tool_calls': <Object?>[
          <String, Object?>{
            'id': 'call-weather',
            'type': 'function',
            'function': <String, Object?>{
              'name': 'mcp__local__weather',
              'arguments': arguments,
            },
          },
        ],
      },
    },
  ],
});

Future<void> _textResponse(HttpResponse response, String text) =>
    _json(response, <String, Object?>{
      'choices': <Object?>[
        <String, Object?>{
          'finish_reason': 'stop',
          'message': <String, Object?>{'role': 'assistant', 'content': text},
        },
      ],
    });

Future<HttpServer> _serve(Future<void> Function(HttpRequest) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handler);
  return server;
}

Future<void> _json(HttpResponse response, Map<String, Object?> body) async {
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(body));
  await response.close();
}

Future<void> _sse(HttpResponse response, List<String> frames) async {
  response.headers.contentType = ContentType(
    'text',
    'event-stream',
    charset: 'utf-8',
  );
  for (final frame in frames) {
    response.write(frame);
    await response.flush();
  }
  await response.close();
}

class _LoopbackTransport extends HttpOverrides {
  _LoopbackTransport(this.server);

  final HttpServer server;

  Future<T> run<T>(Future<T> Function() action) =>
      HttpOverrides.runWithHttpOverrides(action, this);

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          if (proxyHost != null || proxyPort != null) {
            throw StateError('Unexpected ambient proxy');
          }
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        };

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      'PROXY 127.0.0.1:1';
}
