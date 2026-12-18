import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/agent_model.dart';
import 'package:test/test.dart';

const String _fixtureRoot = 'test/fixtures/agent_model';

final class _Fixture {
  _Fixture(this.json);

  final Map<String, Object?> json;

  String get id => json['id'] as String;
  String get kind => json['kind'] as String;
  String get scenario => json['scenario'] as String;
  String get file => json['file'] as String;
  String? get wire => json['wire'] as String?;
  String? get protectedSecret => json['protectedSecret'] as String?;

  Map<String, Object?> get expected {
    final value = json['expected'];
    if (value is! Map) throw StateError('fixture $id: expected must be a map');
    return value.cast<String, Object?>();
  }

  List<String> get toolNames {
    final value = json['tools'];
    if (value == null) return const <String>[];
    if (value is! List) throw StateError('fixture $id: tools must be a list');
    return value.cast<String>();
  }
}

void main() {
  final fixtures = _loadFixtures();
  final catalog = _loadToolCatalog();

  group('fixture manifest', () {
    test('is complete, unique and every fixture file is referenced', () {
      final ids = <String>{};
      final referenced = <String>{};
      for (final fixture in fixtures) {
        expect(
          ids.add(fixture.id),
          isTrue,
          reason: 'duplicate fixture id ${fixture.id}',
        );
        expect(
          fixture.scenario.trim(),
          isNotEmpty,
          reason: '${fixture.id}: scenario',
        );
        expect(
          const {'request', 'response', 'stream'},
          contains(fixture.kind),
          reason: '${fixture.id}: kind',
        );
        expect(
          referenced.add(fixture.file),
          isTrue,
          reason: '${fixture.id}: duplicate file ${fixture.file}',
        );
        final wire = fixture.wire;
        if (fixture.kind == 'request') {
          expect(wire, isNotNull, reason: '${fixture.id}: wire');
          expect(
            referenced.add(wire!),
            isTrue,
            reason: '${fixture.id}: duplicate wire $wire',
          );
        } else {
          expect(
            wire,
            isNull,
            reason: '${fixture.id}: only requests have wire',
          );
        }
        for (final name in fixture.toolNames) {
          expect(
            catalog,
            contains(name),
            reason: '${fixture.id}: unknown tool $name',
          );
        }
        if (fixture.protectedSecret != null) {
          expect(
            fixture.protectedSecret,
            isNot(isEmpty),
            reason: '${fixture.id}: protectedSecret',
          );
        }
        final expected = fixture.expected;
        final outcome = expected['outcome'];
        if (fixture.kind == 'request') {
          expect(outcome, 'ok', reason: fixture.id);
        } else {
          expect(
            const {'ok', 'error'},
            contains(outcome),
            reason: '${fixture.id}: outcome',
          );
          if (outcome == 'error') {
            final failure = expected['failure'];
            expect(failure, isA<String>(), reason: '${fixture.id}: failure');
            expect(
              () => AgentModelFailure.values.byName(failure as String),
              returnsNormally,
              reason: '${fixture.id}: unknown failure $failure',
            );
            if (fixture.kind == 'stream') {
              expect(
                const {'accept', 'finish'},
                contains(expected['stage']),
                reason: '${fixture.id}: error stage',
              );
            }
          }
          if (fixture.kind == 'stream' && outcome == 'ok') {
            expect(
              expected['events'],
              isA<List<Object?>>(),
              reason: '${fixture.id}: expected events',
            );
            expect(
              expected['finishReason'],
              isA<String>(),
              reason: '${fixture.id}: finishReason',
            );
          }
        }
      }

      final root = Directory(_fixtureRoot).absolute;
      final onDisk = <String>{};
      for (final entity in root.listSync(recursive: true)) {
        if (entity is! File) continue;
        final relative = entity.absolute.path
            .substring(root.path.length + 1)
            .replaceAll('\\', '/');
        if (const {
          'README.md',
          'manifest.json',
          'tools.json',
        }.contains(relative)) {
          continue;
        }
        onDisk.add(relative);
      }
      expect(
        referenced,
        equals(onDisk),
        reason: 'manifest must reference every fixture file exactly once',
      );
      for (final fixture in fixtures) {
        expect(
          File('$_fixtureRoot/${fixture.file}').existsSync(),
          isTrue,
          reason: '${fixture.id}: missing ${fixture.file}',
        );
        final wire = fixture.wire;
        if (wire != null) {
          expect(
            File('$_fixtureRoot/$wire').existsSync(),
            isTrue,
            reason: '${fixture.id}: missing $wire',
          );
        }
        if (fixture.kind == 'stream') {
          expect(
            _parseSseFile('$_fixtureRoot/${fixture.file}'),
            isNotEmpty,
            reason: '${fixture.id}: no SSE data payloads',
          );
        }
      }
    });
  });

  group('request golden bodies', () {
    for (final fixture in fixtures.where(
      (fixture) => fixture.kind == 'request',
    )) {
      test('${fixture.id}: ${fixture.scenario}', () {
        final spec = _readJsonMap('$_fixtureRoot/${fixture.file}');
        final wire = _readJsonMap('$_fixtureRoot/${fixture.wire!}');
        final request = _requestFromSpec(spec, catalog);

        expect(encodeAgentModelRequestMap(request), equals(wire));
        final bytes = encodeAgentModelRequestJson(request);
        expect(utf8.decode(bytes), jsonEncode(wire));
        expect(jsonDecode(utf8.decode(bytes)), equals(wire));
        expect(encodeAgentModelRequestJson(request), equals(bytes));
      });
    }
  });

  group('non-stream response samples', () {
    for (final fixture in fixtures.where(
      (fixture) => fixture.kind == 'response',
    )) {
      test('${fixture.id}: ${fixture.scenario}', () {
        _expectResponseFixture(fixture, catalog);
      });
    }
  });

  group('streaming SSE samples', () {
    for (final fixture in fixtures.where(
      (fixture) => fixture.kind == 'stream',
    )) {
      test('${fixture.id}: ${fixture.scenario}', () {
        _expectStreamFixture(fixture, catalog);
      });
    }
  });

  group('request encoding', () {
    test('applies model and stream overrides without mutating the request', () {
      final request = AgentModelRequest(
        model: 'gpt-4o-mini',
        messages: <AgentModelMessage>[AgentModelMessage.user('你好')],
      );
      final map = encodeAgentModelRequestMap(
        request,
        model: 'provider/model-v2',
        stream: true,
      );
      expect(map['model'], 'provider/model-v2');
      expect(map['stream'], isTrue);
      expect(map.containsKey('tools'), isFalse);
      expect(map.containsKey('tool_choice'), isFalse);
      expect(map['max_tokens'], 512);
      expect(map['temperature'], 0);
      // The request itself is untouched.
      expect(request.model, 'gpt-4o-mini');
      expect(request.stream, isFalse);
      final bytes = encodeAgentModelRequestJson(
        request,
        model: 'provider/model-v2',
        stream: true,
      );
      expect(jsonDecode(utf8.decode(bytes)), equals(map));
      // Explicit false/true overrides win in both directions.
      expect(
        encodeAgentModelRequestMap(request, stream: false)['stream'],
        isFalse,
      );
      expect(
        encodeAgentModelRequestMap(request, model: 'a' * 256)['model'],
        'a' * 256,
      );
    });

    test('rejects empty or unsafe model overrides as invalidInput', () {
      final request = AgentModelRequest(
        model: 'gpt-4o-mini',
        messages: <AgentModelMessage>[AgentModelMessage.user('你好')],
      );
      for (final bad in <String>[
        '',
        'bad model',
        'model\n',
        '模型',
        'a' * 257,
        'a/b c',
      ]) {
        expect(
          () => encodeAgentModelRequestMap(request, model: bad),
          _agentFailure(AgentModelFailure.invalidInput),
          reason: 'map override "$bad"',
        );
        expect(
          () => encodeAgentModelRequestJson(request, model: bad),
          _agentFailure(AgentModelFailure.invalidInput),
          reason: 'json override "$bad"',
        );
      }
      for (final good in <String>[
        'gpt-4o-mini',
        'openai/gpt-4o:2026-01-01',
        'local:qwen2.5-0.5b@q4',
        'model+plus_name',
      ]) {
        expect(encodeAgentModelRequestMap(request, model: good)['model'], good);
      }
    });

    test('omits tools and tool_choice when the request declares no tools', () {
      final request = AgentModelRequest(
        model: 'gpt-4o-mini',
        messages: <AgentModelMessage>[AgentModelMessage.user('hi')],
        toolChoice: 'required',
      );
      final map = encodeAgentModelRequestMap(request);
      expect(map.containsKey('tools'), isFalse);
      expect(map.containsKey('tool_choice'), isFalse);
    });

    test('carries tool_choice with tools and round-trips JSON bytes', () {
      final request = AgentModelRequest(
        model: 'gpt-4o-mini',
        messages: <AgentModelMessage>[AgentModelMessage.user('hi')],
        tools: <AgentModelTool>[_readFileTool],
        toolChoice: 'none',
        maxOutputTokens: 64,
        stream: true,
        temperature: 1.5,
      );
      final map = encodeAgentModelRequestMap(request);
      expect(map.keys, <String>[
        'model',
        'stream',
        'messages',
        'tools',
        'tool_choice',
        'max_tokens',
        'temperature',
      ]);
      expect(map['tool_choice'], 'none');
      expect(map['max_tokens'], 64);
      expect(map['temperature'], 1.5);
      expect(map['tools'], <Object?>[_readFileTool.toWire()]);
      expect(
        jsonDecode(utf8.decode(encodeAgentModelRequestJson(request))),
        equals(map),
      );
    });

    test('rejects a wire body above agentModelMaxRequestBytes', () {
      final ok = AgentModelRequest(
        model: 'gpt-4o-mini',
        messages: <AgentModelMessage>[AgentModelMessage.user('a' * 100000)],
      );
      expect(
        encodeAgentModelRequestJson(ok).length,
        lessThan(agentModelMaxRequestBytes),
      );

      // 200k control characters are 200k content units (within the request
      // limit) but expand to 6 bytes each in JSON, well above 1 MiB.
      final huge = AgentModelRequest(
        model: 'gpt-4o-mini',
        messages: <AgentModelMessage>[
          AgentModelMessage.user('\u0001' * 200000),
        ],
      );
      expect(
        () => encodeAgentModelRequestMap(huge),
        _agentFailure(AgentModelFailure.invalidInput),
      );
      expect(
        () => encodeAgentModelRequestJson(huge),
        _agentFailure(AgentModelFailure.invalidInput),
      );
    });
  });

  group('non-stream decoding edge cases', () {
    test('parses an empty usage object as present usage', () {
      final result = decodeAgentModelTurnJson(
        _completion(content: 'ok', usage: const <String, Object?>{}),
        tools: const <AgentModelTool>[],
      );
      expect(result.text, 'ok');
      expect(result.usage, isNotNull);
      expect(result.usage!.toJson(), isEmpty);
    });

    test('rejects malformed content and tool_calls shapes', () {
      final cases = <String, Object?>{
        'content is not a string': _completion(content: 123),
        'tool_calls is not a list': _completion(
          toolCalls: 'oops',
          finishReason: 'tool_calls',
        ),
        'tool_calls has 17 calls': _completion(
          toolCalls: <Object?>[for (var i = 0; i < 17; i++) _call('call_$i')],
          finishReason: 'tool_calls',
        ),
        'arguments is not a string': _completion(
          toolCalls: <Object?>[
            _call('call_1', arguments: const <String, Object?>{}),
          ],
          finishReason: 'tool_calls',
        ),
        'function is missing': _completion(
          toolCalls: <Object?>[
            <String, Object?>{'id': 'call_1', 'type': 'function'},
          ],
          finishReason: 'tool_calls',
        ),
        'name is malformed': _completion(
          toolCalls: <Object?>[_call('call_1', name: 'read file')],
          finishReason: 'tool_calls',
        ),
        'id is empty': _completion(
          toolCalls: <Object?>[_call('')],
          finishReason: 'tool_calls',
        ),
        'id is too long': _completion(
          toolCalls: <Object?>[_call('c' * 257)],
          finishReason: 'tool_calls',
        ),
        'id has a control character': _completion(
          toolCalls: <Object?>[_call('call\u00011')],
          finishReason: 'tool_calls',
        ),
      };
      cases.forEach((name, body) {
        expect(
          () => decodeAgentModelTurnJson(body, tools: _tools),
          _agentFailure(AgentModelFailure.invalidResponse),
          reason: name,
        );
      });
    });

    test('rejects duplicate registered tool declarations as invalidInput', () {
      final body = _completion(
        toolCalls: <Object?>[_call('call_1')],
        finishReason: 'tool_calls',
      );
      expect(
        () => decodeAgentModelTurnJson(
          body,
          tools: <AgentModelTool>[_readFileTool, _readFileTool],
        ),
        _agentFailure(AgentModelFailure.invalidInput),
      );
      // Names differing only by case are ambiguous too.
      final other = AgentModelTool(
        name: 'Read_File',
        inputSchema: _readFileTool.inputSchema,
      );
      expect(
        () => decodeAgentModelTurnJson(
          body,
          tools: <AgentModelTool>[_readFileTool, other],
        ),
        _agentFailure(AgentModelFailure.invalidInput),
      );
    });

    test('drops complete tool calls when finish_reason is length', () {
      final result = decodeAgentModelTurnJson(
        _completion(
          content: '半截答案',
          toolCalls: <Object?>[_call('call_1')],
          finishReason: 'length',
        ),
        tools: _tools,
      );
      expect(result.finishReason, AgentModelFinishReason.length);
      expect(result.text, '半截答案');
      expect(result.toolCalls, isEmpty);
      expect(result.isComplete, isFalse);
    });

    test(
      'drops tool calls for content_filter even when they are malformed',
      () {
        final result = decodeAgentModelTurnJson(
          _completion(
            content: null,
            toolCalls: 'not-a-list',
            finishReason: 'content_filter',
          ),
          tools: _tools,
        );
        expect(result.finishReason, AgentModelFinishReason.contentFilter);
        expect(result.text, '');
        expect(result.toolCalls, isEmpty);
      },
    );

    test('rejects oversized tool arguments with toolArgumentsInvalid', () {
      final hugeArgs = jsonEncode(<String, Object?>{
        'fileId': 'a' * (64 * 1024),
      });
      expect(
        utf8.encode(hugeArgs).length,
        greaterThan(agentModelMaxToolResultBytes),
      );
      expect(
        () => decodeAgentModelTurnJson(
          _completion(
            toolCalls: <Object?>[_call('call_1', arguments: hugeArgs)],
            finishReason: 'tool_calls',
          ),
          tools: _tools,
        ),
        _agentFailure(AgentModelFailure.toolArgumentsInvalid),
      );
    });

    test('accepts arbitrary object arguments for an empty schema', () {
      final openTool = AgentModelTool(name: 'open_tool');
      final result = decodeAgentModelTurnJson(
        _completion(
          toolCalls: <Object?>[
            _call(
              'call_open_1',
              name: 'open_tool',
              arguments: '{"anything":[1,2,{"x":true}],"nil":null}',
            ),
          ],
          finishReason: 'tool_calls',
        ),
        tools: <AgentModelTool>[openTool],
      );
      expect(result.toolCalls.single.name, 'open_tool');
      expect(result.toolCalls.single.arguments(), <String, Object?>{
        'anything': <Object?>[
          1,
          2,
          <String, Object?>{'x': true},
        ],
        'nil': null,
      });
    });

    test('rejects invalid UTF-8 body bytes as invalidResponse', () {
      for (final bytes in <List<int>>[
        <int>[0xff, 0xfe, 0xfd],
        <int>[],
        utf8.encode('not json'),
      ]) {
        expect(
          () => decodeAgentModelTurn(bytes, tools: _tools),
          _agentFailure(AgentModelFailure.invalidResponse),
        );
      }
    });

    test('treats an empty protectedSecret as disabled', () {
      final result = decodeAgentModelTurnJson(
        _completion(content: 'ok'),
        tools: _tools,
        protectedSecret: '',
      );
      expect(result.text, 'ok');
    });

    test('rejects non-object decoded bodies', () {
      for (final body in <Object?>[null, 'text', 42, <Object?>[]]) {
        expect(
          () => decodeAgentModelTurnJson(body, tools: _tools),
          _agentFailure(AgentModelFailure.invalidResponse),
        );
      }
    });

    test('preserves surrounding whitespace in stop text', () {
      final result = decodeAgentModelTurnJson(
        _completion(content: '  ok  '),
        tools: _tools,
      );
      expect(result.text, '  ok  ');
    });
  });

  group('streaming decoding edge cases', () {
    test(
      'finish before any payload is truncated and transportEnded is false',
      () {
        final decoder = AgentModelSseDecoder(tools: _tools);
        expect(decoder.transportEnded, isFalse);
        expect(
          () => decoder.finish(),
          _agentFailure(AgentModelFailure.truncated),
        );
        expect(decoder.transportEnded, isFalse);
        // The failed decoder stays failed and never accepts more data.
        expect(
          () => decoder.accept(_sseChunk(content: 'late')),
          _agentFailure(AgentModelFailure.truncated),
        );
        expect(
          () => decoder.finish(),
          _agentFailure(AgentModelFailure.truncated),
        );
      },
    );

    test('[DONE] alone ends the transport but is truncated', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      expect(decoder.accept('[DONE]'), isEmpty);
      expect(decoder.transportEnded, isTrue);
      expect(
        () => decoder.finish(),
        _agentFailure(AgentModelFailure.truncated),
      );
    });

    test('rejects payloads after [DONE]', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      expect(decoder.accept('[DONE]'), isEmpty);
      expect(
        () => decoder.accept(_sseChunk(content: 'late')),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
      // The failure replaces the pending truncation.
      expect(
        () => decoder.finish(),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
    });

    test('accepts repeated identical finish reasons', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      final events = _feed(decoder, <String>[
        _sseChunk(content: 'ok'),
        _sseChunk(finishReason: 'stop'),
        _sseChunk(finishReason: 'stop'),
        '[DONE]',
      ]);
      expect(events.single, isA<AgentModelTextDelta>());
      final result = decoder.finish();
      expect(result.text, 'ok');
      expect(result.finishReason, AgentModelFinishReason.stop);
    });

    test('stop without text is invalidResponse at finish', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      _feed(decoder, <String>[
        _sseChunk(content: '   '),
        _sseChunk(finishReason: 'stop'),
        '[DONE]',
      ]);
      expect(
        () => decoder.finish(),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
    });

    test('content arriving in the same frame as finish_reason is accepted', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      _feed(decoder, <String>[
        _sseChunk(content: 'fixture-note-01'),
        _sseChunk(content: ' 是合成笔记。', finishReason: 'stop'),
        '[DONE]',
      ]);
      expect(decoder.finish().text, 'fixture-note-01 是合成笔记。');
    });

    test('text and tool deltas in one frame emit content first', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      final events = _feed(decoder, <String>[
        _sseChunk(
          content: '先读文件。',
          toolCalls: <Object?>[
            _callDelta(
              0,
              id: 'call_1',
              name: 'read_file',
              arguments: '{"fileId":"fixture-note-01"}',
            ),
          ],
        ),
        _sseChunk(finishReason: 'tool_calls'),
        '[DONE]',
      ]);
      expect(events, hasLength(2));
      expect(events[0], isA<AgentModelTextDelta>());
      expect((events[0] as AgentModelTextDelta).delta, '先读文件。');
      expect(events[1], isA<AgentModelToolCallDelta>());
      final delta = events[1] as AgentModelToolCallDelta;
      expect(delta.index, 0);
      expect(delta.id, 'call_1');
      expect(delta.name, 'read_file');
      expect(delta.argumentsDelta, '{"fileId":"fixture-note-01"}');
      final result = decoder.finish();
      expect(result.text, '先读文件。');
      expect(result.finishReason, AgentModelFinishReason.toolCalls);
      expect(result.toolCalls.single.id, 'call_1');
    });

    test('tool call type must be function and must be observed', () {
      // A wrong type is rejected immediately.
      final wrongType = AgentModelSseDecoder(tools: _tools);
      expect(
        () => wrongType.accept(
          _sseChunk(
            toolCalls: <Object?>[
              _callDelta(
                0,
                id: 'call_1',
                name: 'read_file',
                arguments: '{}',
                type: 'text',
              ),
            ],
          ),
        ),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
      // A stream that never declares type=function is malformed at finish.
      final missingType = AgentModelSseDecoder(tools: _tools);
      _feed(missingType, <String>[
        _sseChunk(
          toolCalls: <Object?>[
            _callDelta(
              0,
              id: 'call_1',
              name: 'read_file',
              arguments: '{"fileId":"fixture-note-01"}',
              includeType: false,
            ),
          ],
        ),
        _sseChunk(finishReason: 'tool_calls'),
        '[DONE]',
      ]);
      expect(
        () => missingType.finish(),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
    });

    test('rejects name fragments over 128 characters', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      expect(
        () => decoder.accept(
          _sseChunk(
            toolCalls: <Object?>[_callDelta(0, id: 'call_1', name: 'a' * 129)],
          ),
        ),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
    });

    test('rejects argument fragments over 64 KiB as toolArgumentsInvalid', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      final huge = 'a' * (64 * 1024 + 1);
      expect(
        () => decoder.accept(
          _sseChunk(
            toolCalls: <Object?>[
              _callDelta(
                0,
                id: 'call_1',
                name: 'read_file',
                arguments: '{"fileId":"$huge"}',
              ),
            ],
          ),
        ),
        _agentFailure(AgentModelFailure.toolArgumentsInvalid),
      );
    });

    test('rejects text over agentModelMaxContentUnits', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      expect(decoder.accept(_sseChunk(content: 'a' * 150000)), hasLength(1));
      expect(
        () => decoder.accept(_sseChunk(content: 'b' * 150000)),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
    });

    test('a usage-only frame before content emits usage first', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      final events = _feed(decoder, <String>[
        _sseChunk(
          usageOnly: true,
          usage: const <String, Object?>{
            'prompt_tokens': 5,
            'completion_tokens': 0,
            'total_tokens': 5,
          },
        ),
        _sseChunk(content: 'ok'),
        _sseChunk(finishReason: 'stop'),
        '[DONE]',
      ]);
      expect(events, hasLength(2));
      expect(events.first, isA<AgentModelUsageEvent>());
      expect((events.first as AgentModelUsageEvent).usage.promptTokens, 5);
      expect(events.last, isA<AgentModelTextDelta>());
      final result = decoder.finish();
      expect(result.usage!.totalTokens, 5);
      expect(result.text, 'ok');
    });

    test('usage-only frame with malformed usage is invalidResponse', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      expect(
        () => decoder.accept(
          jsonEncode(<String, Object?>{
            'choices': <Object?>[],
            'usage': <String, Object?>{'prompt_tokens': -1},
          }),
        ),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
    });

    test('allows a repeated identical id in the same tool index', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      final events = _feed(decoder, <String>[
        _sseChunk(
          toolCalls: <Object?>[
            _callDelta(
              0,
              id: 'call_same',
              name: 'read_file',
              arguments: '{"fileId":',
            ),
          ],
        ),
        _sseChunk(
          toolCalls: <Object?>[
            _callDelta(0, id: 'call_same', arguments: '"fixture-note-01"}'),
          ],
        ),
        _sseChunk(finishReason: 'tool_calls'),
        '[DONE]',
      ]);
      final deltas = events.cast<AgentModelToolCallDelta>();
      expect(deltas.map((delta) => delta.id), <String?>[
        'call_same',
        'call_same',
      ]);
      final result = decoder.finish();
      expect(result.toolCalls.single.id, 'call_same');
      expect(
        result.toolCalls.single.argumentsJson,
        '{"fileId":"fixture-note-01"}',
      );
    });

    test('rejects a conflicting id for the same index', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      decoder.accept(
        _sseChunk(
          toolCalls: <Object?>[_callDelta(0, id: 'call_a', name: 'read_file')],
        ),
      );
      expect(
        () => decoder.accept(
          _sseChunk(
            toolCalls: <Object?>[_callDelta(0, id: 'call_b', arguments: '{}')],
          ),
        ),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
    });

    test('rejects a negative tool call index', () {
      final decoder = AgentModelSseDecoder(tools: _tools);
      expect(
        () => decoder.accept(
          _sseChunk(
            toolCalls: <Object?>[
              _callDelta(-1, id: 'call_1', name: 'read_file'),
            ],
          ),
        ),
        _agentFailure(AgentModelFailure.invalidResponse),
      );
    });

    test('rejects empty and non-object SSE payloads', () {
      for (final payload in <String>[
        '',
        '[]',
        '42',
        '"text"',
        '{"choices":{}}',
      ]) {
        final decoder = AgentModelSseDecoder(tools: _tools);
        expect(
          () => decoder.accept(payload),
          _agentFailure(AgentModelFailure.invalidResponse),
          reason: 'payload ${jsonEncode(payload)}',
        );
      }
    });

    test('rejects malformed choices and delta shapes', () {
      final payloads = <String>[
        '{"choices":[42]}',
        '{"choices":[{"delta":"oops"}]}',
        '{"choices":[{"delta":{"content":42}}]}',
        '{"choices":[{"delta":{"tool_calls":{}}}]}',
        '{"choices":[{"delta":{"tool_calls":[42]}}]}',
        '{"choices":[{"delta":{"tool_calls":[{"index":"0"}]}}]}',
        '{"choices":[{"delta":{"tool_calls":[{"index":0,"id":""}]}}]}',
        '{"choices":[{"delta":{"tool_calls":[{"index":0,"function":"oops"}]}}]}',
        '{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":42}}]}}]}',
        '{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":42}}]}}]}',
        '{"choices":[{"finish_reason":"function_call"}]}',
        '{"choices":[{"finish_reason":42}]}',
      ];
      for (final payload in payloads) {
        final decoder = AgentModelSseDecoder(tools: _tools);
        expect(
          () => decoder.accept(payload),
          _agentFailure(AgentModelFailure.invalidResponse),
          reason: payload,
        );
      }
    });
  });
}

