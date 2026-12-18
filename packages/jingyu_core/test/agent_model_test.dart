import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/agent_model.dart';
import 'package:test/test.dart';

const Map<String, Object?> _readFileSchema = <String, Object?>{
  'type': 'object',
  'properties': <String, Object?>{
    'fileId': <String, Object?>{'type': 'string'},
    'maxBytes': <String, Object?>{'type': 'integer'},
  },
  'required': <Object?>['fileId'],
  'additionalProperties': false,
};

const Map<String, Object?> _listFilesSchema = <String, Object?>{
  'type': 'object',
  'properties': <String, Object?>{
    'directory': <String, Object?>{'type': 'string'},
    'recursive': <String, Object?>{'type': 'boolean'},
    'tags': <String, Object?>{
      'type': 'array',
      'items': <String, Object?>{'type': 'string'},
    },
  },
  'required': <Object?>['directory'],
  'additionalProperties': false,
};

const Map<String, Object?> _searchNotesSchema = <String, Object?>{
  'type': 'object',
  'properties': <String, Object?>{
    'query': <String, Object?>{'type': 'string'},
    'limit': <String, Object?>{'type': 'integer'},
    'filters': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'kind': <String, Object?>{'type': 'string'},
        'pinned': <String, Object?>{'type': 'boolean'},
      },
      'additionalProperties': false,
    },
  },
  'required': <Object?>['query'],
  'additionalProperties': false,
};

AgentModelCapabilities _qwenCaps({
  bool text = true,
  bool streaming = true,
  bool toolCalls = true,
  int contextTokens = 2048,
  int maxOutputTokens = 512,
}) => AgentModelCapabilities(
  text: text,
  streaming: streaming,
  toolCalls: toolCalls,
  contextTokens: contextTokens,
  maxOutputTokens: maxOutputTokens,
  template: AgentModelCapabilities.qwenToolTemplate,
);

AgentModelCapabilities _openAiCaps({
  bool toolCalls = true,
  int contextTokens = 128000,
  int maxOutputTokens = 4096,
}) => AgentModelCapabilities(
  text: true,
  streaming: true,
  toolCalls: toolCalls,
  contextTokens: contextTokens,
  maxOutputTokens: maxOutputTokens,
  template: AgentModelCapabilities.openAiTemplate,
);

AgentModelRoute _localRoute({
  String modelId = 'qwen2.5-0.5b-q4km',
  int modelRevision = 1,
  AgentModelCapabilities? capabilities,
}) => AgentModelRoute.local(
  modelId: modelId,
  modelRevision: modelRevision,
  capabilities: capabilities ?? _qwenCaps(),
);

AgentModelRoute _byokRoute({
  String providerId = 'openai',
  String modelId = 'gpt-4o-mini',
  int modelRevision = 1,
  String credentialRef = 'provider-config:openai-main',
  AgentModelCapabilities? capabilities,
}) => AgentModelRoute.byok(
  providerId: providerId,
  modelId: modelId,
  modelRevision: modelRevision,
  capabilities: capabilities ?? _openAiCaps(),
  credentialRef: credentialRef,
);

AgentModelTool _tool(
  String name, {
  String? description,
  Map<String, Object?> inputSchema = const <String, Object?>{},
}) => AgentModelTool(
  name: name,
  description: description,
  inputSchema: inputSchema,
);

AgentToolCall _call({
  String id = 'call_1',
  String name = 'read_file',
  String argumentsJson = '{"fileId":"fixture-note-01"}',
  int? index,
}) => AgentToolCall(
  id: id,
  name: name,
  argumentsJson: argumentsJson,
  index: index,
);

Map<String, Object?> _nestedSchema(int depth) {
  Map<String, Object?> node = <String, Object?>{'type': 'string'};
  for (var i = 0; i < depth; i++) {
    node = <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{'child': node},
    };
  }
  return node;
}

Map<String, Object?> _nestedValue(int depth, Object? leaf) {
  Object? node = leaf;
  for (var i = 0; i < depth; i++) {
    node = <String, Object?>{'child': node};
  }
  return node as Map<String, Object?>;
}

Matcher _formatError(String field) => throwsA(
  isA<FormatException>().having(
    (error) => error.message,
    'message',
    'invalid_field: $field',
  ),
);

