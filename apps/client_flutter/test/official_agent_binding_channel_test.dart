import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_agent_binding_channel.dart';
import 'package:client_flutter/features/official_agent/official_runtime_client.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';

// -----------------------------------------------------------------------------
// Fixtures (no persona text from the real app; only synthetic markers).
// -----------------------------------------------------------------------------

const String _owner = 'p1';
const String _profileA = 'profile-a';
const String _aiAccountA = 'ai-a';
const String _prompt = '你是鲸言的伙伴。{{name}} 与 {json} 必须原样保留。';
const String _secretMarker = 'PERSONA-SECRET-MARKER-{{name}}';

String _hex(String seed) => List<String>.filled(64, seed).join();

/// Real SHA-256 (UTF-8) of the synthetic persona prompt.
final String _personaDigest = sha256.convert(utf8.encode(_prompt)).toString();

/// Real canonical core `AgentPresetBinding.bindingDigest` for the fixture
/// binding fields. Fake repeated-character digests would only exercise the
/// 64-hex shape check, not the recomputation.
String _canonicalBindingDigest({
  String owner = _owner,
  String aiProfileId = _profileA,
  String aiAccountId = _aiAccountA,
  String aiDisplayName = '小鲸',
  String? sessionId,
  String? conversationId,
  int runtimeGeneration = 1,
  int personaVersion = 7,
  String? personaDigest,
  int authGeneration = 1,
}) => AgentPresetBinding.computeDigest(
  presetId: 'jingyu-persona',
  sessionId: sessionId,
  runtimeGeneration: runtimeGeneration,
  ownerAccountId: owner,
  aiProfileId: aiProfileId,
  aiAccountId: aiAccountId,
  aiDisplayName: aiDisplayName,
  conversationId: conversationId,
  personaVersion: personaVersion,
  personaDigest: personaDigest ?? _personaDigest,
  authGeneration: authGeneration,
  modelScope: const AgentModelScope(),
);

RequestTimeSnapshot _timeSnapshot() => RequestTimeSnapshot.create(
  fixedAtUtc: DateTime.utc(2026, 12, 18, 0, 0, 0),
  inputs: RequestTimeInputs(
    scope: 'conv-1',
    requestId: 'req-1',
    ianaZone: 'Asia/Shanghai',
    utcOffsetMinutes: 480,
    historyCutoffSeq: 12,
    lastMessageAtUtc: DateTime.utc(2026, 12, 17, 23, 0, 0),
    lastDeliveredAtUtc: DateTime.utc(2026, 12, 17, 23, 5, 0),
    authorizationVersion: 5,
    authorizationSource: 'local_agent_binding',
  ),
);

OfficialAgentBinding _binding({
  String owner = _owner,
  String aiProfileId = _profileA,
  String aiAccountId = _aiAccountA,
  String aiDisplayName = '小鲸',
  int authGeneration = 1,
  String? bindingDigest,
  String? personaDigest,
  int personaVersion = 7,
  OfficialAgentBindingState state = OfficialAgentBindingState.active,
  int runtimeGeneration = 1,
  String? sessionId,
  String? conversationId,
  String? retiredReason,
}) => OfficialAgentBinding(
  schemaVersion: 1,
  presetId: 'jingyu-persona',
  sessionId: sessionId,
  runtimeGeneration: runtimeGeneration,
  ownerAccountId: owner,
  aiProfileId: aiProfileId,
  aiAccountId: aiAccountId,
  aiDisplayName: aiDisplayName,
  conversationId: conversationId,
  personaVersion: personaVersion,
  personaDigest: personaDigest ?? _personaDigest,
  authGeneration: authGeneration,
  bindingDigest:
      bindingDigest ??
      _canonicalBindingDigest(
        owner: owner,
        aiProfileId: aiProfileId,
        aiAccountId: aiAccountId,
        aiDisplayName: aiDisplayName,
        sessionId: sessionId,
        conversationId: conversationId,
        runtimeGeneration: runtimeGeneration,
        personaVersion: personaVersion,
        personaDigest: personaDigest ?? _personaDigest,
        authGeneration: authGeneration,
      ),
  modelScope: const OfficialAgentModelScope(
    providers: <String>[],
    models: <String>[],
    restricted: true,
  ),
  state: state,
  createdAtMs: 1700000000000,
  updatedAtMs: 1700000000000,
  retiredReason: retiredReason,
);

