// R3/G3c evidence generator.
//
// Re-executes every protocol sample (core OpenAI-compatible fixtures and, when
// present, the client Qwen local-template fixtures) through the real protocol
// codec and writes `evidence/r3/batch1/G3c/protocol-matrix.json`. Run from
// `apps/client_flutter`:
//
//   dart run tool/g3c_evidence.dart
//
// The script only asserts deterministic protocol behaviour on this host; it
// never claims ARM64 device inference (see model-metrics.json / README).

import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/official_agent/official_local_model_budget.dart';
import 'package:client_flutter/features/official_agent/official_local_model_template.dart';
import 'package:crypto/crypto.dart';
import 'package:jingyu_core/agent_model.dart';

const String _coreFixtureDir =
    '../../packages/jingyu_core/test/fixtures/agent_model';
const String _qwenFixtureDir = 'test/fixtures/agent_model/qwen25';
const String _evidenceDir = 'evidence/r3/batch1/G3c';
const List<String> _qwenForbiddenDeltaMarkers = <String>[
  '<tool_call>',
  '</tool_call>',
  '<|im_end|>',
  '<|endoftext|>',
  '<|im_start|>',
];

Map<String, Object?> _readJson(String path) =>
    (jsonDecode(File(path).readAsStringSync()) as Map).cast<String, Object?>();

Map<String, AgentModelTool> _loadTools(String dir) {
  final file = File('$dir/tools.json');
  if (!file.existsSync()) return const <String, AgentModelTool>{};
  final raw = _readJson(file.path);
  final out = <String, AgentModelTool>{};
  for (final entry in (raw['tools']! as List<Object?>)) {
    final map = (entry! as Map).cast<String, Object?>();
    final tool = AgentModelTool(
      name: map['name']! as String,
      description: map['description'] as String?,
      inputSchema: ((map['inputSchema'] as Map?) ?? const <String, Object?>{})
          .cast<String, Object?>(),
    );
    out[tool.name] = tool;
  }
  return out;
}

List<AgentModelTool> _pickTools(
  Map<String, AgentModelTool> all,
  List<Object?> names,
) => <AgentModelTool>[for (final name in names) ?all[name]];

AgentModelRequest _requestFromSpec(
  Map<String, Object?> spec,
  Map<String, AgentModelTool> allTools,
) {
  final messages = <AgentModelMessage>[];
  for (final raw in (spec['messages']! as List<Object?>)) {
    final map = (raw! as Map).cast<String, Object?>();
    final role = map['role']! as String;
    final content = (map['content'] as String?) ?? '';
    switch (role) {
      case 'system':
        messages.add(AgentModelMessage.system(content));
      case 'user':
        messages.add(AgentModelMessage.user(content));
      case 'assistant':
        messages.add(
          AgentModelMessage.assistant(
            content,
            toolCalls: <AgentToolCall>[
              for (final c in (map['toolCalls'] as List<Object?>? ?? const []))
                AgentToolCall(
                  id: (c! as Map)['id']! as String,
                  name: c['name']! as String,
                  argumentsJson: c['argumentsJson']! as String,
                ),
            ],
          ),
        );
      case 'tool':
        messages.add(
          AgentModelMessage.tool(
            toolCallId: map['toolCallId']! as String,
            content: content,
            name: map['name'] as String?,
          ),
        );
      default:
        throw StateError('unknown role $role');
    }
  }
  return AgentModelRequest(
    model: spec['model']! as String,
    messages: messages,
    tools: _pickTools(allTools, (spec['tools'] as List<Object?>?) ?? const []),
    toolChoice: (spec['toolChoice'] as String?) ?? 'auto',
    maxOutputTokens: (spec['maxOutputTokens'] as int?) ?? 512,
    stream: (spec['stream'] as bool?) ?? false,
    temperature: ((spec['temperature'] as num?) ?? 0).toDouble(),
  );
}