// ---------------------------------------------------------------------------
// Fixture harness
// ---------------------------------------------------------------------------

List<_Fixture> _loadFixtures() {
  final manifest = _readJsonMap('$_fixtureRoot/manifest.json');
  if (manifest['schemaVersion'] != 1) {
    throw StateError('unsupported manifest schemaVersion');
  }
  final rawFixtures = manifest['fixtures'];
  if (rawFixtures is! List) throw StateError('manifest.fixtures missing');
  return <_Fixture>[
    for (final raw in rawFixtures)
      _Fixture((raw as Map).cast<String, Object?>()),
  ];
}

Map<String, AgentModelTool> _loadToolCatalog() {
  final toolsJson = _readJsonMap('$_fixtureRoot/tools.json');
  final rawTools = toolsJson['tools'];
  if (rawTools is! List) throw StateError('tools.json: tools missing');
  final catalog = <String, AgentModelTool>{};
  for (final raw in rawTools) {
    final json = (raw as Map).cast<String, Object?>();
    final name = json['name'] as String;
    final schema = json['inputSchema'];
    catalog[name] = AgentModelTool(
      name: name,
      description: json['description'] as String?,
      inputSchema: schema is Map
          ? schema.cast<String, Object?>()
          : const <String, Object?>{},
    );
  }
  return catalog;
}

