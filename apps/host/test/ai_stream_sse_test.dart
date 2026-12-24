import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/models/binding_params.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/process_http.dart';
import 'package:test/test.dart';

const secret = 'sk-private-provider-key';
const turns = [ChatTurn(role: 'user', content: 'Hello')];

/// One `data:` frame in the OpenAI-compatible streaming shape.
String frame(Map<String, Object?> payload) => 'data: ${jsonEncode(payload)}\n\n';

String textChunk(String content, {Object? finishReason}) => frame({
  'id': 'provider-private-id',
  'object': 'chat.completion.chunk',
  'choices': [
    {
      'index': 0,
      'delta': {'content': content},
      'finish_reason': finishReason,
    },
  ],
});

String roleChunk() => frame({
  'choices': [
    {
      'index': 0,
      'delta': {'role': 'assistant', 'content': ''},
      'finish_reason': null,
    },
  ],
});

Map<String, Object?> usageChunk({
  Object? usage = const {
    'prompt_tokens': 3,
    'completion_tokens': 2,
    'total_tokens': 5,
  },
}) => {
  'choices': [],
  'usage': ?usage,
};

/// Streaming response whose chunks are delivered one at a time, so split
/// frames, split UTF-8 sequences and CRLF handling are exercised for real.
GuardedStreamResponse sseResponse(
  List<List<int>> chunks, {
  int status = 200,
  Map<String, List<String>> headers = const {},
  void Function()? onCancel,
  bool never = false,
}) {
  late StreamController<List<int>> controller;
  var cancelled = false;
  controller = StreamController<List<int>>(
    onListen: () async {
      if (never) return;
      for (final chunk in chunks) {
        if (cancelled) return;
        controller.add(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      if (!cancelled) await controller.close();
    },
    onCancel: () {
      cancelled = true;
      onCancel?.call();
    },
  );
  return GuardedStreamResponse(
    statusCode: status,
    headers: headers,
    body: controller.stream,
  );
}

List<List<int>> bytes(List<String> chunks) => [
  for (final chunk in chunks) utf8.encode(chunk),
];

class StreamRequests {
  int count = 0;
  final bodies = <Map<String, dynamic>>[];
  final headers = <Map<String, String>>[];
  final methods = <String>[];
  final uris = <Uri>[];
  late Future<Result<GuardedStreamResponse>> Function() reply;

  Future<Result<GuardedStreamResponse>> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
  }) async {
    count++;
    methods.add(method);
    uris.add(uri);
    this.headers.add(headers);
    bodies.add(
      body == null
          ? <String, dynamic>{}
          : jsonDecode(utf8.decode(body)) as Map<String, dynamic>,
    );
    return reply();
  }
}