List<String> _ssePayloads(String text) {
  final payloads = <String>[];
  final data = <String>[];
  void dispatch() {
    if (data.isEmpty) return;
    payloads.add(data.join('\n'));
    data.clear();
  }

  for (final rawLine in text.split('\n')) {
    final line = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    if (line.isEmpty) {
      dispatch();
      continue;
    }
    if (line.startsWith(':')) continue;
    if (!line.startsWith('data:')) continue;
    var value = line.substring(5);
    if (value.startsWith(' ')) value = value.substring(1);
    data.add(value);
  }
  if (data.isNotEmpty) {
    // Tolerate a final event without a trailing blank line only when the file
    // did not end with a newline; the parser above already handled normal files.
    if (!text.endsWith('\n')) dispatch();
  }
  return payloads;
}

Map<String, Object?> _eventSummary(AgentModelEvent event) => switch (event) {
  AgentModelTextDelta(:final delta) => <String, Object?>{
    'type': 'text',
    'delta': delta,
  },
  AgentModelToolCallDelta(
    :final index,
    :final id,
    :final name,
    :final argumentsDelta,
  ) =>
    <String, Object?>{
      'type': 'toolCall',
      'index': index,
      'id': ?id,
      'name': ?name,
      'argumentsDelta': argumentsDelta,
    },
  AgentModelUsageEvent(:final usage) => <String, Object?>{
    'type': 'usage',
    'usage': usage.toJson(),
  },
  _ => <String, Object?>{'type': event.runtimeType.toString()},
};

Map<String, Object?> _callJson(AgentToolCall call, {required bool stream}) {
  final json = call.toJson();
  if (!stream) json.remove('index');
  return json;
}