Map<String, Object?> _readJsonMap(String path) {
  final Object? decoded = jsonDecode(File(path).readAsStringSync());
  if (decoded is! Map) throw StateError('not a JSON object: $path');
  return decoded.cast<String, Object?>();
}

List<AgentModelTool> _toolsFor(
  _Fixture fixture,
  Map<String, AgentModelTool> catalog,
) => <AgentModelTool>[
  for (final name in fixture.toolNames)
    catalog[name] ?? (throw StateError('${fixture.id}: unknown tool $name')),
];

AgentModelRequest _requestFromSpec(
  Map<String, Object?> spec,
  Map<String, AgentModelTool> catalog,
) {
  final rawMessages = spec['messages'];
  if (rawMessages is! List) throw StateError('request.messages missing');
  final messages = <AgentModelMessage>[];
  for (final raw in rawMessages) {
    final message = (raw as Map).cast<String, Object?>();
    final role = message['role'] as String;
    final content = message['content'] as String? ?? '';
    switch (role) {
      case 'system':
        messages.add(AgentModelMessage.system(content));
      case 'user':
        messages.add(AgentModelMessage.user(content));
      case 'assistant':
        final rawCalls = message['toolCalls'];
        final calls = <AgentToolCall>[
          if (rawCalls is List)
            for (final rawCall in rawCalls)
              _toolCallFromSpec((rawCall as Map).cast<String, Object?>()),
        ];
        messages.add(AgentModelMessage.assistant(content, toolCalls: calls));
      case 'tool':
        messages.add(
          AgentModelMessage.tool(
            toolCallId: message['toolCallId'] as String,
            content: content,
            name: message['name'] as String?,
          ),
        );
      default:
        throw StateError('unknown request message role: $role');
    }
  }
  final rawTools = spec['tools'];
  final toolNames = rawTools is List
      ? rawTools.cast<String>()
      : const <String>[];
  return AgentModelRequest(
    model: spec['model'] as String,
    messages: messages,
    tools: <AgentModelTool>[
      for (final name in toolNames)
        catalog[name] ?? (throw StateError('unknown request tool $name')),
    ],
    toolChoice: spec['toolChoice'] as String? ?? 'auto',
    maxOutputTokens: spec['maxOutputTokens'] as int? ?? 512,
    stream: spec['stream'] as bool? ?? false,
    temperature: (spec['temperature'] as num? ?? 0).toDouble(),
  );
}