void main() {
  group('AgentModelCapabilities', () {
    test('accepts supported templates with consistent limits', () {
      final qwen = _qwenCaps();
      expect(qwen.template, 'qwen25-hermes');
      expect(qwen.text, isTrue);
      expect(qwen.toolCalls, isTrue);
      final openai = _openAiCaps(toolCalls: false);
      expect(openai.template, 'openai-chat');
      expect(AgentModelCapabilities.supportedTemplates, {
        'openai-chat',
        'qwen25-hermes',
      });
    });

    test('rejects invalid capabilities', () {
      expect(() => _qwenCaps(text: false), _formatError('capabilities.text'));
      expect(
        () => _qwenCaps(contextTokens: 255),
        _formatError('capabilities.contextTokens'),
      );
      expect(
        () => _qwenCaps(contextTokens: 262145),
        _formatError('capabilities.contextTokens'),
      );
      expect(
        () => _qwenCaps(maxOutputTokens: 0),
        _formatError('capabilities.maxOutputTokens'),
      );
      expect(
        () => _qwenCaps(maxOutputTokens: 2049),
        _formatError('capabilities.maxOutputTokens'),
      );
      expect(
        () => AgentModelCapabilities(
          text: true,
          streaming: true,
          toolCalls: true,
          contextTokens: 2048,
          maxOutputTokens: 512,
          template: 'chatml',
        ),
        _formatError('capabilities.template'),
      );
    });

    test('accepts boundary limits and openai text-only routes', () {
      expect(
        _qwenCaps(contextTokens: 256, maxOutputTokens: 1).contextTokens,
        256,
      );
      expect(
        _qwenCaps(contextTokens: 262144, maxOutputTokens: 262144).contextTokens,
        262144,
      );
      expect(_openAiCaps(toolCalls: false).toolCalls, isFalse);
    });

    test('round-trips JSON, equality and copyWith', () {
      final caps = _qwenCaps(contextTokens: 8192, maxOutputTokens: 1024);
      final json = caps.toJson();
      expect(json, <String, Object?>{
        'text': true,
        'streaming': true,
        'toolCalls': true,
        'contextTokens': 8192,
        'maxOutputTokens': 1024,
        'template': 'qwen25-hermes',
      });
      expect(AgentModelCapabilities.fromJson(json), caps);
      expect(AgentModelCapabilities.fromJson(json).hashCode, caps.hashCode);
      final changed = caps.copyWith(
        streaming: false,
        contextTokens: 4096,
        maxOutputTokens: 256,
      );
      expect(changed.streaming, isFalse);
      expect(changed.contextTokens, 4096);
      expect(changed.maxOutputTokens, 256);
      expect(changed.text, isTrue);
      expect(changed.toolCalls, isTrue);
      expect(changed.template, 'qwen25-hermes');
      expect(caps.streaming, isTrue);
    });

    test('fromJson rejects malformed shapes', () {
      final good = _openAiCaps().toJson();
      final cases = <String, Object?>{
        'not a map': 'caps',
        'missing field': <String, Object?>{...good}..remove('template'),
        'extra field': <String, Object?>{...good, 'extra': true},
        'wrong template type': <String, Object?>{...good, 'template': 7},
        'wrong bool type': <String, Object?>{...good, 'text': 'yes'},
        'wrong int type': <String, Object?>{...good, 'contextTokens': '128000'},
        'negative int': <String, Object?>{...good, 'maxOutputTokens': -1},
        'unknown template': <String, Object?>{...good, 'template': 'chatml'},
      };
      cases.forEach((name, raw) {
        expect(
          () => AgentModelCapabilities.fromJson(raw),
          throwsFormatException,
          reason: name,
        );
      });
    });
  });

  group('AgentModelRoute', () {
    test('local route pins provider local and null credentialRef', () {
      final route = _localRoute();
      expect(route.backend, AgentModelBackend.local);
      expect(route.providerId, 'local');
      expect(route.modelId, 'qwen2.5-0.5b-q4km');
      expect(route.modelRevision, 1);
      expect(route.credentialRef, isNull);
      expect(route.isLocal, isTrue);
      expect(route.toJson().containsKey('credentialRef'), isFalse);
      expect(AgentModelRoute.fromJson(route.toJson()), route);
      expect(AgentModelRoute.fromJson(route.toJson()).hashCode, route.hashCode);
      expect(
        route.toString(),
        'AgentModelRoute(local: local/qwen2.5-0.5b-q4km@1)',
      );
    });

    test('local route rejects a foreign providerId or any credentialRef', () {
      expect(
        () => AgentModelRoute(
          backend: AgentModelBackend.local,
          providerId: 'openai',
          modelId: 'qwen2.5-0.5b-q4km',
          modelRevision: 1,
          capabilities: _qwenCaps(),
        ),
        _formatError('route.providerId'),
      );
      expect(
        () => AgentModelRoute(
          backend: AgentModelBackend.local,
          providerId: 'local',
          modelId: 'qwen2.5-0.5b-q4km',
          modelRevision: 1,
          capabilities: _qwenCaps(),
          credentialRef: 'provider-config:openai-main',
        ),
        _formatError('route.credentialRef'),
      );
    });

    test('byok route accepts controlled credential references only', () {
      for (final credentialRef in <String>[
        'ref:openai-main',
        'credential:openai-main',
        'provider-config:openai-main',
        'provider-config:acct/providers/openai@v2',
        'ref:a.b_c-d:e+f@1',
      ]) {
        final route = _byokRoute(credentialRef: credentialRef);
        expect(route.backend, AgentModelBackend.byok);
        expect(route.isLocal, isFalse);
        expect(route.credentialRef, credentialRef);
        expect(route.toJson()['credentialRef'], credentialRef);
        expect(AgentModelRoute.fromJson(route.toJson()), route);
      }
    });

    test('byok route rejects missing or plaintext-looking credentials', () {
      for (final credentialRef in <String>[
        'sk-live-abc123',
        'sk-proj-secret',
        'Bearer abc.def.ghi',
        'providerconfig:openai-main',
        'key:openai-main',
        'provider-config:',
        'provider-config:a b',
        'provider-config:${'a' * 201}',
        'provider-config:openai\nmain',
        'https://api.openai.com/v1',
      ]) {
        expect(
          () => _byokRoute(credentialRef: credentialRef),
          _formatError('route.credentialRef'),
          reason: credentialRef,
        );
      }
      expect(
        () => AgentModelRoute(
          backend: AgentModelBackend.byok,
          providerId: 'openai',
          modelId: 'gpt-4o-mini',
          modelRevision: 1,
          capabilities: _openAiCaps(),
        ),
        _formatError('route.credentialRef'),
      );
    });

    test('byok toString never exposes the credential reference', () {
      final route = _byokRoute();
      expect(route.toString(), 'AgentModelRoute(byok: openai/gpt-4o-mini@1)');
      expect(route.toString(), isNot(contains('provider-config')));
      expect(route.toJson().toString(), isNot(contains('sk-')));
    });

    test('validates providerId, modelId and modelRevision', () {
      final goodCaps = _openAiCaps();
      expect(
        () => AgentModelRoute.byok(
          providerId: '',
          modelId: 'gpt-4o-mini',
          modelRevision: 1,
          capabilities: goodCaps,
          credentialRef: 'provider-config:openai-main',
        ),
        _formatError('route.providerId'),
      );
      expect(
        () => AgentModelRoute.byok(
          providerId: 'bad/provider',
          modelId: 'gpt-4o-mini',
          modelRevision: 1,
          capabilities: goodCaps,
          credentialRef: 'provider-config:openai-main',
        ),
        _formatError('route.providerId'),
      );
      expect(
        () => AgentModelRoute.byok(
          providerId: 'p' * 129,
          modelId: 'gpt-4o-mini',
          modelRevision: 1,
          capabilities: goodCaps,
          credentialRef: 'provider-config:openai-main',
        ),
        _formatError('route.providerId'),
      );
      for (final modelId in <String>['', 'bad model', '模型', 'a' * 257, 'a b']) {
        expect(
          () => _localRoute(modelId: modelId),
          _formatError('route.modelId'),
          reason: 'modelId "$modelId"',
        );
      }
      expect(
        _localRoute(
          modelId: 'provider/model:v1@q4+plus_under.dot-dash',
        ).modelId,
        'provider/model:v1@q4+plus_under.dot-dash',
      );
      expect(_localRoute(modelId: 'm' * 256).modelId.length, 256);
      expect(
        () => _localRoute(modelRevision: 0),
        _formatError('route.modelRevision'),
      );
      expect(
        () => _localRoute(modelRevision: -3),
        _formatError('route.modelRevision'),
      );
      expect(_localRoute(modelRevision: 2).modelRevision, 2);
    });

    test('round-trips JSON and copyWith keeps the pair stable', () {
      final route = _byokRoute(
        modelRevision: 4,
        credentialRef: 'ref:openai-main',
      );
      final json = route.toJson();
      expect(json['backend'], 'byok');
      expect(json['providerId'], 'openai');
      expect(json['modelId'], 'gpt-4o-mini');
      expect(json['modelRevision'], 4);
      expect(json['credentialRef'], 'ref:openai-main');
      final copy = route.copyWith(modelRevision: 5);
      expect(copy.modelRevision, 5);
      expect(copy.providerId, 'openai');
      expect(copy.modelId, 'gpt-4o-mini');
      expect(copy.credentialRef, 'ref:openai-main');
      expect(copy.capabilities, route.capabilities);
      expect(route.modelRevision, 4);
      final changedCaps = route.copyWith(
        capabilities: _openAiCaps(maxOutputTokens: 1024),
      );
      expect(changedCaps.capabilities.maxOutputTokens, 1024);
      expect(route.capabilities.maxOutputTokens, 4096);
    });

    test('fromJson rejects malformed routes', () {
      final good = _byokRoute().toJson();
      final cases = <String, Object?>{
        'not a map': <Object?>[],
        'extra key': <String, Object?>{...good, 'extra': 1},
        'missing field': <String, Object?>{...good}..remove('modelId'),
        'bad backend': <String, Object?>{...good, 'backend': 'cloud'},
        'byok without credentialRef': <String, Object?>{...good}
          ..remove('credentialRef'),
        'local with credentialRef': <String, Object?>{
          ..._localRoute().toJson(),
          'credentialRef': 'provider-config:openai-main',
        },
        'wrong revision type': <String, Object?>{...good, 'modelRevision': '4'},
      };
      cases.forEach((name, raw) {
        expect(
          () => AgentModelRoute.fromJson(raw),
          throwsFormatException,
          reason: name,
        );
      });
      expect(AgentModelBackend.parse('local'), AgentModelBackend.local);
      expect(AgentModelBackend.parse('byok'), AgentModelBackend.byok);
      expect(() => AgentModelBackend.parse('cloud'), throwsFormatException);
    });
  });

  group('model scope pairing and authorization', () {
    const scope = AgentModelScope(
      providers: <String>['openai', 'local'],
      models: <String>['gpt-4o-mini', 'qwen2.5-0.5b-q4km'],
    );

    test('pairs providers[i] with models[i] only', () {
      expect(agentModelScopePairs(scope), <AgentModelPair>[
        (providerId: 'openai', modelId: 'gpt-4o-mini'),
        (providerId: 'local', modelId: 'qwen2.5-0.5b-q4km'),
      ]);
      expect(agentModelScopeHasExplicitAuthorization(scope), isTrue);
      expect(agentModelScopeAuthorizes(scope, _byokRoute()), isTrue);
      expect(agentModelScopeAuthorizes(scope, _localRoute()), isTrue);
    });

    test('never multiplies two independent lists into a cross-product', () {
      // The cross pairs are NOT authorized, even though both list entries
      // appear in the scope individually.
      expect(
        agentModelScopeAuthorizes(
          scope,
          _byokRoute(modelId: 'qwen2.5-0.5b-q4km'),
        ),
        isFalse,
      );
      expect(
        agentModelScopeAuthorizes(
          scope,
          AgentModelRoute.local(
            modelId: 'gpt-4o-mini',
            modelRevision: 1,
            capabilities: _qwenCaps(),
          ),
        ),
        isFalse,
      );
      // Same model id under a different provider is not authorized either.
      expect(
        agentModelScopeAuthorizes(scope, _byokRoute(providerId: 'other')),
        isFalse,
      );
      expect(
        agentModelScopeAuthorizes(
          scope,
          _byokRoute(providerId: 'local', credentialRef: 'ref:x'),
        ),
        isFalse,
      );
    });

    test('mismatched list lengths fail closed', () {
      const mismatched = AgentModelScope(
        providers: <String>['openai', 'local'],
        models: <String>['gpt-4o-mini'],
      );
      expect(agentModelScopePairs(mismatched), isEmpty);
      expect(agentModelScopeHasExplicitAuthorization(mismatched), isFalse);
      expect(agentModelScopeAuthorizes(mismatched, _byokRoute()), isFalse);
      expect(agentModelScopeAuthorizes(mismatched, _localRoute()), isFalse);
      // Fail-closed behaves like the pending-selection state.
      const empty = AgentModelScope();
      expect(agentModelScopePairs(empty), isEmpty);
      expect(agentModelScopeHasExplicitAuthorization(empty), isFalse);
      expect(agentModelScopeAuthorizes(empty, _byokRoute()), isFalse);
      expect(agentModelScopeAuthorizes(empty, _localRoute()), isFalse);
      expect(
        agentModelAuthorizationDigest(mismatched),
        agentModelAuthorizationDigest(empty),
      );
      // More models than providers fails closed too.
      const reversed = AgentModelScope(
        providers: <String>['openai'],
        models: <String>['gpt-4o-mini', 'qwen2.5-0.5b-q4km'],
      );
      expect(agentModelScopeHasExplicitAuthorization(reversed), isFalse);
    });

    test('authorizes only exact pairs and tolerates duplicates', () {
      const duplicated = AgentModelScope(
        providers: <String>['openai', 'openai'],
        models: <String>['gpt-4o-mini', 'gpt-4o-mini'],
      );
      expect(agentModelScopePairs(duplicated), hasLength(2));
      expect(agentModelScopeAuthorizes(duplicated, _byokRoute()), isTrue);
      expect(agentModelScopeAuthorizes(duplicated, _localRoute()), isFalse);
      // Provider prefix / model suffix must not match by prefix.
      expect(
        agentModelScopeAuthorizes(scope, _byokRoute(modelId: 'gpt-4o-mini-2')),
        isFalse,
      );
      expect(
        agentModelScopeAuthorizes(scope, _byokRoute(providerId: 'openai2')),
        isFalse,
      );
    });

    test('scope rejects non-restricted or malformed JSON', () {
      for (final raw in <Object?>[
        'scope',
        <String, Object?>{
          'providers': <String>[],
          'models': <String>[],
          'restricted': false,
        },
        <String, Object?>{'providers': <String>[], 'models': <String>[]},
        <String, Object?>{
          'providers': 'openai',
          'models': <String>[],
          'restricted': true,
        },
        <String, Object?>{
          'providers': <String>['openai'],
          'models': <String>[],
          'restricted': 'yes',
        },
        <String, Object?>{
          'providers': <Object?>[1],
          'models': <String>[],
          'restricted': true,
        },
      ]) {
        expect(
          () => AgentModelScope.fromJson(raw),
          throwsFormatException,
          reason: '$raw',
        );
      }
      final parsed = AgentModelScope.fromJson(<String, Object?>{
        'providers': <String>['openai'],
        'models': <String>['gpt-4o-mini'],
        'restricted': true,
      });
      expect(parsed.restricted, isTrue);
      expect(agentModelScopePairs(parsed), hasLength(1));
      // Mismatched lengths are representable on the wire but authorize
      // nothing (fail closed); the pairing helpers return no pairs.
      final mismatched = AgentModelScope.fromJson(<String, Object?>{
        'providers': <String>['openai', 'local'],
        'models': <String>['gpt-4o-mini'],
        'restricted': true,
      });
      expect(agentModelScopePairs(mismatched), isEmpty);
      expect(agentModelScopeHasExplicitAuthorization(mismatched), isFalse);
      expect(agentModelScopeAuthorizes(mismatched, _byokRoute()), isFalse);
    });
  });

  group('agentModelAuthorizationDigest', () {
    test('is sha256 over canonical sorted, de-duplicated pairs', () {
      const scope = AgentModelScope(
        providers: <String>['openai', 'local'],
        models: <String>['gpt-4o-mini', 'qwen2.5-0.5b-q4km'],
      );
      const canonical =
          '{"pairs":[["local","qwen2.5-0.5b-q4km"],["openai","gpt-4o-mini"]],"restricted":true}';
      final pinned = sha256.convert(utf8.encode(canonical)).toString();
      expect(agentModelAuthorizationDigest(scope), pinned);
      expect(pinned, matches(RegExp(r'^[0-9a-f]{64}$')));
      // The empty scope is the stable pending-selection digest.
      const pending = '{"pairs":[],"restricted":true}';
      expect(
        agentModelAuthorizationDigest(const AgentModelScope()),
        sha256.convert(utf8.encode(pending)).toString(),
      );
    });

    test('is independent of list order and duplicate pairs', () {
      const a = AgentModelScope(
        providers: <String>['openai', 'local'],
        models: <String>['gpt-4o-mini', 'qwen2.5-0.5b-q4km'],
      );
      const b = AgentModelScope(
        providers: <String>['local', 'openai'],
        models: <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
      );
      const c = AgentModelScope(
        providers: <String>['openai', 'local', 'openai'],
        models: <String>['gpt-4o-mini', 'qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
      );
      expect(
        agentModelAuthorizationDigest(a),
        agentModelAuthorizationDigest(b),
      );
      expect(
        agentModelAuthorizationDigest(a),
        agentModelAuthorizationDigest(c),
      );
      // Reordering pairs on both sides at once keeps the same pairing.
      const d = AgentModelScope(
        providers: <String>['local', 'local'],
        models: <String>['qwen2.5-0.5b-q4km', 'qwen2.5-0.5b-q4km'],
      );
      const e = AgentModelScope(
        providers: <String>['local'],
        models: <String>['qwen2.5-0.5b-q4km'],
      );
      expect(
        agentModelAuthorizationDigest(d),
        agentModelAuthorizationDigest(e),
      );
    });

    test('changes whenever an authorized pair changes', () {
      const base = AgentModelScope(
        providers: <String>['openai', 'local'],
        models: <String>['gpt-4o-mini', 'qwen2.5-0.5b-q4km'],
      );
      const modelChanged = AgentModelScope(
        providers: <String>['openai', 'local'],
        models: <String>['gpt-4o', 'qwen2.5-0.5b-q4km'],
      );
      const providerChanged = AgentModelScope(
        providers: <String>['azure', 'local'],
        models: <String>['gpt-4o-mini', 'qwen2.5-0.5b-q4km'],
      );
      const crossPaired = AgentModelScope(
        providers: <String>['openai', 'local'],
        models: <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
      );
      const reordered = AgentModelScope(
        providers: <String>['local', 'openai'],
        models: <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
      );
      const empty = AgentModelScope();
      final digests = <String>{
        agentModelAuthorizationDigest(base),
        agentModelAuthorizationDigest(modelChanged),
        agentModelAuthorizationDigest(providerChanged),
        agentModelAuthorizationDigest(crossPaired),
        agentModelAuthorizationDigest(empty),
      };
      expect(digests, hasLength(5));
      expect(
        agentModelAuthorizationDigest(reordered),
        agentModelAuthorizationDigest(base),
      );
    });
  });

  group('AgentModelTool and schema validation', () {
    test('builds the OpenAI function wire shape', () {
      final tool = _tool(
        'read_file',
        description: 'Read a file.',
        inputSchema: _readFileSchema,
      );
      expect(tool.toWire(), <String, Object?>{
        'type': 'function',
        'function': <String, Object?>{
          'name': 'read_file',
          'description': 'Read a file.',
          'parameters': _readFileSchema,
        },
      });
      final noDescription = _tool('read_file', inputSchema: _readFileSchema);
      expect(
        (noDescription.toWire()['function'] as Map<String, Object?>)
            .containsKey('description'),
        isFalse,
      );
      expect(noDescription, isNot(equals(tool)));
      expect(
        tool,
        equals(
          _tool(
            'read_file',
            description: 'Read a file.',
            inputSchema: _readFileSchema,
          ),
        ),
      );
      // Schema equality is structural, not identity based.
      final reordered = _tool(
        'read_file',
        description: 'Read a file.',
        inputSchema: <String, Object?>{
          'additionalProperties': false,
          'required': <Object?>['fileId'],
          'properties': <String, Object?>{
            'maxBytes': <String, Object?>{'type': 'integer'},
            'fileId': <String, Object?>{'type': 'string'},
          },
          'type': 'object',
        },
      );
      expect(reordered, equals(tool));
    });

    test('rejects invalid tool declarations', () {
      expect(() => _tool(''), throwsFormatException);
      expect(() => _tool('read file'), throwsFormatException);
      expect(() => _tool('read\$file'), throwsFormatException);
      expect(() => _tool('a' * 129), throwsFormatException);
      expect(
        () => _tool('read_file', description: 'x' * 4097),
        throwsFormatException,
      );
      expect(
        () => _tool('read_file', description: 'bad\u0000description'),
        throwsFormatException,
      );
      expect(
        () => _tool(
          'read_file',
          inputSchema: <String, Object?>{
            'type': 'object',
            'properties': <String, Object?>{
              'blob': <String, Object?>{
                'type': 'string',
                'description': 'x' * 60000,
              },
            },
          },
        ),
        throwsFormatException,
      );
      expect(() => _tool('a' * 128), returnsNormally);
      expect(_tool('Read_File-1.2').name, 'Read_File-1.2');
    });

    test('schema subset accepts supported constructs', () {
      final valid = <String, Map<String, Object?>>{
        'empty schema': const <String, Object?>{},
        'object schema': _readFileSchema,
        'array schema': _listFilesSchema,
        'nested schema': _searchNotesSchema,
        'primitive string': const <String, Object?>{'type': 'string'},
        'primitive number': const <String, Object?>{'type': 'number'},
        'primitive integer': const <String, Object?>{'type': 'integer'},
        'primitive boolean': const <String, Object?>{'type': 'boolean'},
        'primitive null': const <String, Object?>{'type': 'null'},
        'untyped with properties': const <String, Object?>{
          'properties': <String, Object?>{
            'x': <String, Object?>{'type': 'string'},
          },
        },
        'untyped with required only': const <String, Object?>{
          'required': <Object?>['x'],
        },
        'additionalProperties true': const <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{},
          'additionalProperties': true,
        },
        'annotations': const <String, Object?>{
          'type': 'string',
          'description': 'a string',
          'title': 'A String',
        },
        'array of objects': const <String, Object?>{
          'type': 'array',
          'items': <String, Object?>{
            'type': 'object',
            'properties': <String, Object?>{
              'id': <String, Object?>{'type': 'string'},
            },
            'required': <Object?>['id'],
          },
        },
        'depth 16': _nestedSchema(16),
        '128 properties': <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            for (var i = 0; i < 128; i++)
              'p$i': <String, Object?>{'type': 'string'},
          },
        },
        'property name 256': <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'p' * 256: <String, Object?>{'type': 'string'},
          },
        },
      };
      valid.forEach((name, schema) {
        expect(
          () => validateAgentModelToolSchema(schema),
          returnsNormally,
          reason: name,
        );
      });
    });

    test('schema subset rejects unknown keywords and malformed constructs', () {
      final invalid = <String, Map<String, Object?>>{
        'unknown keyword enum': const <String, Object?>{
          'type': 'string',
          'enum': <Object?>['a', 'b'],
        },
        'unknown keyword pattern': const <String, Object?>{
          'type': 'string',
          'pattern': '^a',
        },
        'unknown keyword \$ref': const <String, Object?>{'\$ref': '#/defs/x'},
        'unknown keyword minLength': const <String, Object?>{'minLength': 1},
        'unknown keyword oneOf': const <String, Object?>{'oneOf': <Object?>[]},
        'unknown keyword default': const <String, Object?>{'default': 'x'},
        'bad type value': const <String, Object?>{'type': 'date'},
        'bad type json': const <String, Object?>{'type': 42},
        'description not string': const <String, Object?>{'description': 42},
        'title too long': <String, Object?>{'title': 'x' * 4097},
        'properties not map': const <String, Object?>{
          'type': 'object',
          'properties': <Object?>[],
        },
        'properties on string type': const <String, Object?>{
          'type': 'string',
          'properties': <String, Object?>{},
        },
        'property not map': const <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{'a': 'string'},
        },
        'property name empty': const <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            '': <String, Object?>{'type': 'string'},
          },
        },
        'property name too long': <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'p' * 257: <String, Object?>{'type': 'string'},
          },
        },
        'too many properties': <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            for (var i = 0; i < 129; i++)
              'p$i': <String, Object?>{'type': 'string'},
          },
        },
        'required not list': const <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'a': <String, Object?>{'type': 'string'},
          },
          'required': 'a',
        },
        'required duplicate': const <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'a': <String, Object?>{'type': 'string'},
          },
          'required': <Object?>['a', 'a'],
        },
        'required non-string': const <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'a': <String, Object?>{'type': 'string'},
          },
          'required': <Object?>[1],
        },
        'required missing property': const <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'a': <String, Object?>{'type': 'string'},
          },
          'required': <Object?>['b'],
        },
        'required on string type': const <String, Object?>{
          'type': 'string',
          'required': <Object?>['a'],
        },
        'additionalProperties not bool': const <String, Object?>{
          'type': 'object',
          'additionalProperties': 'yes',
        },
        'additionalProperties on string type': const <String, Object?>{
          'type': 'string',
          'additionalProperties': false,
        },
        'items without array type': const <String, Object?>{
          'type': 'object',
          'items': <String, Object?>{'type': 'string'},
        },
        'items not map': const <String, Object?>{
          'type': 'array',
          'items': <Object?>[],
        },
        'nested invalid property': const <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'inner': <String, Object?>{'type': 'array', 'items': 'string'},
          },
        },
        'depth 17': _nestedSchema(17),
      };
      invalid.forEach((name, schema) {
        expect(
          () => validateAgentModelToolSchema(schema),
          throwsFormatException,
          reason: name,
        );
      });
    });

    test('tool arguments validate against the declared schema', () {
      expect(
        () => validateAgentModelToolArguments(
          _readFileSchema,
          <String, Object?>{'fileId': 'fixture-note-01'},
        ),
        returnsNormally,
      );
      expect(
        () => validateAgentModelToolArguments(
          _readFileSchema,
          <String, Object?>{'fileId': 'fixture-note-01', 'maxBytes': 4096},
        ),
        returnsNormally,
      );
      expect(
        () =>
            validateAgentModelToolArguments(_listFilesSchema, <String, Object?>{
              'directory': 'notes',
              'recursive': true,
              'tags': <Object?>['fixture', 'note'],
            }),
        returnsNormally,
      );
      expect(
        () => validateAgentModelToolArguments(
          _searchNotesSchema,
          <String, Object?>{
            'query': '鲸言',
            'limit': 5,
            'filters': <String, Object?>{'kind': 'note', 'pinned': true},
          },
        ),
        returnsNormally,
      );
    });

    test('tool arguments reject missing, unknown and wrongly typed fields', () {
      final cases = <String, (Map<String, Object?>, Map<String, Object?>)>{
        'missing required': (_readFileSchema, <String, Object?>{'maxBytes': 1}),
        'wrong string type': (_readFileSchema, <String, Object?>{'fileId': 7}),
        'wrong integer type (double)': (
          _readFileSchema,
          <String, Object?>{'fileId': 'x', 'maxBytes': 1.5},
        ),
        'integer given whole double': (
          _readFileSchema,
          <String, Object?>{'fileId': 'x', 'maxBytes': 1.0},
        ),
        'integer given string': (
          _readFileSchema,
          <String, Object?>{'fileId': 'x', 'maxBytes': '10'},
        ),
        'integer given bool': (
          _readFileSchema,
          <String, Object?>{'fileId': 'x', 'maxBytes': true},
        ),
        'unknown field rejected': (
          _readFileSchema,
          <String, Object?>{'fileId': 'x', 'path': '../escape'},
        ),
        'boolean given string': (
          _listFilesSchema,
          <String, Object?>{'directory': 'notes', 'recursive': 'true'},
        ),
        'array given string': (
          _listFilesSchema,
          <String, Object?>{'directory': 'notes', 'tags': 'a,b'},
        ),
        'array item wrong type': (
          _listFilesSchema,
          <String, Object?>{
            'directory': 'notes',
            'tags': <Object?>['ok', 2],
          },
        ),
        'nested object given string': (
          _searchNotesSchema,
          <String, Object?>{'query': 'q', 'filters': 'kind=note'},
        ),
        'nested field wrong type': (
          _searchNotesSchema,
          <String, Object?>{
            'query': 'q',
            'filters': <String, Object?>{'kind': 3},
          },
        ),
        'nested unknown field rejected': (
          _searchNotesSchema,
          <String, Object?>{
            'query': 'q',
            'filters': <String, Object?>{'kind': 'note', 'extra': true},
          },
        ),
        'missing nested required': (
          _searchNotesSchema,
          <String, Object?>{
            'filters': <String, Object?>{'kind': 'note'},
          },
        ),
        'null not allowed by string': (
          _readFileSchema,
          <String, Object?>{'fileId': null},
        ),
      };
      cases.forEach((name, testCase) {
        final (schema, args) = testCase;
        expect(
          () => validateAgentModelToolArguments(schema, args),
          throwsFormatException,
          reason: name,
        );
      });
    });

    test('untyped and empty schemas follow deterministic object rules', () {
      const untyped = <String, Object?>{
        'properties': <String, Object?>{
          'x': <String, Object?>{'type': 'string'},
        },
      };
      expect(
        () => validateAgentModelToolArguments(untyped, <String, Object?>{
          'x': 'a',
        }),
        returnsNormally,
      );
      expect(
        () =>
            validateAgentModelToolArguments(untyped, <String, Object?>{'x': 1}),
        throwsFormatException,
      );
      const empty = <String, Object?>{};
      expect(
        () => validateAgentModelToolArguments(empty, <String, Object?>{
          'anything': <Object?>[1, null, 'x'],
        }),
        returnsNormally,
      );
      const open = <String, Object?>{
        'type': 'object',
        'additionalProperties': true,
        'properties': <String, Object?>{
          'x': <String, Object?>{'type': 'string'},
        },
      };
      expect(
        () => validateAgentModelToolArguments(open, <String, Object?>{
          'x': 'a',
          'extra': true,
        }),
        returnsNormally,
      );
      const requiredOnly = <String, Object?>{
        'type': 'object',
        'required': <Object?>['x'],
      };
      expect(
        () => validateAgentModelToolArguments(requiredOnly, <String, Object?>{
          'x': 1,
        }),
        returnsNormally,
      );
      expect(
        () =>
            validateAgentModelToolArguments(requiredOnly, <String, Object?>{}),
        throwsFormatException,
      );
    });

    test('number, null and array item types are enforced', () {
      const schema = <String, Object?>{
        'type': 'object',
        'properties': <String, Object?>{
          'n': <String, Object?>{'type': 'number'},
          'z': <String, Object?>{'type': 'null'},
          'list': <String, Object?>{
            'type': 'array',
            'items': <String, Object?>{
              'type': 'object',
              'properties': <String, Object?>{
                'id': <String, Object?>{'type': 'string'},
              },
              'required': <Object?>['id'],
            },
          },
        },
        'required': <Object?>['n', 'z', 'list'],
      };
      expect(
        () => validateAgentModelToolArguments(schema, <String, Object?>{
          'n': 1.5,
          'z': null,
          'list': <Object?>[
            <String, Object?>{'id': 'a'},
          ],
        }),
        returnsNormally,
      );
      expect(
        () => validateAgentModelToolArguments(schema, <String, Object?>{
          'n': 2,
          'z': null,
          'list': <Object?>[],
        }),
        returnsNormally,
      );
      expect(
        () => validateAgentModelToolArguments(schema, <String, Object?>{
          'n': double.nan,
          'z': null,
          'list': <Object?>[],
        }),
        throwsFormatException,
      );
      expect(
        () => validateAgentModelToolArguments(schema, <String, Object?>{
          'n': double.infinity,
          'z': null,
          'list': <Object?>[],
        }),
        throwsFormatException,
      );
      expect(
        () => validateAgentModelToolArguments(schema, <String, Object?>{
          'n': '1',
          'z': null,
          'list': <Object?>[],
        }),
        throwsFormatException,
      );
      expect(
        () => validateAgentModelToolArguments(schema, <String, Object?>{
          'n': 1,
          'z': 'not-null',
          'list': <Object?>[],
        }),
        throwsFormatException,
      );
      expect(
        () => validateAgentModelToolArguments(schema, <String, Object?>{
          'n': 1,
          'z': null,
          'list': <Object?>[
            <String, Object?>{'id': 5},
          ],
        }),
        throwsFormatException,
      );
    });

    test('value validation rejects excessive nesting depth', () {
      // validateAgentModelToolArguments trusts its schema argument; the depth
      // guard also protects direct callers that skipped schema validation.
      expect(
        () => validateAgentModelToolArguments(
          _nestedSchema(16),
          _nestedValue(16, 'x'),
        ),
        returnsNormally,
      );
      expect(
        () => validateAgentModelToolArguments(
          _nestedSchema(20),
          _nestedValue(20, 'x'),
        ),
        throwsFormatException,
      );
    });
  });

  group('AgentToolCall', () {
    test('validates and serializes a complete call', () {
      final call = _call();
      expect(call.id, 'call_1');
      expect(call.name, 'read_file');
      expect(call.arguments(), <String, Object?>{'fileId': 'fixture-note-01'});
      expect(call.toWire(), <String, Object?>{
        'id': 'call_1',
        'type': 'function',
        'function': <String, Object?>{
          'name': 'read_file',
          'arguments': '{"fileId":"fixture-note-01"}',
        },
      });
      expect(call.toJson(), <String, Object?>{
        'id': 'call_1',
        'name': 'read_file',
        'argumentsJson': '{"fileId":"fixture-note-01"}',
      });
      expect(AgentToolCall.fromJson(call.toJson()), call);
      final indexed = _call(index: 3);
      expect(indexed.toJson()['index'], 3);
      expect(AgentToolCall.fromJson(indexed.toJson()), indexed);
      expect(
        AgentToolCall.fromJson(indexed.toJson()).hashCode,
        indexed.hashCode,
      );
      expect(indexed, isNot(equals(call)));
      expect(_call(index: 0).index, 0);
      expect(_call(index: 15).index, 15);
    });

    test('rejects malformed ids, names, arguments and indexes', () {
      expect(() => _call(id: ''), _formatError('toolCall.id'));
      expect(() => _call(id: 'c' * 257), _formatError('toolCall.id'));
      expect(() => _call(id: 'call\u00001'), _formatError('toolCall.id'));
      expect(() => _call(id: 'call\u007f1'), _formatError('toolCall.id'));
      expect(() => _call(name: ''), _formatError('toolCall.name'));
      expect(() => _call(name: 'read file'), _formatError('toolCall.name'));
      expect(() => _call(name: 'a' * 129), _formatError('toolCall.name'));
      for (final args in <String>[
        '',
        'not json',
        '{"fileId":',
        '[]',
        '"string"',
        '42',
        'null',
      ]) {
        expect(
          () => _call(argumentsJson: args),
          _formatError('toolCall.arguments'),
          reason: 'arguments "$args"',
        );
      }
      final huge = '{"fileId":"${'a' * (64 * 1024)}"}';
      expect(
        () => _call(argumentsJson: huge),
        _formatError('toolCall.arguments'),
      );
      expect(() => _call(index: -1), _formatError('toolCall.index'));
      expect(() => _call(index: 16), _formatError('toolCall.index'));
      expect(
        _call(
          argumentsJson: '{"fileId":"x","nested":{"a":[1,2,null]}}',
        ).arguments(),
        <String, Object?>{
          'fileId': 'x',
          'nested': <String, Object?>{
            'a': <Object?>[1, 2, null],
          },
        },
      );
      expect(_call(id: 'c' * 256).id.length, 256);
    });

    test('fromJson rejects malformed shapes', () {
      final good = _call().toJson();
      final cases = <String, Object?>{
        'not a map': 'call',
        'unknown key': <String, Object?>{...good, 'extra': 1},
        'missing name': <String, Object?>{...good}..remove('name'),
        'missing arguments': <String, Object?>{...good}
          ..remove('argumentsJson'),
        'id not string': <String, Object?>{...good, 'id': 1},
        'arguments not string': <String, Object?>{...good, 'argumentsJson': 1},
        'index not int': <String, Object?>{...good, 'index': '0'},
        'index out of range': <String, Object?>{...good, 'index': 16},
      };
      cases.forEach((name, raw) {
        expect(
          () => AgentToolCall.fromJson(raw),
          throwsFormatException,
          reason: name,
        );
      });
    });
  });

  group('AgentModelMessage', () {
    test('serializes each role in the OpenAI wire shape', () {
      expect(AgentModelMessage.system('sys').toJson(), <String, Object?>{
        'role': 'system',
        'content': 'sys',
      });
      expect(AgentModelMessage.user('hi').toJson(), <String, Object?>{
        'role': 'user',
        'content': 'hi',
      });
      expect(AgentModelMessage.assistant('answer').toJson(), <String, Object?>{
        'role': 'assistant',
        'content': 'answer',
      });
      final withCalls = AgentModelMessage.assistant(
        '',
        toolCalls: <AgentToolCall>[
          _call(),
          _call(id: 'call_2'),
        ],
      );
      expect(withCalls.toJson(), <String, Object?>{
        'role': 'assistant',
        'content': '',
        'tool_calls': <Object?>[
          {
            'id': 'call_1',
            'type': 'function',
            'function': <String, Object?>{
              'name': 'read_file',
              'arguments': '{"fileId":"fixture-note-01"}',
            },
          },
          {
            'id': 'call_2',
            'type': 'function',
            'function': <String, Object?>{
              'name': 'read_file',
              'arguments': '{"fileId":"fixture-note-01"}',
            },
          },
        ],
      });
      final toolResult = AgentModelMessage.tool(
        toolCallId: 'call_1',
        content: '{"fileId":"fixture-note-01"}',
        name: 'read_file',
      );
      expect(toolResult.toJson(), <String, Object?>{
        'role': 'tool',
        'content': '{"fileId":"fixture-note-01"}',
        'tool_call_id': 'call_1',
        'name': 'read_file',
      });
      expect(toolResult.isTool, isTrue);
      expect(
        AgentModelMessage.tool(toolCallId: 'call_1', content: 'x').toJson(),
        <String, Object?>{
          'role': 'tool',
          'content': 'x',
          'tool_call_id': 'call_1',
        },
      );
      expect(
        AgentModelMessage.user('hi'),
        equals(AgentModelMessage.user('hi')),
      );
      expect(
        AgentModelMessage.user('hi').hashCode,
        AgentModelMessage.user('hi').hashCode,
      );
      expect(
        AgentModelMessage.user('hi'),
        isNot(equals(AgentModelMessage.user('bye'))),
      );
    });

    test(
      'rejects role-inappropriate combinations and oversized tool content',
      () {
        expect(
          () => AgentModelMessage.assistant('  '),
          _formatError('message.content'),
        );
        expect(
          () => AgentModelMessage.assistant(''),
          _formatError('message.content'),
        );
        // An assistant tool-call turn may carry empty content.
        expect(
          AgentModelMessage.assistant(
            '',
            toolCalls: <AgentToolCall>[_call()],
          ).content,
          '',
        );
        expect(
          () => AgentModelMessage.assistant(
            '',
            toolCalls: <AgentToolCall>[_call(), _call()],
          ),
          _formatError('message.toolCalls'),
        );
        expect(
          () => AgentModelMessage.assistant(
            'x',
            toolCalls: <AgentToolCall>[
              for (var i = 0; i < 17; i++) _call(id: 'call_$i'),
            ],
          ),
          _formatError('message.toolCalls'),
        );
        expect(
          () => AgentModelMessage.tool(toolCallId: '', content: 'x'),
          _formatError('message.toolCallId'),
        );
        expect(
          () => AgentModelMessage.tool(
            toolCallId: 'call_1',
            content: 'x',
            name: 'bad name',
          ),
          _formatError('message.name'),
        );
        expect(
          () => AgentModelMessage.user('bad\u0000content'),
          _formatError('message.content'),
        );
        expect(
          () => AgentModelMessage.tool(
            toolCallId: 'call_1',
            content: 'a' * (64 * 1024 + 1),
          ),
          _formatError('message.content'),
        );
        // A user message is not bounded at the message layer; the request total
        // is what gets limited.
        expect(
          AgentModelMessage.user('a' * (64 * 1024 + 1)).content.length,
          64 * 1024 + 1,
        );
      },
    );

    test('defensively copies toolCalls', () {
      final calls = <AgentToolCall>[_call()];
      final message = AgentModelMessage.assistant('', toolCalls: calls);
      calls.clear();
      expect(message.toolCalls, hasLength(1));
      expect(
        () => message.toolCalls.add(_call(id: 'call_2')),
        throwsUnsupportedError,
      );
    });
  });

  group('AgentModelRequest', () {
    test('has documented defaults, defensive copies and copyWith', () {
      final messages = <AgentModelMessage>[AgentModelMessage.user('hi')];
      final tools = <AgentModelTool>[
        _tool('read_file', inputSchema: _readFileSchema),
      ];
      final request = AgentModelRequest(
        model: 'gpt-4o-mini',
        messages: messages,
        tools: tools,
      );
      expect(request.toolChoice, 'auto');
      expect(request.maxOutputTokens, 512);
      expect(request.stream, isFalse);
      expect(request.temperature, 0);
      expect(request.model, 'gpt-4o-mini');
      messages.clear();
      tools.clear();
      expect(request.messages, hasLength(1));
      expect(request.tools, hasLength(1));
      expect(
        () => request.messages.add(AgentModelMessage.user('late')),
        throwsUnsupportedError,
      );
      expect(
        () => request.tools.add(_tool('list_files')),
        throwsUnsupportedError,
      );
      final copy = request.copyWith(
        model: 'gpt-4o',
        toolChoice: 'required',
        maxOutputTokens: 128,
        stream: true,
        temperature: 0.7,
      );
      expect(copy.model, 'gpt-4o');
      expect(copy.toolChoice, 'required');
      expect(copy.maxOutputTokens, 128);
      expect(copy.stream, isTrue);
      expect(copy.temperature, 0.7);
      expect(copy.messages, request.messages);
      expect(copy.tools, request.tools);
      // The original request is untouched.
      expect(request.model, 'gpt-4o-mini');
      expect(request.toolChoice, 'auto');
      expect(request.maxOutputTokens, 512);
      expect(request.stream, isFalse);
      expect(request.temperature, 0);
    });

    test('validates model, message count, tool count and tool uniqueness', () {
      final user = <AgentModelMessage>[AgentModelMessage.user('hi')];
      for (final model in <String>['', 'bad model', '模型', 'a' * 257]) {
        expect(
          () => AgentModelRequest(model: model, messages: user),
          _formatError('request.model'),
          reason: 'model "$model"',
        );
      }
      expect(
        () => AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: const <AgentModelMessage>[],
        ),
        _formatError('request.messages'),
      );
      expect(
        () => AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: <AgentModelMessage>[
            for (var i = 0; i < 129; i++) AgentModelMessage.user('m$i'),
          ],
        ),
        _formatError('request.messages'),
      );
      expect(
        AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: <AgentModelMessage>[
            for (var i = 0; i < 128; i++) AgentModelMessage.user('m'),
          ],
        ).messages,
        hasLength(128),
      );
      expect(
        () => AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: user,
          tools: <AgentModelTool>[
            for (var i = 0; i < 33; i++) _tool('tool_$i'),
          ],
        ),
        _formatError('request.tools'),
      );
      expect(
        AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: user,
          tools: <AgentModelTool>[
            for (var i = 0; i < 32; i++) _tool('tool_$i'),
          ],
        ).tools,
        hasLength(32),
      );
      // OpenAI function names are effectively case-insensitive; duplicates are
      // rejected regardless of case.
      expect(
        () => AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: user,
          tools: <AgentModelTool>[_tool('read_file'), _tool('Read_File')],
        ),
        _formatError('request.tools'),
      );
      expect(
        () => AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: user,
          tools: <AgentModelTool>[_tool('read_file'), _tool('read_file')],
        ),
        _formatError('request.tools'),
      );
    });

    test('validates toolChoice, maxOutputTokens and temperature', () {
      final user = <AgentModelMessage>[AgentModelMessage.user('hi')];
      for (final toolChoice in <String>['', 'any', 'AUTO', 'required ']) {
        expect(
          () => AgentModelRequest(
            model: 'gpt-4o-mini',
            messages: user,
            toolChoice: toolChoice,
          ),
          _formatError('request.toolChoice'),
          reason: toolChoice,
        );
      }
      for (final choice in <String>['auto', 'none', 'required']) {
        expect(
          AgentModelRequest(
            model: 'gpt-4o-mini',
            messages: user,
            toolChoice: choice,
          ).toolChoice,
          choice,
        );
      }
      for (final max in <int>[0, -1, 8193]) {
        expect(
          () => AgentModelRequest(
            model: 'gpt-4o-mini',
            messages: user,
            maxOutputTokens: max,
          ),
          _formatError('request.maxOutputTokens'),
          reason: 'maxOutputTokens $max',
        );
      }
      expect(
        AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: user,
          maxOutputTokens: 1,
        ).maxOutputTokens,
        1,
      );
      expect(
        AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: user,
          maxOutputTokens: 8192,
        ).maxOutputTokens,
        8192,
      );
      for (final temperature in <double>[
        -0.01,
        2.01,
        double.nan,
        double.infinity,
        double.negativeInfinity,
      ]) {
        expect(
          () => AgentModelRequest(
            model: 'gpt-4o-mini',
            messages: user,
            temperature: temperature,
          ),
          _formatError('request.temperature'),
          reason: 'temperature $temperature',
        );
      }
      expect(
        AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: user,
          temperature: 2,
        ).temperature,
        2,
      );
    });

    test('bounds the total content units across messages and calls', () {
      expect(
        AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: <AgentModelMessage>[
            AgentModelMessage.user('a' * agentModelMaxContentUnits),
          ],
        ).messages.single.content.length,
        agentModelMaxContentUnits,
      );
      expect(
        () => AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: <AgentModelMessage>[
            AgentModelMessage.user('a' * (agentModelMaxContentUnits + 1)),
          ],
        ),
        _formatError('request.messages'),
      );
      expect(
        () => AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: <AgentModelMessage>[
            AgentModelMessage.user('a' * 150000),
            AgentModelMessage.user('b' * 120000),
          ],
        ),
        _formatError('request.messages'),
      );
      // Tool call arguments count toward the same budget.
      final bigArgs = jsonEncode(<String, Object?>{'fileId': 'a' * 50000});
      expect(
        () => AgentModelRequest(
          model: 'gpt-4o-mini',
          messages: <AgentModelMessage>[
            AgentModelMessage.user('u' * 220000),
            AgentModelMessage.assistant(
              '',
              toolCalls: <AgentToolCall>[_call(argumentsJson: bigArgs)],
            ),
          ],
        ),
        _formatError('request.messages'),
      );
    });
  });

  group('AgentToolResult', () {
    test('serializes real and synthetic receipts and back-fills messages', () {
      final real = AgentToolResult(
        toolCallId: 'call_fixture_001',
        name: 'read_file',
        content: '{"fileId":"fixture-note-01"}',
      );
      expect(real.executionKind, 'real');
      expect(real.executionKind, AgentToolResult.executionKindReal);
      expect(real.isError, isFalse);
      expect(real.isSynthetic, isFalse);
      expect(real.toJson(), <String, Object?>{
        'toolCallId': 'call_fixture_001',
        'name': 'read_file',
        'content': '{"fileId":"fixture-note-01"}',
        'executionKind': 'real',
        'isError': false,
      });
      expect(real.toMessage().toJson(), <String, Object?>{
        'role': 'tool',
        'content': '{"fileId":"fixture-note-01"}',
        'tool_call_id': 'call_fixture_001',
        'name': 'read_file',
      });
      final synthetic = AgentToolResult(
        toolCallId: 'call_fixture_002',
        content: '{"artifactId":"fixture-doc-01","version":1}',
        executionKind: AgentToolResult.executionKindSynthetic,
        isError: true,
      );
      expect(synthetic.executionKind, 'synthetic');
      expect(synthetic.isSynthetic, isTrue);
      expect(synthetic.isError, isTrue);
      expect(synthetic.name, isNull);
      expect(synthetic.toJson(), <String, Object?>{
        'toolCallId': 'call_fixture_002',
        'content': '{"artifactId":"fixture-doc-01","version":1}',
        'executionKind': 'synthetic',
        'isError': true,
      });
      expect(synthetic.toMessage().toJson().containsKey('name'), isFalse);
      expect(AgentToolResult.fromJson(synthetic.toJson()), synthetic);
      expect(
        AgentToolResult.fromJson(synthetic.toJson()).hashCode,
        synthetic.hashCode,
      );
      // Omitted optional fields default to real / no error / no name.
      final defaults = AgentToolResult.fromJson(<String, Object?>{
        'toolCallId': 'call_1',
        'content': 'ok',
      });
      expect(defaults.executionKind, 'real');
      expect(defaults.isError, isFalse);
      expect(defaults.name, isNull);
    });

    test('rejects malformed receipts', () {
      expect(
        () => AgentToolResult(toolCallId: '', content: 'x'),
        _formatError('toolResult.toolCallId'),
      );
      expect(
        () => AgentToolResult(toolCallId: 'c' * 257, content: 'x'),
        _formatError('toolResult.toolCallId'),
      );
      expect(
        () => AgentToolResult(toolCallId: 'call\u00001', content: 'x'),
        _formatError('toolResult.toolCallId'),
      );
      expect(
        () => AgentToolResult(
          toolCallId: 'call_1',
          content: 'x',
          name: 'bad name',
        ),
        _formatError('toolResult.name'),
      );
      expect(
        () => AgentToolResult(toolCallId: 'call_1', content: 'a\u0000b'),
        _formatError('toolResult.content'),
      );
      expect(
        () => AgentToolResult(
          toolCallId: 'call_1',
          content: 'a' * (64 * 1024 + 1),
        ),
        _formatError('toolResult.content'),
      );
      expect(
        () => AgentToolResult(
          toolCallId: 'call_1',
          content: 'x',
          executionKind: 'fixture',
        ),
        _formatError('toolResult.executionKind'),
      );
      final good = AgentToolResult(toolCallId: 'call_1', content: 'x').toJson();
      for (final raw in <Object?>[
        'receipt',
        <String, Object?>{...good, 'extra': 1},
        <String, Object?>{...good}..remove('content'),
        <String, Object?>{...good, 'toolCallId': 7},
        <String, Object?>{...good, 'isError': 'no'},
        <String, Object?>{...good, 'executionKind': 'fixture'},
      ]) {
        expect(
          () => AgentToolResult.fromJson(raw),
          throwsFormatException,
          reason: '$raw',
        );
      }
    });
  });

  group('AgentModelUsage', () {
    test('serializes camelCase usage and omits unknown fields', () {
      final usage = AgentModelUsage(
        promptTokens: 42,
        completionTokens: 18,
        totalTokens: 60,
      );
      expect(usage.toJson(), <String, Object?>{
        'promptTokens': 42,
        'completionTokens': 18,
        'totalTokens': 60,
      });
      expect(AgentModelUsage.fromJson(usage.toJson()), usage);
      expect(AgentModelUsage.fromJson(usage.toJson()).hashCode, usage.hashCode);
      final partial = AgentModelUsage(totalTokens: 5);
      expect(partial.toJson(), <String, Object?>{'totalTokens': 5});
      expect(AgentModelUsage.fromJson(<String, Object?>{}).toJson(), isEmpty);
      expect(
        AgentModelUsage.fromJson(<String, Object?>{'totalTokens': 5}),
        partial,
      );
      expect(AgentModelUsage(promptTokens: 0).toJson(), <String, Object?>{
        'promptTokens': 0,
      });
    });

    test('rejects negative, mistyped and unknown usage fields', () {
      expect(() => AgentModelUsage(promptTokens: -1), _formatError('usage'));
      expect(
        () => AgentModelUsage(completionTokens: -1),
        _formatError('usage'),
      );
      expect(() => AgentModelUsage(totalTokens: -1), _formatError('usage'));
      for (final raw in <Object?>[
        'usage',
        <String, Object?>{'prompt_tokens': 4},
        <String, Object?>{'promptTokens': -1},
        <String, Object?>{'promptTokens': '4'},
        <String, Object?>{'completionTokens': 1.5},
        <String, Object?>{'promptTokens': 1, 'extra': 2},
      ]) {
        expect(
          () => AgentModelUsage.fromJson(raw),
          throwsFormatException,
          reason: '$raw',
        );
      }
    });
  });

  group('AgentModelTurnResult', () {
    test('stop and toolCalls are the only complete outcomes', () {
      final stop = AgentModelTurnResult(
        text: 'fixture-note-01 是一份合成样例笔记。',
        finishReason: AgentModelFinishReason.stop,
        usage: AgentModelUsage(
          promptTokens: 42,
          completionTokens: 18,
          totalTokens: 60,
        ),
      );
      expect(stop.isComplete, isTrue);
      expect(stop.hasToolCalls, isFalse);
      expect(stop.toJson(), <String, Object?>{
        'text': 'fixture-note-01 是一份合成样例笔记。',
        'toolCalls': <Object?>[],
        'finishReason': 'stop',
        'usage': <String, Object?>{
          'promptTokens': 42,
          'completionTokens': 18,
          'totalTokens': 60,
        },
      });
      final tool = AgentModelTurnResult(
        text: '',
        toolCalls: <AgentToolCall>[_call(index: 0)],
        finishReason: AgentModelFinishReason.toolCalls,
      );
      expect(tool.isComplete, isTrue);
      expect(tool.hasToolCalls, isTrue);
      expect(tool.toJson(), <String, Object?>{
        'text': '',
        'toolCalls': <Object?>[
          <String, Object?>{
            'id': 'call_1',
            'name': 'read_file',
            'argumentsJson': '{"fileId":"fixture-note-01"}',
            'index': 0,
          },
        ],
        'finishReason': 'tool_calls',
      });
      final withText = AgentModelTurnResult(
        text: '先读文件。',
        toolCalls: <AgentToolCall>[_call()],
        finishReason: AgentModelFinishReason.toolCalls,
      );
      expect(withText.text, '先读文件。');
      expect(withText.isComplete, isTrue);
    });

    test(
      'length, contentFilter and cancelled/error results are incomplete',
      () {
        final length = AgentModelTurnResult(
          text: 'fixture-note-01 的开头是',
          finishReason: AgentModelFinishReason.length,
        );
        expect(length.isComplete, isFalse);
        expect(length.toolCalls, isEmpty);
        expect(length.toJson()['finishReason'], 'length');
        final filtered = AgentModelTurnResult(
          text: '',
          finishReason: AgentModelFinishReason.contentFilter,
        );
        expect(filtered.isComplete, isFalse);
        expect(filtered.toJson()['finishReason'], 'content_filter');
        final cancelled = AgentModelTurnResult(
          text: '部分输出',
          finishReason: AgentModelFinishReason.cancelled,
        );
        expect(cancelled.isComplete, isFalse);
        expect(cancelled.toolCalls, isEmpty);
        expect(cancelled.toJson()['finishReason'], 'cancelled');
        final errored = AgentModelTurnResult(
          text: '',
          finishReason: AgentModelFinishReason.error,
        );
        expect(errored.isComplete, isFalse);
        expect(errored.toJson()['finishReason'], 'error');
        expect(
          AgentModelFinishReason.values.map((reason) => reason.wire).toList(),
          <String>[
            'stop',
            'tool_calls',
            'length',
            'content_filter',
            'cancelled',
            'error',
          ],
        );
      },
    );

    test('rejects tool calls paired with non-tool finish reasons', () {
      expect(
        () => AgentModelTurnResult(
          text: 'answer',
          toolCalls: <AgentToolCall>[_call()],
          finishReason: AgentModelFinishReason.stop,
        ),
        _formatError('result.finishReason'),
      );
      expect(
        () => AgentModelTurnResult(
          text: 'no calls',
          finishReason: AgentModelFinishReason.toolCalls,
        ),
        _formatError('result.finishReason'),
      );
      for (final reason in <AgentModelFinishReason>[
        AgentModelFinishReason.length,
        AgentModelFinishReason.contentFilter,
        AgentModelFinishReason.cancelled,
        AgentModelFinishReason.error,
      ]) {
        expect(
          () => AgentModelTurnResult(
            text: 'partial',
            toolCalls: <AgentToolCall>[_call()],
            finishReason: reason,
          ),
          _formatError('result.finishReason'),
          reason: reason.name,
        );
      }
    });

    test('rejects malformed text and tool call collections', () {
      expect(
        () => AgentModelTurnResult(
          text: 'bad\u0000text',
          finishReason: AgentModelFinishReason.stop,
        ),
        _formatError('result.text'),
      );
      expect(
        () => AgentModelTurnResult(
          text: 'a' * (agentModelMaxContentUnits + 1),
          finishReason: AgentModelFinishReason.stop,
        ),
        _formatError('result.text'),
      );
      expect(
        () => AgentModelTurnResult(
          text: '',
          toolCalls: <AgentToolCall>[
            for (var i = 0; i < 17; i++) _call(id: 'call_$i'),
          ],
          finishReason: AgentModelFinishReason.toolCalls,
        ),
        _formatError('result.toolCalls'),
      );
      expect(
        () => AgentModelTurnResult(
          text: '',
          toolCalls: <AgentToolCall>[_call(), _call()],
          finishReason: AgentModelFinishReason.toolCalls,
        ),
        _formatError('result.toolCalls'),
      );
      final result = AgentModelTurnResult(
        text: '',
        toolCalls: <AgentToolCall>[_call()],
        finishReason: AgentModelFinishReason.toolCalls,
      );
      expect(
        () => result.toolCalls.add(_call(id: 'call_2')),
        throwsUnsupportedError,
      );
    });
  });

  group('events and cancellation', () {
    test('event types carry only their documented payloads', () {
      const text = AgentModelTextDelta('你好');
      expect(text, isA<AgentModelEvent>());
      expect(text.delta, '你好');
      const tool = AgentModelToolCallDelta(
        index: 2,
        id: 'call_2',
        name: 'read_file',
        argumentsDelta: '{"fileId":',
      );
      expect(tool.index, 2);
      expect(tool.id, 'call_2');
      expect(tool.name, 'read_file');
      expect(tool.argumentsDelta, '{"fileId":');
      const minimalDelta = AgentModelToolCallDelta(index: 0);
      expect(minimalDelta.id, isNull);
      expect(minimalDelta.name, isNull);
      expect(minimalDelta.argumentsDelta, '');
      final usage = AgentModelUsageEvent(AgentModelUsage(totalTokens: 5));
      expect(usage.usage.totalTokens, 5);
      final result = AgentModelTurnResult(
        text: 'done',
        finishReason: AgentModelFinishReason.stop,
      );
      final completed = AgentModelCompleted(result);
      expect(completed.result, same(result));
      const failed = AgentModelFailed(
        AgentModelFailure.toolFailed,
        finishReason: AgentModelFinishReason.toolCalls,
        code: 'tool_exit',
      );
      expect(failed.failure, AgentModelFailure.toolFailed);
      expect(failed.finishReason, AgentModelFinishReason.toolCalls);
      expect(failed.code, 'tool_exit');
      expect(const AgentModelFailed(AgentModelFailure.cancelled).code, isNull);
    });

    test('cancellation is never reported as a completed turn', () {
      const cancelled = AgentModelCancelled();
      expect(cancelled, isA<AgentModelEvent>());
      expect(cancelled, isNot(isA<AgentModelCompleted>()));
      expect(cancelled, isNot(isA<AgentModelFailed>()));
      expect(
        const AgentModelFailed(AgentModelFailure.cancelled),
        isNot(isA<AgentModelCompleted>()),
      );
      // A partial result must be labelled cancelled and is not complete.
      final partial = AgentModelTurnResult(
        text: 'fixture-note-01 是一份',
        finishReason: AgentModelFinishReason.cancelled,
      );
      expect(partial.isComplete, isFalse);
      expect(partial.hasToolCalls, isFalse);
      expect(partial.toJson()['finishReason'], 'cancelled');
      // The same rule holds for an explicit error: no partial success.
      final errored = AgentModelTurnResult(
        text: 'partial',
        finishReason: AgentModelFinishReason.error,
      );
      expect(errored.isComplete, isFalse);
      expect(
        () => AgentModelTurnResult(
          text: 'partial',
          toolCalls: <AgentToolCall>[_call()],
          finishReason: AgentModelFinishReason.cancelled,
        ),
        throwsFormatException,
      );
    });
  });

  group('AgentModelException', () {
    test('is sanitized: kind and optional short code only', () {
      const plain = AgentModelException(AgentModelFailure.invalidResponse);
      expect(plain.kind, AgentModelFailure.invalidResponse);
      expect(plain.code, isNull);
      expect(plain.toString(), 'AgentModelException(invalidResponse)');
      const coded = AgentModelException(
        AgentModelFailure.toolArgumentsInvalid,
        code: 'bad_json',
      );
      expect(coded.kind, AgentModelFailure.toolArgumentsInvalid);
      expect(coded.code, 'bad_json');
      expect(
        coded.toString(),
        'AgentModelException(toolArgumentsInvalid:bad_json)',
      );
      // A secret passed nowhere near the exception cannot leak through it.
      const secret = 'fixture-credential-value';
      final message = const AgentModelException(
        AgentModelFailure.invalidResponse,
      ).toString();
      expect(message, isNot(contains(secret)));
      expect(message, isNot(contains('fixture')));
      expect(
        AgentModelFailure.values,
        containsAll(<AgentModelFailure>[
          AgentModelFailure.invalidInput,
          AgentModelFailure.invalidResponse,
          AgentModelFailure.truncated,
          AgentModelFailure.cancelled,
          AgentModelFailure.timeout,
          AgentModelFailure.rejected,
          AgentModelFailure.unavailable,
          AgentModelFailure.unsupported,
          AgentModelFailure.staleAuthorization,
          AgentModelFailure.staleModelRevision,
          AgentModelFailure.staleRuntimeGeneration,
          AgentModelFailure.modelNotAuthorized,
          AgentModelFailure.budgetExceeded,
          AgentModelFailure.toolUnregistered,
          AgentModelFailure.toolArgumentsInvalid,
          AgentModelFailure.toolFailed,
          AgentModelFailure.revoked,
        ]),
      );
    });
  });
}