bool _deepEquals(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !_deepEquals(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

Map<String, Object?> _runCoreFixture(
  Map<String, Object?> fixture,
  String dir,
  Map<String, AgentModelTool> allTools,
) {
  final id = fixture['id']! as String;
  final kind = fixture['kind']! as String;
  final file = fixture['file']! as String;
  final expected = (fixture['expected']! as Map).cast<String, Object?>();
  final tools = _pickTools(
    allTools,
    (fixture['tools'] as List<Object?>?) ?? const [],
  );
  final secret = fixture['protectedSecret'] as String?;
  var actualOutcome = 'ok';
  var match = false;
  String? actualFailure;
  String? actualStage;
  final problems = <String>[];

  try {
    switch (kind) {
      case 'request':
        final spec = _readJson('$dir/$file');
        final wire = _readJson('$dir/${fixture['wire']! as String}');
        final request = _requestFromSpec(spec, allTools);
        final encoded = encodeAgentModelRequestMap(request);
        match = _deepEquals(encoded, wire);
        if (!match) problems.add('encoded request body differs from wire');
      case 'response':
        final bytes = File('$dir/$file').readAsBytesSync();
        if (expected['outcome'] == 'ok') {
          final result = decodeAgentModelTurn(
            bytes,
            tools: tools,
            protectedSecret: secret,
          );
          final calls = <Object?>[
            for (final call in result.toolCalls) _callJson(call, stream: false),
          ];
          match =
              result.text == (expected['text'] as String? ?? '') &&
              _deepEquals(calls, expected['toolCalls'] ?? const <Object?>[]) &&
              result.finishReason.wire == expected['finishReason'] &&
              _deepEquals(result.usage?.toJson(), expected['usage']);
          if (!match) problems.add('decoded result differs from expected');
        } else {
          try {
            decodeAgentModelTurn(bytes, tools: tools, protectedSecret: secret);
            actualOutcome = 'ok';
            problems.add('expected failure but decode succeeded');
          } on AgentModelException catch (error) {
            actualOutcome = 'error';
            actualFailure = error.kind.name;
            match = error.kind.name == expected['failure'];
            if (!match) {
              problems.add(
                'expected ${expected['failure']} got ${error.kind.name}',
              );
            }
          }
        }
      case 'stream':
        final text = File('$dir/$file').readAsStringSync();
        final payloads = _ssePayloads(text);
        final decoder = AgentModelSseDecoder(
          tools: tools,
          protectedSecret: secret,
        );
        final events = <AgentModelEvent>[];
        if (expected['outcome'] == 'ok') {
          for (final payload in payloads) {
            events.addAll(decoder.accept(payload));
          }
          final result = decoder.finish();
          final summaries = <Object?>[
            for (final event in events) _eventSummary(event),
          ];
          final calls = <Object?>[
            for (final call in result.toolCalls) _callJson(call, stream: true),
          ];
          match =
              decoder.transportEnded &&
              _deepEquals(summaries, expected['events']) &&
              result.text == (expected['text'] as String? ?? '') &&
              _deepEquals(calls, expected['toolCalls'] ?? const <Object?>[]) &&
              result.finishReason.wire == expected['finishReason'] &&
              _deepEquals(result.usage?.toJson(), expected['usage']);
          if (!match) problems.add('stream events/result differ from expected');
        } else {
          final expectedStage = expected['stage'] as String? ?? 'finish';
          var thrown = false;
          try {
            for (final payload in payloads) {
              events.addAll(decoder.accept(payload));
            }
            decoder.finish();
          } on AgentModelException catch (error) {
            thrown = true;
            actualOutcome = 'error';
            actualFailure = error.kind.name;
            actualStage = events.isEmpty && expectedStage == 'accept'
                ? 'accept'
                : null;
            // Determine the real stage: re-run up to the failing payload.
            var stage = 'finish';
            final probe = AgentModelSseDecoder(
              tools: tools,
              protectedSecret: secret,
            );
            for (final payload in payloads) {
              try {
                probe.accept(payload);
              } on AgentModelException {
                stage = 'accept';
                break;
              }
            }
            actualStage = stage;
            match =
                error.kind.name == expected['failure'] &&
                stage == expectedStage;
            if (!match) {
              problems.add(
                'expected ${expected['failure']}@$expectedStage got '
                '${error.kind.name}@$stage',
              );
            }
          }
          if (!thrown) {
            actualOutcome = 'ok';
            problems.add('expected failure but stream decoded');
          }
        }
      default:
        problems.add('unknown fixture kind $kind');
    }
  } on Object catch (error) {
    actualOutcome = 'error';
    problems.add('unexpected ${error.runtimeType}');
  }

  return <String, Object?>{
    'id': id,
    'kind': kind,
    'file': file,
    'scenario': fixture['scenario'],
    'expectedOutcome': expected['outcome'],
    'expectedFailure': ?expected['failure'],
    'expectedStage': ?expected['stage'],
    'actualOutcome': actualOutcome,
    'actualFailure': ?actualFailure,
    'actualStage': ?actualStage,
    'match': match,
    if (problems.isNotEmpty) 'problems': problems,
  };
}

Map<String, Object?> _runSuite({
  required String name,
  required String dir,
  required List<String> capabilities,
}) {
  final manifestPath = '$dir/manifest.json';
  if (!File(manifestPath).existsSync()) {
    return <String, Object?>{
      'name': name,
      'status': 'missing',
      'fixtures': 0,
      'matched': 0,
      'samples': const <Object?>[],
    };
  }
  final manifest = _readJson(manifestPath);
  final allTools = _loadTools(dir);
  final samples = <Object?>[];
  var matched = 0;
  for (final raw in (manifest['fixtures']! as List<Object?>)) {
    final fixture = (raw! as Map).cast<String, Object?>();
    final result = _runCoreFixture(fixture, dir, allTools);
    if (result['match'] == true) matched++;
    samples.add(result);
  }
  return <String, Object?>{
    'name': name,
    'status': matched == samples.length ? 'pass' : 'fail',
    'manifest': '$dir/manifest.json'.replaceFirst('../../', ''),
    'fixtures': samples.length,
    'matched': matched,
    'capabilities': capabilities,
    'samples': samples,
  };
}

List<String> _splitChunks(String output, int chunkSize) {
  if (chunkSize <= 0) return <String>[output];
  final runes = output.runes.toList(growable: false);
  final chunks = <String>[];
  for (var i = 0; i < runes.length; i += chunkSize) {
    final end = i + chunkSize > runes.length ? runes.length : i + chunkSize;
    chunks.add(String.fromCharCodes(runes.sublist(i, end)));
  }
  return chunks;
}

Map<String, Object?> _qwenCallJson(AgentToolCall call) {
  final json = call.toJson();
  json.remove('index');
  return json;
}

bool _qwenDeltasSafe(List<String> deltas) {
  for (final delta in deltas) {
    for (final marker in _qwenForbiddenDeltaMarkers) {
      if (delta.contains(marker)) return false;
    }
  }
  return true;
}

Future<Map<String, Object?>> _runQwenFixture(
  Map<String, Object?> fixture,
  String dir,
  Map<String, AgentModelTool> allTools,
  String defaultTaskId,
) async {
  final id = fixture['id']! as String;
  final kind = fixture['kind']! as String;
  final expected = (fixture['expected']! as Map).cast<String, Object?>();
  final problems = <String>[];
  var match = false;
  var actualOutcome = 'ok';
  String? actualFailure;
  String? actualCode;
  Map<String, Object?>? details;

  try {
    final spec = _readJson('$dir/${fixture['request']! as String}');
    final request = _requestFromSpec(spec, allTools);
    if (kind == 'prompt') {
      const template = Qwen25HermesTemplate();
      if (expected['outcome'] == 'ok') {
        final prompt = template.renderPrompt(request);
        final golden = File('$dir/${fixture['file']! as String}')
            .readAsStringSync();
        final bytes = utf8.encode(prompt).length;
        final digest = sha256.convert(utf8.encode(prompt)).toString();
        match =
            prompt == golden &&
            bytes == expected['promptBytes'] &&
            digest == expected['promptSha256'];
        if (!match) problems.add('rendered prompt differs from golden');
        details = <String, Object?>{
          'promptSha256': digest,
          'promptBytes': bytes,
          'toolCount': request.tools.length,
        };
      } else {
        try {
          template.renderPrompt(request);
          actualOutcome = 'ok';
          problems.add('expected prompt rendering failure');
        } on AgentModelException catch (error) {
          actualOutcome = 'error';
          actualFailure = error.kind.name;
          actualCode = error.code;
          match =
              error.kind.name == expected['failure'] &&
              error.code == expected['code'];
          if (!match) {
            problems.add(
              'expected ${expected['failure']}/${expected['code']} '
              'got ${error.kind.name}/${error.code}',
            );
          }
        }
      }
    } else if (kind == 'parse') {
      final output = File('$dir/${fixture['file']! as String}')
          .readAsStringSync();
      final chunkSize = (fixture['chunkSize'] as int?) ?? 0;
      final chunks = _splitChunks(output, chunkSize);
      final filter = Qwen25HermesOutputFilter();
      final deltas = <String>[];
      for (final chunk in chunks) {
        deltas.addAll(filter.add(chunk));
      }
      final result = filter.finish();
      deltas.addAll(result.finalDeltas);
      final taskId = (fixture['taskId'] as String?) ?? defaultTaskId;
      final turnIndex = (fixture['turnIndex'] as int?) ?? 0;
      const counter = ApproximateLocalTokenCounter();
      final outputTokens = counter.count(result.rawOutput);
      final ledger = OfficialLocalToolCallLedger.inMemory();
      final safe = _qwenDeltasSafe(deltas);
      if (!safe) problems.add('a text delta leaked tool/role markup');
      final expectedDeltas = expected['textDeltas'];
      if (expectedDeltas is List<Object?>) {
        if (!_deepEquals(deltas, expectedDeltas)) {
          problems.add('text deltas differ from expected');
        }
      }
      try {
        final outcome = await finalizeQwen25HermesTurn(
          filter: result,
          request: request,
          taskId: taskId,
          turnIndex: turnIndex,
          outputTokens: outputTokens,
          maxOutputTokens: request.maxOutputTokens,
          ledger: ledger,
        );
        details = <String, Object?>{
          'finishReason': outcome.finishReason.wire,
          'text': outcome.text,
          'toolCalls': <Object?>[
            for (final call in outcome.toolCalls) _qwenCallJson(call),
          ],
          'textDeltas': deltas,
          'outputTokensEstimate': outputTokens,
          'chunks': chunks.length,
          'ledgerRecords': ledger.records.length,
        };
        if (expected['outcome'] == 'ok') {
          match =
              safe &&
              outcome.finishReason.wire == expected['finishReason'] &&
              outcome.text == expected['text'] &&
              _deepEquals(
                details['toolCalls'],
                expected['toolCalls'] ?? const <Object?>[],
              ) &&
              deltas.join('') == outcome.text &&
              (expectedDeltas is! List<Object?> ||
                  _deepEquals(deltas, expectedDeltas));
          if (!match) problems.add('parsed turn differs from expected');
        } else {
          actualOutcome = 'ok';
          problems.add('expected parse failure but finalized successfully');
        }
      } on AgentModelException catch (error) {
        actualOutcome = 'error';
        actualFailure = error.kind.name;
        actualCode = error.code;
        details = <String, Object?>{
          'textDeltas': deltas,
          'outputTokensEstimate': outputTokens,
          'chunks': chunks.length,
          'ledgerRecords': ledger.records.length,
          'error': '${error.kind.name}/${error.code}',
        };
        if (expected['outcome'] == 'error') {
          match =
              safe &&
              error.kind.name == expected['failure'] &&
              error.code == expected['code'] &&
              (expectedDeltas is! List<Object?> ||
                  _deepEquals(deltas, expectedDeltas));
          if (!match) {
            problems.add(
              'expected ${expected['failure']}/${expected['code']} '
              'got ${error.kind.name}/${error.code}',
            );
          }
        } else {
          problems.add(
            'expected success but failed with ${error.kind.name}/${error.code}',
          );
        }
      }
    } else {
      problems.add('unknown qwen fixture kind $kind');
    }
  } on Object catch (error) {
    actualOutcome = 'error';
    problems.add('unexpected ${error.runtimeType}');
  }

  return <String, Object?>{
    'id': id,
    'kind': kind,
    'scenario': fixture['scenario'],
    'expectedOutcome': expected['outcome'],
    'expectedFailure': ?expected['failure'],
    'expectedCode': ?expected['code'],
    'actualOutcome': actualOutcome,
    'actualFailure': ?actualFailure,
    'actualCode': ?actualCode,
    'match': match,
    'actual': ?details,
    if (problems.isNotEmpty) 'problems': problems,
  };
}

Future<Map<String, Object?>> _runQwenSuite({
  required String name,
  required String dir,
  required List<String> capabilities,
}) async {
  final manifestPath = '$dir/manifest.json';
  if (!File(manifestPath).existsSync()) {
    return <String, Object?>{
      'name': name,
      'status': 'missing',
      'fixtures': 0,
      'matched': 0,
      'samples': const <Object?>[],
    };
  }
  final manifest = _readJson(manifestPath);
  final template = (manifest['template']! as Map).cast<String, Object?>();
  final defaultTaskId = manifest['defaultTaskId']! as String;
  final allTools = _loadTools(dir);
  final samples = <Object?>[];
  var matched = 0;
  var promptCount = 0;
  var parseCount = 0;
  var errorCount = 0;
  for (final raw in (manifest['fixtures']! as List<Object?>)) {
    final fixture = (raw! as Map).cast<String, Object?>();
    if (fixture['kind'] == 'prompt') {
      promptCount += 1;
    } else {
      parseCount += 1;
    }
    if ((fixture['expected']! as Map)['outcome'] == 'error') errorCount += 1;
    final result = await _runQwenFixture(fixture, dir, allTools, defaultTaskId);
    if (result['match'] == true) matched += 1;
    samples.add(result);
  }
  final digest = template['officialTokenizerConfigChatTemplateSha256'];
  final digestMatches = digest == qwen25OfficialChatTemplateSha256;
  return <String, Object?>{
    'name': name,
    'status': matched == samples.length && digestMatches ? 'pass' : 'fail',
    'manifest': '$dir/manifest.json'.replaceFirst('../../', ''),
    'fixtures': samples.length,
    'matched': matched,
    'kinds': <String, Object?>{
      'prompt': promptCount,
      'parse': parseCount,
      'expectedError': errorCount,
    },
    'template': <String, Object?>{
      'id': template['id'],
      'model': template['model'],
      'upstreamModel': template['upstreamModel'],
      'upstreamRevision': template['upstreamRevision'],
      'officialTokenizerConfigChatTemplateSha256': digest,
      'dartDigestConstant': qwen25OfficialChatTemplateSha256,
      'digestMatches': digestMatches,
      'defaultSystemPrompt': template['defaultSystemPrompt'],
      'jsonPolicy': template['jsonPolicy'],
      'neutralisation': template['neutralisation'],
      'referenceRenderer': template['referenceRenderer'],
    },
    'capabilities': capabilities,
    'samples': samples,
  };
}

Future<void> main() async {
  final core = _runSuite(
    name: 'openai-compatible-protocol',
    dir: _coreFixtureDir,
    capabilities: const <String>[
      'openai-chat-completions request/response/SSE semantics',
      'tool schema validation, call IDs, truncation and termination',
      'role=tool result back-fill paired by tool_call_id',
    ],
  );
  final qwen = await _runQwenSuite(
    name: 'qwen25-hermes-local-template',
    dir: _qwenFixtureDir,
    capabilities: const <String>[
      'Qwen2.5-0.5B-Instruct Hermes-style <tools>/<tool_call>/<tool_response> template',
      'local template parse, generated call IDs and result back-fill order',
      'streaming filter: safe text deltas only, tags split across chunks, stop markers',
      'truncation/length/termination and explicit malformed-call failures',
      'role-boundary neutralisation for persona/user/tool/schema text',
    ],
  );
  final suites = <Map<String, Object?>>[
    core,
    if (qwen['status'] != 'missing') qwen,
  ];
  int total(String key) =>
      suites.fold(0, (sum, s) => sum + ((s[key] as int?) ?? 0));
  final totalFixtures = total('fixtures');
  final totalMatched = total('matched');
  final matrix = <String, Object?>{
    'schemaVersion': 1,
    'unit': 'R3/G3c',
    'kind': 'protocol-matrix',
    'generatedAt': DateTime.now().toUtc().toIso8601String(),
    'generatedBy': 'apps/client_flutter/tool/g3c_evidence.dart',
    'environment': <String, Object?>{
      'os': Platform.operatingSystem,
      'osVersion': Platform.operatingSystemVersion,
      'dart': Platform.version.split(' ').first,
      'source': 'deterministic protocol fixtures executed on this host',
      'note':
          'Protocol codec/local-template harness results only; they are not '
          'ARM64 llama inference or real-device evidence (see README).',
    },
    'summary': <String, Object?>{
      'suites': suites.length,
      'fixtures': totalFixtures,
      'matched': totalMatched,
      'mismatched': totalFixtures - totalMatched,
    },
    'suites': suites,
    'routerEvidence': <String, Object?>{
      'note':
          'Router/switch/auth/revocation/BYOK HTTP and local tool-loop '
          'results are produced by the Flutter tests referenced in '
          'acceptance-matrix.md; this file covers protocol samples.',
      'tests': <String>[
        'apps/client_flutter/test/official_model_router_test.dart',
        'apps/client_flutter/test/official_model_scope_test.dart',
        'apps/client_flutter/test/official_model_byok_http_test.dart',
        'apps/client_flutter/test/agent_model_online_test.dart',
        'apps/client_flutter/test/android_private_model_agent_test.dart',
        'apps/client_flutter/test/android_private_model_stream_test.dart',
        'apps/client_flutter/test/android_private_model_local_test.dart',
        'apps/client_flutter/test/official_local_template_test.dart',
        'apps/client_flutter/test/official_local_budget_test.dart',
        'apps/client_flutter/test/official_local_backend_test.dart',
        'apps/client_flutter/test/official_local_tool_loop_test.dart',
        'apps/client_flutter/test/android_local_model_engine_test.dart',
        'apps/client_flutter/test/android_local_model_controller_test.dart',
      ],
      'qwenFixtureHarness': <String>[
        'apps/client_flutter/test/fixtures/agent_model/qwen25/README.md',
        'apps/client_flutter/test/official_local_template_test.dart',
      ],
    },
  };
  final outFile = File('$_evidenceDir/protocol-matrix.json');
  outFile.parent.createSync(recursive: true);
  outFile.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(matrix)}\n',
  );
  stdout.writeln('protocol-matrix: ${matrix['summary']} -> ${outFile.path}');
  if (totalMatched != totalFixtures) exitCode = 1;
}