AgentToolCall _toolCallFromSpec(Map<String, Object?> spec) => AgentToolCall(
  id: spec['id'] as String,
  name: spec['name'] as String,
  argumentsJson: spec['argumentsJson'] as String,
);

/// Parses the raw SSE fixture body the same way the transport does: `data:`
/// lines are collected until a blank line and joined with `\n`; the optional
/// single space after `data:` is stripped.
List<String> _parseSseFile(String path) {
  final payloads = <String>[];
  final dataLines = <String>[];
  void flush() {
    if (dataLines.isEmpty) return;
    payloads.add(dataLines.join('\n'));
    dataLines.clear();
  }

  for (final line in const LineSplitter().convert(
    File(path).readAsStringSync(),
  )) {
    if (line.isEmpty) {
      flush();
      continue;
    }
    if (line.startsWith(':')) continue;
    if (line.startsWith('data:')) {
      var value = line.substring('data:'.length);
      if (value.startsWith(' ')) value = value.substring(1);
      dataLines.add(value);
    }
  }
  flush();
  return payloads;
}

Map<String, Object?> _eventSummary(AgentModelEvent event) {
  if (event is AgentModelTextDelta) {
    return <String, Object?>{'type': 'text', 'delta': event.delta};
  }
  if (event is AgentModelToolCallDelta) {
    return <String, Object?>{
      'type': 'toolCall',
      'index': event.index,
      if (event.id != null) 'id': event.id,
      if (event.name != null) 'name': event.name,
      'argumentsDelta': event.argumentsDelta,
    };
  }
  if (event is AgentModelUsageEvent) {
    return <String, Object?>{'type': 'usage', 'usage': event.usage.toJson()};
  }
  throw StateError('SSE decoder must not emit terminal events: $event');
}