OfficialAgentMaterial _material({
  String account = _owner,
  OfficialAgentBinding? binding,
  OfficialAgentPresetRef? preset,
  OfficialAgentPersonaMaterial? persona,
  RequestTimeSnapshot? time,
  OfficialAgentMemorySource? memorySource,
  int schemaVersion = 1,
}) {
  final effectiveBinding = binding ?? _binding();
  return OfficialAgentMaterial(
    schemaVersion: schemaVersion,
    account: account,
    binding: effectiveBinding,
    preset:
        preset ??
        const OfficialAgentPresetRef(
          id: 'jingyu-persona',
          interpolate: false,
          complete: true,
        ),
    persona:
        persona ??
        OfficialAgentPersonaMaterial(
          version: effectiveBinding.personaVersion,
          digest: effectiveBinding.personaDigest,
          prompt: _prompt,
        ),
    time: time ?? _timeSnapshot(),
    memorySource:
        memorySource ??
        const OfficialAgentMemorySource(
          kind: OfficialAgentMemoryKind.none,
          revision: 0,
        ),
  );
}

/// A fresh, mutable copy of a valid wire material map.
Map<String, dynamic> _validMap() =>
    (jsonDecode(_material().encode()) as Map).cast<String, dynamic>();

Map<String, dynamic> _mapAt(Map<String, dynamic> root, String key) =>
    (root[key] as Map).cast<String, dynamic>();

void _expectMaterialInvalid(
  void Function(Map<String, dynamic> root) mutate,
  String field,
) {
  final root = _validMap();
  mutate(root);
  expect(
    () => OfficialAgentMaterial.decode(jsonEncode(root)),
    throwsA(
      isA<FormatException>().having(
        (error) => error.message,
        'message',
        contains(field),
      ),
    ),
    reason: 'field=$field',
  );
}

Matcher _formatException() => throwsA(isA<FormatException>());