void main() {
  late StreamRequests requests;
  late OpenAiCompatibleChatAdapter adapter;
  late List<String> deltas;

  setUp(() {
    deltas = [];
    requests = StreamRequests();
    adapter = OpenAiCompatibleChatAdapter.withRequests(
      request: (method, uri, {headers = const {}, body}) async =>
          err(FailureCode.unavailable, 'buffered path must not run'),
      streamRequest: requests.request,
    );
  });

  Future<Result<MeteredChatResponse>> stream({
    String base = 'https://api.example/v1',
    String model = 'chat-model',
    List<ChatTurn> messages = turns,
    int? maxTokens,
    String apiKey = secret,
    Duration? timeout,
    void Function(String delta)? onDelta,
  }) => adapter.streamChat(
    baseUrl: Uri.parse(base),
    apiKey: apiKey,
    model: model,
    messages: messages,
    maxTokens: maxTokens,
    timeout: timeout,
    onDelta: onDelta ?? deltas.add,
  );

  void safe(Result<MeteredChatResponse> result, FailureCode code) {
    expect(result.isErr, isTrue);
    final failure = result.failureOrNull!;
    expect(failure.code, code);
    expect(failure.details, isEmpty);
    expect('$result $failure ${failure.message}', isNot(contains(secret)));
    expect('$result $failure', isNot(contains('provider-private-id')));
  }

  test('streams deltas over split chunks, CRLF and a split UTF-8 sequence', () async {
    final payload = [
      roleChunk(),
      textChunk('你'),
      textChunk('好'),
      textChunk(' world', finishReason: 'stop'),
      frame(usageChunk()),
      'data: [DONE]\n\n',
    ].join();
    // Split the byte stream inside a frame, inside a CRLF pair and inside the
    // multi-byte sequence of the first content delta.
    final raw = utf8.encode(payload.replaceAll('\n\n', '\r\n\r\n'));
    final marker = raw.indexOf(utf8.encode('你')[0]);
    final chunks = <List<int>>[
      raw.sublist(0, marker + 1),
      raw.sublist(marker + 1, marker + 40),
      raw.sublist(marker + 40),
    ];
    requests.reply = () async => Ok(sseResponse(chunks));

    final result = await stream();
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    final completion = result.value as ChatCompletion;
    expect(completion.text, '你好 world');
    expect(completion.inputTokens, 3);
    expect(completion.outputTokens, 2);
    expect(completion.totalTokens, 5);
    expect(deltas, ['你', '好', ' world']);
    expect(requests.count, 1);
    expect(requests.methods, ['POST']);
    expect(
      requests.uris.single.toString(),
      'https://api.example/v1/chat/completions',
    );
    expect(requests.headers.single, {
      'content-type': 'application/json',
      'authorization': 'Bearer $secret',
    });
    expect(requests.bodies.single['stream'], isTrue);
    expect(requests.bodies.single['stream_options'], {'include_usage': true});
    expect(requests.bodies.single['model'], 'chat-model');
    expect(requests.bodies.single['messages'], [
      {'role': 'user', 'content': 'Hello'},
    ]);
  });

  test('carries the normalized terminal and keeps a missing one unknown',
      () async {
    for (final (raw, expected) in <(Object?, String)>[
      ('stop', 'stop'),
      ('length', 'length'),
      ('content_filter', 'content_filter'),
      ('tool_calls', 'tool_calls'),
      ('function_call', 'tool_calls'),
      (null, 'unknown'),
      (' stop ', 'unknown'),
      (7, 'unknown'),
    ]) {
      requests.reply = () async => Ok(
        sseResponse(
          bytes([
            textChunk('answer'),
            if (raw != null) textChunk('', finishReason: raw),
            frame(usageChunk()),
            'data: [DONE]\n\n',
          ]),
        ),
      );
      final result = await stream();
      expect(result.isOk, isTrue, reason: '$raw');
      expect((result.value as ChatCompletion).finishReason, expected, reason: '$raw');
      expect(deltas, ['answer']);
      deltas.clear();
      requests.count = 0;
    }
  });

  test('honours explicit maxTokens and binding params in the stream request', () async {
    requests.reply = () async => Ok(
      sseResponse(bytes([textChunk('hi'), frame(usageChunk()), 'data: [DONE]\n\n'])),
    );
    final result = await adapter.streamChat(
      baseUrl: Uri.parse('https://api.example/custom/v1/'),
      apiKey: secret,
      model: 'chat-model',
      messages: turns,
      maxTokens: 17,
      params: const BindingParams(temperature: 0.4, topP: 0.9, jsonMode: true),
      onDelta: deltas.add,
    );
    expect(result.isOk, isTrue);
    expect(
      requests.uris.single.toString(),
      'https://api.example/custom/v1/chat/completions',
    );
    final body = requests.bodies.single;
    expect(body['max_tokens'], 17);
    expect(body['temperature'], 0.4);
    expect(body['top_p'], 0.9);
    expect(body['response_format'], {'type': 'json_object'});
  });

  test('retries exactly once without stream_options on a 4xx rejection', () async {
    var attempt = 0;
    requests.reply = () async {
      attempt++;
      if (attempt == 1) {
        return Ok(sseResponse(bytes(['{"error":"stream_options unsupported"}']), status: 400));
      }
      return Ok(
        sseResponse(bytes([textChunk('ok'), frame(usageChunk()), 'data: [DONE]\n\n'])),
      );
    };
    final result = await stream();
    expect(result.isOk, isTrue);
    expect((result.value as ChatCompletion).text, 'ok');
    expect(requests.count, 2);
    expect(requests.bodies[0]['stream_options'], {'include_usage': true});
    expect(requests.bodies[1].containsKey('stream_options'), isFalse);
    expect(requests.bodies[1]['stream'], isTrue);
  });

  test('auth, rate limit and server failures never retry', () async {
    for (final (status, code) in [
      (401, FailureCode.forbidden),
      (403, FailureCode.forbidden),
      (429, FailureCode.rateLimited),
      (500, FailureCode.modelUnavailable),
      (503, FailureCode.modelUnavailable),
      (302, FailureCode.modelUnavailable),
    ]) {
      var cancelled = false;
      requests.reply = () async => Ok(
        sseResponse(bytes([secret]), status: status, onCancel: () => cancelled = true),
      );
      safe(await stream(), code);
      expect(requests.count, 1);
      // The provider error body is never read, logged or retained.
      expect(cancelled, isTrue, reason: 'status $status must stop the relay');
      requests.count = 0;
    }
  });

  test('missing usage fails as modelUnavailable without inventing usage', () async {
    requests.reply = () async => Ok(
      sseResponse(bytes([textChunk('partial'), textChunk(' answer', finishReason: 'stop'), 'data: [DONE]\n\n'])),
    );
    safe(await stream(), FailureCode.modelUnavailable);
    // Deltas are an ephemeral preview only; no partial answer is published.
    expect(deltas, ['partial', ' answer']);
  });

  test('malformed usage never becomes zero usage', () async {
    for (final usage in <Object?>[
      null,
      {},
      [],
      'usage',
      {'prompt_tokens': -1, 'completion_tokens': 2, 'total_tokens': 1},
      {'prompt_tokens': 3.0, 'completion_tokens': 2, 'total_tokens': 5},
      {'prompt_tokens': 3, 'completion_tokens': '2', 'total_tokens': 5},
      {'prompt_tokens': 3, 'completion_tokens': 2, 'total_tokens': 6},
      {'prompt_tokens': 3, 'completion_tokens': -2, 'total_tokens': 1},
      {'prompt_tokens': 3, 'completion_tokens': 2, 'total_tokens': -5},
    ]) {
      requests.reply = () async => Ok(
        sseResponse(bytes([textChunk('x'), frame(usageChunk(usage: usage)), 'data: [DONE]\n\n'])),
      );
      safe(await stream(), FailureCode.modelUnavailable);
      expect(requests.count, 1);
      requests.count = 0;
    }
  });

  test('accepts genuine reported zero tokens', () async {
    requests.reply = () async => Ok(
      sseResponse(
        bytes([
          textChunk('x'),
          frame(
            usageChunk(
              usage: const {
                'prompt_tokens': 0,
                'completion_tokens': 0,
                'total_tokens': 0,
              },
            ),
          ),
          'data: [DONE]\n\n',
        ]),
      ),
    );
    final result = await stream();
    expect(result.value.totalTokens, 0);
  });

  test('token totals remain exact at the native integer boundary', () async {
    requests.reply = () async => Ok(
      sseResponse(
        bytes([
          textChunk('x'),
          frame(
            usageChunk(
              usage: const {
                'prompt_tokens': 9223372036854775806,
                'completion_tokens': 1,
                'total_tokens': 9223372036854775807,
              },
            ),
          ),
        ]),
      ),
    );
    expect((await stream()).value.totalTokens, 9223372036854775807);
    requests.reply = () async => Ok(
      sseResponse(
        bytes([
          textChunk('x'),
          frame(
            usageChunk(
              usage: const {
                'prompt_tokens': 9223372036854775807,
                'completion_tokens': 1,
                'total_tokens': 0,
              },
            ),
          ),
        ]),
      ),
    );
    safe(await stream(), FailureCode.modelUnavailable);
  });

  test('blank text conveys usage only when nothing else was produced', () async {
    requests.reply = () async => Ok(
      sseResponse(
        bytes([roleChunk(), textChunk('', finishReason: 'stop'), frame(usageChunk()), 'data: [DONE]\n\n']),
      ),
    );
    final result = await stream();
    expect(result.isOk, isTrue);
    expect(result.value, isA<BlankChatReply>());
    expect(result.value.totalTokens, 5);
    expect(deltas, isEmpty);
  });

  test('tool calls, function calls, audio and tool finish reasons fail', () async {
    final payloads = <String>[
      frame({
        'choices': [
          {
            'delta': {
              'role': 'assistant',
              'tool_calls': [
                {
                  'index': 0,
                  'function': {'name': 'x', 'arguments': '{}'},
                },
              ],
            },
            'finish_reason': 'tool_calls',
          },
        ],
      }),
      frame({
        'choices': [
          {
            'delta': {'function_call': {'name': 'x'}},
            'finish_reason': null,
          },
        ],
      }),
      frame({
        'choices': [
          {'delta': {'audio': {'id': 'a'}}, 'finish_reason': null},
        ],
      }),
      frame({
        'choices': [
          {'delta': {'content': ''}, 'finish_reason': 'tool_calls'},
        ],
      }),
      frame({
        'choices': [
          {'delta': {'content': ''}, 'finish_reason': 'function_call'},
        ],
      }),
      frame({
        'choices': [
          {'delta': {'content': ''}, 'finish_reason': ' stop '},
        ],
      }),
      frame({
        'choices': [
          {'delta': {'content': ''}, 'finish_reason': 7},
        ],
      }),
    ];
    for (final payload in payloads) {
      requests.reply = () async => Ok(
        sseResponse(bytes([payload, frame(usageChunk()), 'data: [DONE]\n\n'])),
      );
      safe(await stream(), FailureCode.modelUnavailable);
      expect(requests.count, 1);
      requests.count = 0;
    }
  });

  test('malformed frames, roles and payloads fail closed', () async {
    for (final payload in <String>[
      'data: not-json\n\n',
      'data: []\n\n',
      'data: {}\n\n',
      'data: {"choices":{}}\n\n',
      'data: {"choices":[null]}\n\n',
      'data: {"choices":[{"delta":"text"}]}\n\n',
      'data: {"choices":[{"delta":{"role":"user","content":"x"}}]}\n\n',
      'data: {"choices":[{"delta":{"content":7}}]}\n\n',
      'data: {"choices":[{"delta":{"content":["x"]}}]}\n\n',
      'data: {"usage":"none"}\n\n',
      'data: \n\n',
    ]) {
      requests.reply = () async => Ok(
        sseResponse(bytes([payload, frame(usageChunk()), 'data: [DONE]\n\n'])),
      );
      safe(await stream(), FailureCode.modelUnavailable);
      requests.count = 0;
    }
  });

  test('comments, keep-alives and events after [DONE] are ignored', () async {
    requests.reply = () async => Ok(
      sseResponse(
        bytes([
          ': keep-alive\n\n',
          'event: message\n',
          textChunk('a'),
          'id: 1\nretry: 10\n\n',
          'data: [DONE]\n\n',
          textChunk('ignored'),
          frame(usageChunk()),
        ]),
      ),
    );
    final result = await stream();
    expect((result.value as ChatCompletion).text, 'a');
    expect(deltas, ['a']);
  });

  test('oversized line and oversized assembled text fail closed', () async {
    requests.reply = () async => Ok(
      sseResponse(bytes(['data: ${'x' * (256 * 1024 + 1)}\n\n'])),
    );
    safe(await stream(), FailureCode.modelUnavailable);
    requests.count = 0;
    requests.reply = () async => Ok(
      sseResponse(
        bytes([
          for (var i = 0; i < 12; i++) textChunk('y' * (100 * 1024)),
          frame(usageChunk()),
        ]),
      ),
    );
    safe(await stream(), FailureCode.modelUnavailable);
  });

  test('invalid input performs no request', () async {
    requests.reply = () async => Ok(sseResponse(bytes([])));
    for (final model in ['', '  ', 'bad\nmodel']) {
      safe(await stream(model: model), FailureCode.invalidArgument);
    }
    for (final messages in <List<ChatTurn>>[
      [],
      [const ChatTurn(role: 'tool', content: 'text')],
      [const ChatTurn(role: 'user', content: '  ')],
    ]) {
      safe(await stream(messages: messages), FailureCode.invalidArgument);
    }
    for (final max in [0, -1]) {
      safe(await stream(maxTokens: max), FailureCode.invalidArgument);
    }
    for (final key in ['', 'bad\r\nkey']) {
      safe(await stream(apiKey: key), FailureCode.invalidArgument);
    }
    for (final base in [
      'https://api.example/v1?key=$secret',
      'https://$secret@api.example/v1',
      'https://api.example/v1#fragment',
      'file:///v1',
    ]) {
      safe(await stream(base: base), FailureCode.invalidArgument);
    }
    safe(
      await stream(timeout: Duration.zero),
      FailureCode.invalidArgument,
    );
    expect(requests.count, 0);
  });

  test('transport failures and stream errors cannot leak credentials', () async {
    for (final code in [FailureCode.forbidden, FailureCode.unavailable]) {
      requests.reply = () async => err(code, secret, {'raw': secret});
      safe(
        await stream(),
        code == FailureCode.forbidden
            ? FailureCode.forbidden
            : FailureCode.modelUnavailable,
      );
    }
    for (final error in [TimeoutException(secret), StateError(secret)]) {
      requests.reply = () async => throw error;
      safe(await stream(), FailureCode.modelUnavailable);
    }
    requests.reply = () async => Ok(sseResponse(bytes([])));
    final controller = StreamController<List<int>>();
    requests.reply = () async => Ok(
      GuardedStreamResponse(
        statusCode: 200,
        headers: const {},
        body: controller.stream,
      ),
    );
    unawaited(
      Future<void>.delayed(Duration.zero, () {
        controller.add(utf8.encode(textChunk('partial')));
        controller.addError(StateError(secret));
      }),
    );
    safe(await stream(), FailureCode.modelUnavailable);
    expect(deltas, ['partial']);
  });

  test('deadline aborts the relay and cancels the body stream', () async {
    var cancelled = false;
    requests.reply = () async => Ok(
      sseResponse(const [], never: true, onCancel: () => cancelled = true),
    );
    safe(
      await stream(timeout: const Duration(milliseconds: 60)),
      FailureCode.modelUnavailable,
    );
    expect(cancelled, isTrue, reason: 'a deadline must stop the worker relay');
  });

  test('buffered fallback delivers one final delta when no stream transport', () async {
    final buffered = OpenAiCompatibleChatAdapter.withRequest(
      (method, uri, {headers = const {}, body}) async => Ok(
        GuardedResponse(
          statusCode: 200,
          headers: const {},
          body: utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'buffered'},
                },
              ],
              'usage': {
                'prompt_tokens': 3,
                'completion_tokens': 2,
                'total_tokens': 5,
              },
            }),
          ),
        ),
      ),
    );
    final result = await buffered.streamChat(
      baseUrl: Uri.parse('https://api.example/v1'),
      apiKey: secret,
      model: 'chat-model',
      messages: turns,
      onDelta: deltas.add,
    );
    expect((result.value as ChatCompletion).text, 'buffered');
    expect(deltas, ['buffered']);
  });

  group('a provider that ignores stream:true', () {
    String completion({
      Object? content = 'ordinary',
      Object? usage = const {
        'prompt_tokens': 7,
        'completion_tokens': 3,
        'total_tokens': 10,
      },
      Object? toolCalls,
      Object? finishReason,
    }) => jsonEncode({
      'id': 'provider-private-id',
      'choices': [
        {
          'message': {
            'role': 'assistant',
            'content': content,
            'tool_calls': ?toolCalls,
          },
          'finish_reason': ?finishReason,
        },
      ],
      'usage': ?usage,
    });

    test('answers 200 JSON as one final delta without retrying', () async {
      requests.reply = () async => Ok(
        sseResponse(
          bytes([completion()]),
          headers: const {
            'content-type': ['application/json'],
          },
        ),
      );
      final result = await stream();
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      final value = result.value as ChatCompletion;
      expect(value.text, 'ordinary');
      expect(value.inputTokens, 7);
      expect(value.outputTokens, 3);
      expect(value.totalTokens, 10);
      // One validated delta, never an incremental preview of a buffered reply.
      expect(deltas, ['ordinary']);
      // A JSON answer is a complete reply: no stream_options retry loop.
      expect(requests.count, 1);
      expect(requests.bodies.single['stream'], isTrue);
    });

    test('resolves a JSON body split across chunks', () async {
      final raw = utf8.encode('  \n${completion(content: '你😀好')}');
      final marker = raw.indexOf(utf8.encode('😀')[0]);
      requests.reply = () async => Ok(
        sseResponse([
          raw.sublist(0, marker + 1),
          raw.sublist(marker + 1, raw.length - 3),
          raw.sublist(raw.length - 3),
        ]),
      );
      final result = await stream();
      expect((result.value as ChatCompletion).text, '你😀好');
      expect(deltas, ['你😀好']);
      expect(requests.count, 1);
    });

    test('keeps the buffered validation rules for blank and tool output', () async {
      for (final body in <String>[
        completion(usage: null),
        completion(usage: const {'prompt_tokens': 7, 'completion_tokens': 3}),
        completion(
          usage: const {
            'prompt_tokens': 7,
            'completion_tokens': 3,
            'total_tokens': 11,
          },
        ),
        completion(content: '', toolCalls: [
          {'function': {'name': 'x'}},
        ]),
        completion(content: '', finishReason: 'tool_calls'),
        completion(content: 7),
        '{"error":"provider-private-id"}',
        '[]',
        'not json at all',
        '',
      ]) {
        requests.reply = () async => Ok(sseResponse(bytes([body])));
        safe(await stream(), FailureCode.modelUnavailable);
        expect(deltas, isEmpty, reason: body);
        expect(requests.count, 1);
        requests.count = 0;
      }
    });

    test('a blank JSON reply conveys usage only and emits no delta', () async {
      requests.reply = () async => Ok(
        sseResponse(bytes([completion(content: '', finishReason: 'stop')])),
      );
      final result = await stream();
      expect(result.isOk, isTrue);
      expect(result.value, isA<BlankChatReply>());
      expect(result.value.totalTokens, 10);
      expect(deltas, isEmpty);
    });

    test('a JSON completion carries its normalized finish reason', () async {
      for (final (raw, expected) in <(Object?, String)>[
        ('stop', 'stop'),
        ('length', 'length'),
        ('content_filter', 'content_filter'),
        ('tool_calls', 'tool_calls'),
        (null, 'unknown'),
        (7, 'unknown'),
      ]) {
        requests.reply = () async =>
            Ok(sseResponse(bytes([completion(finishReason: raw)])));
        final result = await stream();
        expect(result.isOk, isTrue, reason: '$raw');
        expect(
          (result.value as ChatCompletion).finishReason,
          expected,
          reason: '$raw',
        );
        requests.count = 0;
      }
    });

    test('real SSE bodies keep streaming incrementally', () async {
      requests.reply = () async => Ok(
        sseResponse(
          bytes([
            textChunk('one '),
            textChunk('two', finishReason: 'stop'),
            frame(usageChunk()),
            'data: [DONE]\n\n',
          ]),
        ),
      );
      final result = await stream();
      expect((result.value as ChatCompletion).text, 'one two');
      expect(deltas, ['one ', 'two']);
    });
  });
}