void _expectTurnResult(
  AgentModelTurnResult result,
  Map<String, Object?> expected,
  String reason,
) {
  expect(result.text, expected['text'] ?? '', reason: '$reason: text');
  expect(
    result.finishReason.wire,
    expected['finishReason'],
    reason: '$reason: finishReason',
  );
  expect(
    result.toolCalls.map((call) => call.toJson()).toList(),
    equals(expected['toolCalls'] ?? const <Object?>[]),
    reason: '$reason: toolCalls',
  );
  final usage = expected['usage'];
  if (usage == null) {
    expect(result.usage, isNull, reason: '$reason: usage');
  } else {
    expect(result.usage, isNotNull, reason: '$reason: usage');
    expect(result.usage!.toJson(), equals(usage), reason: '$reason: usage');
  }
  final finish = expected['finishReason'];
  expect(
    result.isComplete,
    finish == 'stop' || finish == 'tool_calls',
    reason: '$reason: isComplete',
  );
}

void _expectResponseFixture(
  _Fixture fixture,
  Map<String, AgentModelTool> catalog,
) {
  final tools = _toolsFor(fixture, catalog);
  final bytes = File('$_fixtureRoot/${fixture.file}').readAsBytesSync();
  final expected = fixture.expected;
  final outcome = expected['outcome'];
  final secret = fixture.protectedSecret;
  if (outcome == 'ok') {
    final result = decodeAgentModelTurn(
      bytes,
      tools: tools,
      protectedSecret: secret,
    );
    _expectTurnResult(result, expected, fixture.id);
    final decoded = jsonDecode(utf8.decode(bytes));
    final fromJson = decodeAgentModelTurnJson(
      decoded,
      tools: tools,
      protectedSecret: secret,
    );
    _expectTurnResult(fromJson, expected, '${fixture.id} (json)');
    return;
  }
  if (outcome != 'error') {
    throw StateError('${fixture.id}: unknown outcome $outcome');
  }
  final kind = AgentModelFailure.values.byName(expected['failure'] as String);
  _expectFailure(
    () => decodeAgentModelTurn(bytes, tools: tools, protectedSecret: secret),
    kind,
    '${fixture.id} (bytes)',
    forbidden: secret,
  );
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(bytes));
  } on FormatException {
    // Raw malformed bodies only apply to the byte decoder.
    return;
  }
  _expectFailure(
    () => decodeAgentModelTurnJson(
      decoded,
      tools: tools,
      protectedSecret: secret,
    ),
    kind,
    '${fixture.id} (json)',
    forbidden: secret,
  );
}