Matcher _runtimeException(String code) => throwsA(
  isA<OfficialRuntimeException>().having((error) => error.code, 'code', code),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(OfficialRuntimeClient.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    messenger.setMockMethodCallHandler(channel, null);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  // ------------------------------------------------------------------ wire codec

  test('material encodes the DESIGN wire shape and round-trips', () {
    final fixtureBinding = _binding(sessionId: 'sess-1', conversationId: 'conv-1');
    final material = _material(binding: fixtureBinding);
    final map = material.toJson();

    // Exact top-level shape: nothing beyond the DESIGN payload (no token, no
    // host path, no driver-private fields).
    expect(map.keys.toSet(), <String>{
      'schemaVersion',
      'account',
      'binding',
      'preset',
      'persona',
      'time',
      'memorySource',
    });
    expect(map['schemaVersion'], 1);
    expect(map['account'], _owner);

    // `binding` mirrors core's AgentPresetBinding.toJson(): required keys plus
    // nullable keys omitted when null.
    final binding = _mapAt(map, 'binding');
    expect(binding.keys.toSet(), <String>{
      'schemaVersion',
      'presetId',
      'sessionId',
      'runtimeGeneration',
      'ownerAccountId',
      'aiProfileId',
      'aiAccountId',
      'aiDisplayName',
      'conversationId',
      'personaVersion',
      'personaDigest',
      'authGeneration',
      'bindingDigest',
      'modelScope',
      'state',
      'createdAtMs',
      'updatedAtMs',
    });
    expect(binding['sessionId'], 'sess-1');
    expect(binding['conversationId'], 'conv-1');
    expect(binding['presetId'], 'jingyu-persona');
    expect(binding['runtimeGeneration'], 1);
    expect(binding['authGeneration'], 1);
    expect(binding['state'], 'active');
    expect(binding['personaDigest'], _personaDigest);
    expect(binding['bindingDigest'], fixtureBinding.bindingDigest);
    expect(
      binding['bindingDigest'],
      _canonicalBindingDigest(
        sessionId: 'sess-1',
        conversationId: 'conv-1',
      ),
    );
    final scope = _mapAt(binding, 'modelScope');
    expect(scope.keys.toSet(), <String>{'providers', 'models', 'restricted'});
    expect(scope, <String, Object?>{
      'providers': <Object?>[],
      'models': <Object?>[],
      'restricted': true,
    });

    expect((map['preset'] as Map).cast<String, Object?>(), <String, Object?>{
      'id': 'jingyu-persona',
      'interpolate': false,
      'complete': true,
    });
    final persona = _mapAt(map, 'persona');
    expect(persona.keys.toSet(), <String>{'version', 'digest', 'prompt'});
    expect(persona['version'], 7);
    expect(persona['digest'], _personaDigest);
    expect(persona['prompt'], _prompt);
    expect((map['memorySource'] as Map).cast<String, Object?>(), <String, Object?>{
      'kind': 'none',
      'revision': 0,
    });
    final time = _mapAt(map, 'time');
    expect(time, _timeSnapshot().toJson());
    expect((time['snapshotId'] as String).startsWith('rt_'), isTrue);
    expect(time['localDate'], '2026-12-18');
    expect(time['authorizationSource'], 'local_agent_binding');

    // Round-trip through the JSON string and the typed model.
    final encoded = material.encode();
    expect(jsonDecode(encoded), map);
    final decoded = OfficialAgentMaterial.decode(encoded);
    expect(decoded.toJson(), map);
    expect(decoded, material);
    expect(decoded.persona.prompt, _prompt);
    expect(decoded.time.snapshotId, material.time.snapshotId);

    // No token / host-path material is added anywhere in the wire payload.
    expect(encoded.contains('token'), isFalse);
    expect(encoded.contains('http://'), isFalse);
    expect(encoded.contains('https://'), isFalse);
    expect(encoded.contains('/data/'), isFalse);
    expect(encoded.contains('launchToken'), isFalse);
    expect(encoded.contains('baseUrl'), isFalse);
  });

  test('binding omits null optional keys exactly like core', () {
    final map = _material().toJson();
    final binding = _mapAt(map, 'binding');
    expect(binding.containsKey('sessionId'), isFalse);
    expect(binding.containsKey('conversationId'), isFalse);
    expect(binding.containsKey('retiredReason'), isFalse);

    final withRetired = _binding(retiredReason: 'persona_changed');
    expect(withRetired.toJson()['retiredReason'], 'persona_changed');
    final withoutOptional = OfficialAgentBinding.fromJson(<String, Object?>{
      ..._binding().toJson(),
      'sessionId': null,
      'conversationId': null,
      'retiredReason': null,
    });
    expect(withoutOptional.sessionId, isNull);
    expect(withoutOptional.conversationId, isNull);
    expect(withoutOptional.retiredReason, isNull);
    expect(withoutOptional.toJson().containsKey('retiredReason'), isFalse);
  });

  test('material decode ignores unknown additive fields at every level', () {
    final original = _material(
      binding: _binding(sessionId: 'sess-1', conversationId: 'conv-1'),
    );
    final map = original.toJson();
    map['futureTopLevel'] = <String, Object?>{'x': 1};
    _mapAt(map, 'binding')['futureBindingField'] = 'ignored';
    _mapAt(_mapAt(map, 'binding'), 'modelScope')['futureScopeField'] = true;
    _mapAt(map, 'preset')['futurePresetField'] = 1;
    _mapAt(map, 'persona')['futurePersonaField'] = <Object?>[];
    _mapAt(map, 'time')['futureTimeField'] = 'ignored';
    _mapAt(map, 'memorySource')['futureMemoryField'] = null;

    final decoded = OfficialAgentMaterial.decode(jsonEncode(map));
    expect(decoded, original);
    expect(decoded.persona.prompt, _prompt);
    expect(decoded.toJson(), original.toJson());
  });

  test('material decode rejects invalid preset, schema, state and inconsistent persona', () {
    _expectMaterialInvalid((root) {
      root['schemaVersion'] = 2;
    }, 'material.schemaVersion');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'preset')['id'] = 'standard';
    }, 'preset.id');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'preset')['interpolate'] = true;
    }, 'preset.interpolate');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'preset')['complete'] = false;
    }, 'preset.complete');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['schemaVersion'] = 2;
    }, 'binding.schemaVersion');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['presetId'] = 'standard';
    }, 'binding.presetId');
    for (final state in <String>['locked', 'retired', 'revoked']) {
      _expectMaterialInvalid((root) {
        _mapAt(root, 'binding')['state'] = state;
      }, 'binding.state');
    }
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['state'] = 'paused';
    }, 'binding.state');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'persona')['version'] = 8;
    }, 'persona.version');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'persona')['digest'] = _hex('c');
    }, 'persona.digest');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'memorySource')['kind'] = 'none';
      _mapAt(root, 'memorySource')['revision'] = 1;
    }, 'memorySource.revision');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'memorySource')['kind'] = 'ownerRecallAuthorized';
      _mapAt(root, 'memorySource')['revision'] = -1;
    }, 'memorySource.revision');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'memorySource')['kind'] = 'other';
    }, 'memorySource.kind');
    _expectMaterialInvalid((root) {
      _mapAt(_mapAt(root, 'binding'), 'modelScope')['restricted'] = false;
    }, 'binding.modelScope.restricted');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['bindingDigest'] = 'not-a-sha256';
    }, 'binding.bindingDigest');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['personaDigest'] = _hex('B');
    }, 'binding.personaDigest');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['authGeneration'] = -1;
    }, 'binding.authGeneration');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['runtimeGeneration'] = -1;
    }, 'binding.runtimeGeneration');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['aiDisplayName'] = '';
    }, 'binding.aiDisplayName');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['aiProfileId'] = '   ';
    }, 'binding.aiProfileId');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['ownerAccountId'] = '';
    }, 'binding.ownerAccountId');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['createdAtMs'] = -1;
    }, 'binding.createdAtMs');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['sessionId'] = '';
    }, 'binding.sessionId');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['conversationId'] = 7;
    }, 'binding.conversationId');
  });

  test('material rejects prompt swap, forged binding fields and stale canonical digest', () {
    // Same version/digest fields, prompt bytes replaced: only the prompt hash
    // can catch this.
    _expectMaterialInvalid((root) {
      _mapAt(root, 'persona')['prompt'] = '$_prompt改';
    }, 'persona.digest');

    // Prompt + both persona digests swapped consistently, but the canonical
    // runtime bindingDigest was not recomputed.
    final swappedPrompt = '$_prompt改';
    final swappedDigest = sha256.convert(utf8.encode(swappedPrompt)).toString();
    _expectMaterialInvalid((root) {
      _mapAt(root, 'persona')['prompt'] = swappedPrompt;
      _mapAt(root, 'persona')['digest'] = swappedDigest;
      _mapAt(root, 'binding')['personaDigest'] = swappedDigest;
    }, 'binding.bindingDigest');

    // One binding field changed while the old canonical digest is kept.
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['aiDisplayName'] = '改名';
    }, 'binding.bindingDigest');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['authGeneration'] = 2;
    }, 'binding.bindingDigest');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['runtimeGeneration'] = 2;
    }, 'binding.bindingDigest');
  });

  test('material decode rejects missing or wrong-typed fields', () {
    _expectMaterialInvalid((root) {
      root.remove('account');
    }, 'material.account');
    _expectMaterialInvalid((root) {
      root['account'] = 7;
    }, 'material.account');
    _expectMaterialInvalid((root) {
      root['schemaVersion'] = '1';
    }, 'material.schemaVersion');
    _expectMaterialInvalid((root) {
      root.remove('binding');
    }, 'binding');
    _expectMaterialInvalid((root) {
      root.remove('preset');
    }, 'preset');
    _expectMaterialInvalid((root) {
      root.remove('persona');
    }, 'persona');
    _expectMaterialInvalid((root) {
      root.remove('time');
    }, 'time');
    _expectMaterialInvalid((root) {
      root.remove('memorySource');
    }, 'memorySource');

    for (final key in <String>[
      'schemaVersion',
      'presetId',
      'runtimeGeneration',
      'ownerAccountId',
      'aiProfileId',
      'aiAccountId',
      'aiDisplayName',
      'personaVersion',
      'personaDigest',
      'authGeneration',
      'bindingDigest',
      'modelScope',
      'state',
      'createdAtMs',
      'updatedAtMs',
    ]) {
      _expectMaterialInvalid((root) {
        _mapAt(root, 'binding').remove(key);
      }, 'binding.$key');
    }

    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['authGeneration'] = '1';
    }, 'binding.authGeneration');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['authGeneration'] = 1.5;
    }, 'binding.authGeneration');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['state'] = 1;
    }, 'binding.state');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['modelScope'] = 'scope';
    }, 'binding.modelScope');
    _expectMaterialInvalid((root) {
      _mapAt(_mapAt(root, 'binding'), 'modelScope')['restricted'] = 'true';
    }, 'binding.modelScope.restricted');
    _expectMaterialInvalid((root) {
      _mapAt(_mapAt(root, 'binding'), 'modelScope')['providers'] = <Object?>[1];
    }, 'binding.modelScope.providers');
    _expectMaterialInvalid((root) {
      _mapAt(_mapAt(root, 'binding'), 'modelScope')['models'] = 'gpt';
    }, 'binding.modelScope.models');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'binding')['sessionId'] = 1;
    }, 'binding.sessionId');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'preset')['interpolate'] = 'false';
    }, 'preset.interpolate');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'persona').remove('prompt');
    }, 'persona.prompt');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'persona')['version'] = '7';
    }, 'persona.version');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'time')['fixedAtMs'] = '1700000000000';
    }, 'time.fixedAtMs');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'time')['weekday'] = '5';
    }, 'time.weekday');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'time').remove('snapshotId');
    }, 'time.snapshotId');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'time')['timeZoneEvidence'] = 'bogus';
    }, 'time.timeZoneEvidence');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'memorySource').remove('revision');
    }, 'memorySource.revision');
    _expectMaterialInvalid((root) {
      _mapAt(root, 'memorySource')['kind'] = 1;
    }, 'memorySource.kind');
  });

  test('material decode rejects malformed JSON and non-object roots', () {
    for (final source in <String>[
      '',
      'not json',
      '{',
      '[]',
      'null',
      '"material"',
      '{"schemaVersion":1} trailing',
    ]) {
      expect(
        () => OfficialAgentMaterial.decode(source),
        _formatException(),
        reason: source,
      );
    }
    expect(
      () => OfficialAgentMaterial.fromJson('string'),
      _formatException(),
    );
  });

  test('material decode validates the T1 time snapshot content', () {
    void tamper(void Function(Map<String, dynamic> time) mutate) {
      final root = _validMap();
      mutate(_mapAt(root, 'time'));
      expect(
        () => OfficialAgentMaterial.decode(jsonEncode(root)),
        _formatException(),
      );
    }

    // Snapshot id no longer matches the canonical content.
    tamper((time) {
      time['snapshotId'] = 'rt_${List<String>.filled(32, '0').join()}';
    });
    // Derived projection changed while snapshotId stayed valid.
    tamper((time) {
      time['localDate'] = '2020-01-01';
    });
    tamper((time) {
      time['localTime'] = '23:59';
    });
    tamper((time) {
      time['weekday'] = 1;
    });
    // Zone/offset changed: the digest no longer matches.
    tamper((time) {
      time['ianaZone'] = 'Mars/Phobos';
    });
    tamper((time) {
      time['utcOffsetMinutes'] = 999;
    });
    // Past the explicit T1 version.
    tamper((time) {
      time['v'] = 2;
    });
    tamper((time) {
      time['authorizationVersion'] = '5';
    });
  });

  test('material accepts unknown fields inside time and escaped persona text', () {
    const prompt = '你好 {{name}} "q" \\ {}';
    final personaDigest = sha256.convert(utf8.encode(prompt)).toString();
    final material = _material(
      binding: _binding(personaDigest: personaDigest),
      persona: OfficialAgentPersonaMaterial(
        version: 7,
        digest: personaDigest,
        prompt: prompt,
      ),
    );
    final map = material.toJson();
    _mapAt(map, 'time')['futureField'] = 1;
    // Write the prompt as raw JSON escapes: \u4f60\u597d -> 你好, braces literal.
    final raw = jsonEncode(map).replaceFirst(
      jsonEncode(prompt),
      r'"\u4f60\u597d {{name}} \"q\" \\ {}"',
    );
    final decoded = OfficialAgentMaterial.decode(raw);
    expect(decoded.persona.prompt, '你好 {{name}} "q" \\ {}');
    expect(decoded.persona.prompt, contains('{{name}}'));
  });

  test('receipt decode is strict and ignores additive fields', () {
    final accepted = OfficialAgentBindingReceipt.fromMap(<String, Object?>{
      'accepted': true,
      'account': _owner,
      'generation': 3,
      'bindingDigest': _hex('a'),
      'futureField': <String, Object?>{'x': 1},
    });
    expect(accepted.accepted, isTrue);
    expect(accepted.account, _owner);
    expect(accepted.generation, 3);
    expect(accepted.bindingDigest, _hex('a'));
    expect(accepted.reason, isNull);
    expect(accepted.toMap(), <String, Object?>{
      'accepted': true,
      'account': _owner,
      'generation': 3,
      'bindingDigest': _hex('a'),
    });

    final rejected = OfficialAgentBindingReceipt.fromMap(<String, Object?>{
      'accepted': false,
      'account': _owner,
      'generation': 0,
      'reason': 'engine_not_running',
      'futureField': 'ignored',
    });
    expect(rejected.accepted, isFalse);
    expect(rejected.reason, 'engine_not_running');
    expect(rejected.bindingDigest, isNull);
    expect(rejected.toMap(), <String, Object?>{
      'accepted': false,
      'account': _owner,
      'generation': 0,
      'reason': 'engine_not_running',
    });

    // The generic model allows an accepted receipt without a digest (revoke);
    // the bind wrapper additionally requires one for accepted binds.
    final acceptedNoDigest = OfficialAgentBindingReceipt.fromMap(<String, Object?>{
      'accepted': true,
      'account': _owner,
      'generation': 2,
    });
    expect(acceptedNoDigest.bindingDigest, isNull);

    final invalid = <Object?>[
      null,
      'receipt',
      <String, Object?>{},
      <String, Object?>{'accepted': 'true', 'account': _owner, 'generation': 1},
      <String, Object?>{'accepted': true, 'generation': 1, 'reason': 'x'},
      <String, Object?>{'accepted': true, 'account': 7, 'generation': 1},
      <String, Object?>{'accepted': true, 'account': _owner},
      <String, Object?>{'accepted': true, 'account': _owner, 'generation': '1'},
      <String, Object?>{'accepted': true, 'account': _owner, 'generation': -1},
      <String, Object?>{'accepted': true, 'account': _owner, 'generation': 1, 'reason': 'stale_generation'},
      <String, Object?>{'accepted': false, 'account': _owner, 'generation': 1},
      <String, Object?>{'accepted': false, 'account': _owner, 'generation': 1, 'reason': ''},
      <String, Object?>{'accepted': false, 'account': _owner, 'generation': 1, 'reason': 7},
      <String, Object?>{'accepted': true, 'account': _owner, 'generation': 1, 'bindingDigest': ''},
      <String, Object?>{'accepted': true, 'account': _owner, 'generation': 1, 'bindingDigest': 7},
    ];
    for (final payload in invalid) {
      expect(
        () => OfficialAgentBindingReceipt.fromMap(payload),
        _formatException(),
        reason: 'payload=$payload',
      );
    }
  });

  // ------------------------------------------------------------------ wrapper + client

  test('binding channel wraps material and revoke arguments', () async {
    final material = _material(
      binding: _binding(sessionId: 'sess-1', conversationId: 'conv-1'),
    );
    final materialDigest = material.binding.bindingDigest;
    final calls = <MethodCall>[];
    final channel = OfficialAgentBindingChannel(
      invoke: (method, args) async {
        calls.add(MethodCall(method, args));
        if (method == OfficialAgentBindingContract.bindMethod) {
          return <String, Object?>{
            'accepted': true,
            'account': _owner,
            'generation': 3,
            'bindingDigest': materialDigest,
          };
        }
        return <String, Object?>{
          'accepted': true,
          'account': args?['account'],
          'generation': 3,
        };
      },
    );

    final receipt = await channel.bindAgentMaterial(material);
    expect(receipt.accepted, isTrue);
    expect(receipt.generation, 3);
    expect(receipt.bindingDigest, materialDigest);
    expect(calls.single.method, 'bindAgentMaterial');
    final args = (calls.single.arguments as Map).cast<String, Object?>();
    expect(args.keys.toList(), <String>['material']);
    expect(args['material'], material.encode());
    expect(
      OfficialAgentMaterial.decode(args['material']! as String).toJson(),
      material.toJson(),
    );

    final revokedAi = await channel.revokeAgentBinding(
      account: _owner,
      aiId: 'profile-a',
    );
    expect(revokedAi.accepted, isTrue);
    expect(calls.last.method, 'revokeAgentBinding');
    expect(
      (calls.last.arguments as Map).cast<String, Object?>(),
      <String, Object?>{'account': _owner, 'aiId': 'profile-a'},
    );

    await channel.revokeAgentBinding(account: _owner);
    expect(
      (calls.last.arguments as Map).cast<String, Object?>(),
      <String, Object?>{'account': _owner},
    );

    // An explicit empty aiId is forwarded so the bridge rejects it as bad_args
    // instead of silently widening the revoke.
    await channel.revokeAgentBinding(account: _owner, aiId: '');
    expect(
      (calls.last.arguments as Map).cast<String, Object?>(),
      <String, Object?>{'account': _owner, 'aiId': ''},
    );
  });

  test('binding channel validates accepted bind digest and account echo', () async {
    final material = _material();

    OfficialAgentBindingChannel withReceipt(Map<String, Object?> receipt) =>
        OfficialAgentBindingChannel(invoke: (method, args) async => receipt);

    await expectLater(
      withReceipt(<String, Object?>{
        'accepted': true,
        'account': _owner,
        'generation': 1,
      }).bindAgentMaterial(material),
      _formatException(),
      reason: 'accepted bind without digest',
    );
    await expectLater(
      withReceipt(<String, Object?>{
        'accepted': true,
        'account': _owner,
        'generation': 1,
        'bindingDigest': _hex('a'),
      }).bindAgentMaterial(material),
      _formatException(),
      reason: 'accepted bind with a mismatched bindingDigest',
    );
    await expectLater(
      withReceipt(<String, Object?>{
        'accepted': true,
        'account': 'p2',
        'generation': 1,
        'bindingDigest': material.binding.bindingDigest,
      }).bindAgentMaterial(material),
      _formatException(),
      reason: 'wrong account echo',
    );
    await expectLater(
      withReceipt(<String, Object?>{
        'accepted': false,
        'account': _owner,
        'generation': 1,
      }).bindAgentMaterial(material),
      _formatException(),
      reason: 'rejection without reason',
    );
    await expectLater(
      withReceipt(<String, Object?>{
        'accepted': false,
        'account': _owner,
        'generation': 1,
        'reason': 'engine_not_running',
      }).bindAgentMaterial(material),
      completion(
        isA<OfficialAgentBindingReceipt>()
            .having((receipt) => receipt.accepted, 'accepted', isFalse)
            .having(
              (receipt) => receipt.reason,
              'reason',
              'engine_not_running',
            ),
      ),
    );
    await expectLater(
      withReceipt(<String, Object?>{
        'accepted': true,
        'account': 'p2',
        'generation': 1,
      }).revokeAgentBinding(account: _owner),
      _formatException(),
      reason: 'revoke wrong account echo',
    );
    // Revoke is accepted even without a bindingDigest and while generation is 0.
    final revoked = await withReceipt(<String, Object?>{
      'accepted': true,
      'account': _owner,
      'generation': 0,
    }).revokeAgentBinding(account: _owner);
    expect(revoked.accepted, isTrue);
    expect(revoked.generation, 0);
    expect(revoked.bindingDigest, isNull);
  });

  test('OfficialRuntimeClient routes bind and revoke over jingyu/official_runtime', () async {
    final material = _material(binding: _binding(sessionId: 'sess-1'));
    final materialDigest = material.binding.bindingDigest;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'bindAgentMaterial') {
        return <String, Object?>{
          'accepted': true,
          'account': _owner,
          'generation': 4,
          'bindingDigest': materialDigest,
          'futureField': 'ignored',
        };
      }
      if (call.method == 'revokeAgentBinding') {
        final args = (call.arguments as Map).cast<String, Object?>();
        return <String, Object?>{
          'accepted': true,
          'account': args['account'],
          'generation': 4,
        };
      }
      return null;
    });
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);
    final statuses = <OfficialRuntimeStatus>[];
    final states = <ServiceReceipt>[];
    client.statuses.listen(statuses.add);
    client.states.listen(states.add);

    final receipt = await client.bindAgentMaterial(material);
    expect(receipt.accepted, isTrue);
    expect(receipt.account, _owner);
    expect(receipt.generation, 4);
    expect(receipt.bindingDigest, materialDigest);
    expect(calls.single.method, 'bindAgentMaterial');
    final args = (calls.single.arguments as Map).cast<String, Object?>();
    expect(args.keys.toList(), <String>['material']);
    final wire = jsonDecode(args['material']! as String) as Map<String, dynamic>;
    expect(wire['account'], _owner);
    expect((wire['persona'] as Map<String, dynamic>)['prompt'], _prompt);
    expect(
      (wire['binding'] as Map<String, dynamic>)['bindingDigest'],
      materialDigest,
    );
    expect((wire['binding'] as Map<String, dynamic>)['sessionId'], 'sess-1');

    final revoked = await client.revokeAgentBinding(account: _owner);
    expect(revoked.accepted, isTrue);
    expect(revoked.generation, 4);
    expect(calls.last.method, 'revokeAgentBinding');
    expect(
      (calls.last.arguments as Map).cast<String, Object?>(),
      <String, Object?>{'account': _owner},
    );

    final revokedAi = await client.revokeAgentBinding(
      account: _owner,
      aiId: _profileA,
    );
    expect(revokedAi.accepted, isTrue);
    expect(
      (calls.last.arguments as Map).cast<String, Object?>(),
      <String, Object?>{'account': _owner, 'aiId': _profileA},
    );

    // Binding delivery never writes to the G1 status/receipt streams.
    await Future<void>.delayed(Duration.zero);
    expect(statuses, isEmpty);
    expect(states, isEmpty);
    expect(client.lastStatus, isNull);
  });

  test('client returns honest rejection receipts and maps native failures', () async {
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'bindAgentMaterial') {
        return <String, Object?>{
          'accepted': false,
          'account': _owner,
          'generation': 4,
          'reason': 'engine_not_running',
        };
      }
      return <String, Object?>{
        'accepted': true,
        'account': _owner,
        'generation': 0,
      };
    });

    final rejected = await client.bindAgentMaterial(_material());
    expect(rejected.accepted, isFalse);
    expect(rejected.reason, 'engine_not_running');
    expect(rejected.bindingDigest, isNull);

    final revoked = await client.revokeAgentBinding(account: _owner);
    expect(revoked.accepted, isTrue);
    expect(revoked.generation, 0);

    // Native bad_args -> typed exception, message untouched by the client.
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(
        code: 'bad_args',
        message: 'material is required and must be a well-formed binding payload',
      );
    });
    await expectLater(
      client.bindAgentMaterial(_material()),
      _runtimeException('bad_args'),
    );
    await expectLater(
      client.revokeAgentBinding(account: _owner),
      _runtimeException('bad_args'),
    );

    // Missing channel -> runtime_unavailable.
    messenger.setMockMethodCallHandler(channel, null);
    await expectLater(
      client.bindAgentMaterial(_material()),
      _runtimeException('runtime_unavailable'),
    );
    await expectLater(
      client.revokeAgentBinding(account: _owner),
      _runtimeException('runtime_unavailable'),
    );
  });

  test('client rejects malformed native receipts', () async {
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);

    Future<void> bindWith(Object? payload) async {
      messenger.setMockMethodCallHandler(channel, (call) async => payload);
      await expectLater(
        client.bindAgentMaterial(_material()),
        _formatException(),
        reason: 'payload=$payload',
      );
    }

    await bindWith(<String, Object?>{
      'accepted': true,
      'account': _owner,
      'generation': 1,
    });
    // A valid-shaped digest that does not match the material is rejected too.
    await bindWith(<String, Object?>{
      'accepted': true,
      'account': _owner,
      'generation': 1,
      'bindingDigest': _hex('a'),
    });
    await bindWith(<String, Object?>{
      'accepted': true,
      'account': 'p2',
      'generation': 1,
      'bindingDigest': _hex('a'),
    });
    await bindWith(<String, Object?>{
      'accepted': false,
      'account': _owner,
      'generation': 1,
    });
    await bindWith('ok');
    await bindWith(null);

    messenger.setMockMethodCallHandler(channel, (call) async => <String, Object?>{
      'accepted': true,
      'account': 'p2',
      'generation': 1,
    });
    await expectLater(
      client.revokeAgentBinding(account: _owner),
      _formatException(),
    );
  });

  test('invalid material fails with FormatException before any native call', () async {
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      return null;
    });
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);

    final invalidPreset = _material(
      preset: const OfficialAgentPresetRef(
        id: 'standard',
        interpolate: false,
        complete: true,
      ),
    );
    await expectLater(
      client.bindAgentMaterial(invalidPreset),
      _formatException(),
    );
    final retired = _material(
      binding: _binding(state: OfficialAgentBindingState.retired),
    );
    await expectLater(client.bindAgentMaterial(retired), _formatException());
    final interpolating = _material(
      preset: const OfficialAgentPresetRef(
        id: 'jingyu-persona',
        interpolate: true,
        complete: true,
      ),
    );
    await expectLater(
      client.bindAgentMaterial(interpolating),
      _formatException(),
    );
    expect(calls, 0);
  });

  // ------------------------------------------------------------------ security

  test('persona text and failures never leak through toString, errors or receipts', () async {
    final secretDigest = sha256.convert(utf8.encode(_secretMarker)).toString();
    final material = _material(
      binding: _binding(personaDigest: secretDigest),
      persona: OfficialAgentPersonaMaterial(
        version: 7,
        digest: secretDigest,
        prompt: _secretMarker,
      ),
    );
    expect(material.encode(), contains(_secretMarker));
    expect(material.toString(), isNot(contains(_secretMarker)));
    expect(material.persona.toString(), isNot(contains(_secretMarker)));
    expect(material.binding.toString(), isNot(contains(_secretMarker)));

    // Local validation errors name a field, never the persona or a raw value.
    final badPreset = _material(
      preset: const OfficialAgentPresetRef(
        id: 'standard',
        interpolate: false,
        complete: true,
      ),
      binding: _binding(personaDigest: secretDigest),
      persona: OfficialAgentPersonaMaterial(
        version: 7,
        digest: secretDigest,
        prompt: _secretMarker,
      ),
    );
    try {
      badPreset.encode();
      fail('expected FormatException');
    } on FormatException catch (error) {
      expect(error.message, isNot(contains(_secretMarker)));
      expect(error.message, isNot(contains('standard')));
    }

    // A native rejection carrying free-form text is still a strict receipt; the
    // client wrapper never puts material text into the receipt it returns.
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);
    final captured = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      captured.add(call.arguments);
      return <String, Object?>{
        'accepted': false,
        'account': _owner,
        'generation': 1,
        'reason': 'invalid_material',
      };
    });
    final rejected = await client.bindAgentMaterial(material);
    expect(rejected.accepted, isFalse);
    expect(rejected.reason, 'invalid_material');
    expect(rejected.bindingDigest, isNull);
    expect(rejected.toMap().values, isNot(contains(contains(_secretMarker))));
    expect(rejected.toString(), isNot(contains(_secretMarker)));
    // Only the channel argument carried the material; nothing else did.
    expect(captured.single, isA<Map>());
    final args = (captured.single! as Map).cast<String, Object?>();
    expect(args.keys.toList(), <String>['material']);

    // The encoded material JSON has exactly the DESIGN fields; no secret-derived
    // or environment-derived key is introduced.
    final encoded = (args['material']! as String);
    final wire = (jsonDecode(encoded) as Map).cast<String, Object?>();
    expect(wire.keys.toSet(), <String>{
      'schemaVersion',
      'account',
      'binding',
      'preset',
      'persona',
      'time',
      'memorySource',
    });
    expect(encoded, isNot(contains('token')));
    expect(encoded, isNot(contains('launch')));
    expect(encoded, isNot(contains('/data/')));
  });
}