void _expectStreamFixture(
  _Fixture fixture,
  Map<String, AgentModelTool> catalog,
) {
  final payloads = _parseSseFile('$_fixtureRoot/${fixture.file}');
  final expected = fixture.expected;
  final outcome = expected['outcome'];
  final secret = fixture.protectedSecret;
  final decoder = AgentModelSseDecoder(
    tools: _toolsFor(fixture, catalog),
    protectedSecret: secret,
  );
  final events = <Map<String, Object?>>[];
  if (outcome == 'ok') {
    for (final payload in payloads) {
      events.addAll(decoder.accept(payload).map(_eventSummary));
    }
    expect(
      decoder.transportEnded,
      isTrue,
      reason: '${fixture.id}: finish reason observed',
    );
    final result = decoder.finish();
    expect(events, equals(expected['events']), reason: '${fixture.id}: events');
    _expectTurnResult(result, expected, fixture.id);
    // finish() is single-finalize and idempotent on success.
    expect(
      identical(decoder.finish(), result),
      isTrue,
      reason: '${fixture.id}: finish returns the cached result',
    );
    expect(
      () => decoder.accept(_sseChunk(finishReason: 'stop')),
      throwsStateError,
      reason: '${fixture.id}: accept after finalize',
    );
    return;
  }
  if (outcome != 'error') {
    throw StateError('${fixture.id}: unknown outcome $outcome');
  }
  final kind = AgentModelFailure.values.byName(expected['failure'] as String);
  final stage = expected['stage'];
  if (stage == 'accept') {
    AgentModelException? caught;
    for (final payload in payloads) {
      try {
        events.addAll(decoder.accept(payload).map(_eventSummary));
      } on AgentModelException catch (error) {
        caught = error;
        break;
      }
    }
    expect(caught, isNotNull, reason: '${fixture.id}: accept-stage failure');
    expect(caught!.kind, kind, reason: fixture.id);
    if (secret != null) {
      expect(
        caught.toString(),
        isNot(contains(secret)),
        reason: '${fixture.id}: sanitized exception',
      );
    }
    // A failed decoder stays failed and can never be finalized as success.
    _expectFailure(
      () => decoder.accept(_sseChunk(finishReason: 'stop')),
      kind,
      '${fixture.id}: accept after failure',
      forbidden: secret,
    );
    _expectFailure(
      () => decoder.finish(),
      kind,
      '${fixture.id}: finish after failure',
      forbidden: secret,
    );
    return;
  }
  if (stage != 'finish') {
    throw StateError('${fixture.id}: unknown error stage $stage');
  }
  for (final payload in payloads) {
    events.addAll(decoder.accept(payload).map(_eventSummary));
  }
  _expectFailure(
    () => decoder.finish(),
    kind,
    '${fixture.id}: finish-stage failure',
    forbidden: secret,
  );
  // The second finish throws the same failure instead of returning a result.
  _expectFailure(
    () => decoder.finish(),
    kind,
    '${fixture.id}: finish after failure',
    forbidden: secret,
  );
}

// ---------------------------------------------------------------------------
// Inline helpers for edge cases not worth a dedicated fixture file
// ---------------------------------------------------------------------------

final AgentModelTool _readFileTool = AgentModelTool(
  name: 'read_file',
  description: 'Read a file.',
  inputSchema: const <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'fileId': <String, Object?>{'type': 'string'},
    },
    'required': <Object?>['fileId'],
    'additionalProperties': false,
  },
);

final List<AgentModelTool> _tools = <AgentModelTool>[
  _readFileTool,
  AgentModelTool(
    name: 'list_files',
    inputSchema: const <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'directory': <String, Object?>{'type': 'string'},
      },
      'required': <Object?>['directory'],
      'additionalProperties': false,
    },
  ),
];

Map<String, Object?> _completion({
  Object? content = '',
  Object? toolCalls,
  String? finishReason = 'stop',
  Object? usage,
  Object? role = 'assistant',
}) => <String, Object?>{
  'choices': <Object?>[
    <String, Object?>{
      'index': 0,
      'message': <String, Object?>{
        'role': role,
        'content': content,
        'tool_calls': ?toolCalls,
      },
      'finish_reason': finishReason,
    },
  ],
  'usage': ?usage,
};

Map<String, Object?> _call(
  Object? id, {
  Object? name = 'read_file',
  Object? arguments = '{"fileId":"fixture-note-01"}',
  Object? type = 'function',
}) => <String, Object?>{
  'id': ?id,
  'type': type,
  'function': <String, Object?>{'name': name, 'arguments': arguments},
};

Map<String, Object?> _callDelta(
  int index, {
  String? id,
  String? name,
  String? arguments,
  String? type = 'function',
  bool includeType = true,
}) => <String, Object?>{
  'index': index,
  'id': ?id,
  if (includeType && type != null) 'type': type,
  if (name != null || arguments != null)
    'function': <String, Object?>{'name': ?name, 'arguments': ?arguments},
};

String _sseChunk({
  Object? content,
  List<Object?>? toolCalls,
  Object? finishReason,
  Map<String, Object?>? usage,
  bool usageOnly = false,
  Map<String, Object?>? deltaOverride,
}) {
  final delta =
      deltaOverride ??
      <String, Object?>{
        'role': 'assistant',
        'content': ?content,
        'tool_calls': ?toolCalls,
      };
  return jsonEncode(<String, Object?>{
    'id': 'chatcmpl-inline',
    'object': 'chat.completion.chunk',
    'model': 'gpt-4o-mini',
    'choices': usageOnly
        ? <Object?>[]
        : <Object?>[
            <String, Object?>{
              'index': 0,
              'delta': delta,
              'finish_reason': finishReason,
            },
          ],
    'usage': ?usage,
  });
}

List<AgentModelEvent> _feed(
  AgentModelSseDecoder decoder,
  List<String> payloads,
) => <AgentModelEvent>[
  for (final payload in payloads) ...decoder.accept(payload),
];

Matcher _agentFailure(AgentModelFailure kind) => throwsA(
  isA<AgentModelException>().having((error) => error.kind, 'kind', kind),
);

AgentModelException _expectFailure(
  void Function() action,
  AgentModelFailure kind,
  String reason, {
  String? forbidden,
}) {
  try {
    action();
  } on AgentModelException catch (error) {
    expect(error.kind, kind, reason: reason);
    if (forbidden != null) {
      expect(
        error.toString(),
        isNot(contains(forbidden)),
        reason: '$reason: exception must stay sanitized',
      );
    }
    return error;
  }
  throw StateError('expected AgentModelException(${kind.name}) for $reason');
}
