// R3/G3a PR2 integration tests: PR1 local material -> canonical core binding
// -> wire `OfficialAgentMaterial` -> runtime `bindAgentMaterial` /
// `revokeAgentBinding` through `OfficialRuntimeClient`.
//
// Fakes only: in-memory archive, fake shell model, fake runtime status and a
// mocked `jingyu/official_runtime` MethodChannel (or an injected invoker). No
// host HTTP, platform channel or real network. Persona text is synthetic.

import 'dart:convert';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_agent_binding_channel.dart';
import 'package:client_flutter/features/official_agent/official_agent_material_sync.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_provider.dart';
import 'package:client_flutter/features/official_agent/official_runtime_client.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/official_agent/official_web_models.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';

import 'ui_test.dart' show TestShellModel;

const String _owner = 'owner-1';
const String _aiA = 'ai-account-a';
const String _aiB = 'ai-account-b';
const String _sentinel = 'SYNC_PERSONA_SENTINEL_{{name}}';
const MethodChannel _channel = MethodChannel(OfficialRuntimeClient.channelName);

TestDefaultBinaryMessenger get _messenger =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

LocalPersonaSnapshot _persona({int version = 1, String? text}) =>
    LocalPersonaSnapshot.fromText(
      version: version,
      text: text ?? 'P0 核心：名字=小鲸；口癖=$_sentinel；{{name}} 保持原样',
    );

ShellOwnAiDirectState _ready({
  required String profileId,
  required int revision,
  required bool enabled,
  String? conversationId,
}) => ShellOwnAiDirectState(
  phase: ShellOwnAiDirectPhase.ready,
  profileId: profileId,
  revision: revision,
  enabled: enabled,
  conversationId: conversationId,
);

OfficialRuntimeStatus _runningStatus({
  String account = _owner,
  int generation = 9,
}) => OfficialRuntimeStatus.fromMap(<String, Object?>{
  'phase': 'running',
  'desiredEnabled': true,
  'account': account,
  'generation': generation,
  'activeGeneration': generation,
  'installedVersion': 'runtime-1',
  'baseUrl': null,
  'launchToken': null,
  'pageOpen': false,
  'pageTarget': null,
  'error': null,
  'exitEvidence': null,
  'stopTimedOut': false,
  'installProgress': null,
  'runningTasks': 0,
  'pendingApprovals': 0,
  'queuedTasks': 0,
  'updatedAtMs': 1000,
});

/// UI-only shell model with controllable account, own AIs, selection and
/// direct-consent states (same shape as the PR1 provider tests).
final class _SyncModel extends TestShellModel {
  _SyncModel({String? account = _owner}) {
    connectedAccountId = account;
  }

  List<ShellOwnedAi> aiAccounts = <ShellOwnedAi>[
    ShellOwnedAi(accountId: _aiA, displayName: '小鲸', disabled: false),
    ShellOwnedAi(accountId: _aiB, displayName: '小汐', disabled: false),
  ];
  final Map<String, ShellOwnAiDirectState> directStates =
      <String, ShellOwnAiDirectState>{};
  String? stickyConversation;
  String? stickyAiAccount;
  bool ownAiLoadedForTest = false;

  @override
  List<ShellOwnedAi> get ownAiAccounts => aiAccounts;

  @override
  bool get ownAiLoaded => ownAiLoadedForTest;

  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      directStates[aiAccountId] ?? const ShellOwnAiDirectState();

  @override
  String? stickyAiForConversation(String conversationId) =>
      conversationId == stickyConversation ? stickyAiAccount : null;

  void selectStickyAi(String? aiAccount, {String? conversation}) {
    stickyConversation = conversation ?? 'sticky-${aiAccount ?? 'none'}';
    stickyAiAccount = aiAccount;
    selectedConversationId = stickyConversation;
    notifyListeners();
  }

  void setDirectState(String aiAccount, ShellOwnAiDirectState state) {
    directStates[aiAccount] = state;
    notifyListeners();
  }
}

/// One PR1 service + PR2 sync + mocked runtime channel (or fake invoker).
class _SyncHarness {
  _SyncHarness({_SyncModel? model, int Function()? nowMs})
    : model = model ?? _SyncModel(),
      nowMs = nowMs ?? (() => 1797552000000);

  final _SyncModel model;
  final int Function() nowMs;
  final InMemoryLocalAgentMaterialPersistence persistence =
      InMemoryLocalAgentMaterialPersistence();
  final FakeClock clock = FakeClock(DateTime.utc(2026, 12, 18, 0, 30));
  late final OfficialLocalAgentService service = OfficialLocalAgentService(
    model: model,
    persistence: persistence,
    clock: clock,
  );

  OfficialRuntimeClient? client;
  OfficialAgentBindingSync? sync;
  bool _useInvoker = false;

  /// Raw MethodCalls seen by the mocked channel (real-client path).
  final List<MethodCall> calls = <MethodCall>[];

  /// Raw invocations seen by the fake invoker (`withInvoker` path).
  final List<Map<String, Object?>> invokerCalls = <Map<String, Object?>>[];

  /// Materials decoded from delivered `bindAgentMaterial` payloads.
  final List<OfficialAgentMaterial> materials = <OfficialAgentMaterial>[];

  /// Runtime generation echoed in default receipts (as the G1 run knows it).
  int runtimeGeneration = 9;

  Object? bindError;
  Object? revokeError;
  OfficialAgentBindingReceipt Function(OfficialAgentMaterial material)?
  bindResponder;
  OfficialAgentBindingReceipt Function(String account, String? aiId)?
  revokeResponder;

  /// When set, returned verbatim for a bind (to exercise malformed receipts).
  Map<String, Object?>? rawBindReply;

  Future<void> start({bool invoker = false}) async {
    _useInvoker = invoker;
    await service.initialize();
    await service.settle();
    if (invoker) {
      sync = OfficialAgentBindingSync.withInvoker(
        service: service,
        invoke: _invoke,
        nowMs: nowMs,
      );
    } else {
      client = OfficialRuntimeClient();
      _messenger.setMockMethodCallHandler(_channel, _handle);
      sync = OfficialAgentBindingSync(
        service: service,
        runtime: client!,
        nowMs: nowMs,
      );
    }
  }

  Future<void> dispose() async {
    if (!_useInvoker) _messenger.setMockMethodCallHandler(_channel, null);
    await client?.dispose();
    service.dispose();
  }

  Future<Object?> _invoke(String method, Map<String, Object?>? args) async {
    final map = <String, Object?>{...?args};
    invokerCalls.add(<String, Object?>{'method': method, 'args': map});
    if (method == 'bindAgentMaterial') {
      return _handleBind(map);
    }
    if (method == 'revokeAgentBinding') {
      return _handleRevoke(map);
    }
    return null;
  }

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call);
    final args = (call.arguments as Map).cast<String, Object?>();
    if (call.method == 'bindAgentMaterial') {
      return _handleBind(args);
    }
    if (call.method == 'revokeAgentBinding') {
      return _handleRevoke(args);
    }
    return null;
  }

  Future<Object?> _handleBind(Map<String, Object?> args) async {
    final material = OfficialAgentMaterial.decode(args['material']! as String);
    materials.add(material);
    final raw = rawBindReply;
    if (raw != null) return raw;
    final error = bindError;
    if (error != null) throw error;
    final responder = bindResponder;
    final receipt = responder != null
        ? responder(material)
        : OfficialAgentBindingReceipt(
            accepted: true,
            account: material.account,
            generation: runtimeGeneration,
            bindingDigest: material.binding.bindingDigest,
          );
    return _receiptMap(receipt);
  }

  Future<Object?> _handleRevoke(Map<String, Object?> args) async {
    final account = args['account'] as String;
    final aiId = args['aiId'] as String?;
    final error = revokeError;
    if (error != null) throw error;
    final responder = revokeResponder;
    final receipt = responder != null
        ? responder(account, aiId)
        : OfficialAgentBindingReceipt(
            accepted: true,
            account: account.trim(),
            generation: runtimeGeneration,
          );
    return _receiptMap(receipt);
  }

  Map<String, Object?> _receiptMap(OfficialAgentBindingReceipt receipt) =>
      <String, Object?>{
        'accepted': receipt.accepted,
        'account': receipt.account,
        'generation': receipt.generation,
        'bindingDigest': ?receipt.bindingDigest,
        'reason': ?receipt.reason,
      };
}

Future<LocalAgentProfile> _upsertProfile(
  _SyncHarness rig, {
  required String aiAccountId,
  String displayName = '小鲸',
  int version = 1,
  String? text,
  LocalModelScope? modelScope,
}) async {
  final profile = await rig.service.upsertLocalProfile(
    ownerAccountId: _owner,
    aiAccountId: aiAccountId,
    aiDisplayName: displayName,
    persona: _persona(version: version, text: text),
    modelScope: modelScope,
  );
  expect(profile, isNotNull);
  return profile!;
}

OfficialUiExpectation _resolveExpectation(
  _SyncHarness rig, {
  int runtimeGeneration = 9,
  String? sessionId,
}) {
  final expectation = rig.service.resolve(
    OfficialAgentBindingInput(
      model: rig.model,
      accountId: _owner,
      runtimeStatus: _runningStatus(generation: runtimeGeneration),
      sessionId: sessionId,
    ),
  );
  expect(expectation, isNotNull, reason: 'local material should resolve');
  return expectation!;
}

int _bindCount(_SyncHarness rig) =>
    rig.calls.where((call) => call.method == 'bindAgentMaterial').length;

int _revokeCount(_SyncHarness rig) =>
    rig.calls.where((call) => call.method == 'revokeAgentBinding').length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    _messenger.setMockMethodCallHandler(_channel, null);
  });

  // ------------------------------------------------------------------ build

  group('buildOfficialAgentMaterial', () {
    test('mints a canonical core binding and a double-decodable wire material', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      final profile = await _upsertProfile(rig, aiAccountId: _aiA);
      final expectation = _resolveExpectation(
        rig,
        runtimeGeneration: 9,
        sessionId: 'sess-1',
      );
      final localBinding = rig.service.activeBindingFor(_owner, _aiA)!;
      expect(expectation.authGeneration, localBinding.authGeneration);
      final snapshot = rig.service.captureRequest(
        requestId: 'req-build-1',
        aiAccountId: _aiA,
      )!;

      const nowMs = 1700000000000;
      final material = buildOfficialAgentMaterial(
        snapshot: snapshot,
        runtimeGeneration: 9,
        sessionId: 'sess-1',
        nowMs: nowMs,
      );

      expect(material.schemaVersion, 1);
      expect(material.account, _owner);
      final binding = material.binding;
      expect(binding.schemaVersion, 1);
      expect(binding.presetId, 'jingyu-persona');
      expect(binding.ownerAccountId, _owner);
      expect(binding.aiProfileId, profile.aiProfileId);
      expect(binding.aiAccountId, _aiA);
      expect(binding.aiDisplayName, '小鲸');
      expect(binding.sessionId, 'sess-1');
      expect(binding.runtimeGeneration, 9);
      expect(binding.conversationId, localBinding.evidence.conversationId);
      expect(binding.personaVersion, 1);
      expect(binding.personaDigest, profile.persona.digest);
      expect(binding.authGeneration, localBinding.authGeneration);
      expect(binding.state, OfficialAgentBindingState.active);
      expect(binding.createdAtMs, nowMs);
      expect(binding.updatedAtMs, nowMs);
      expect(
        binding.modelScope,
        const OfficialAgentModelScope(
          providers: <String>[],
          models: <String>[],
          restricted: true,
        ),
      );
      // The payload carries the core canonical digest, recomputed from the
      // canonical fields (not the PR1 local evidence digest, which has other
      // semantics; both are 64-char digests and are not compared for equality).
      expect(localBinding.bindingDigest, hasLength(64));
      expect(binding.bindingDigest, hasLength(64));
      final recomputed = AgentPresetBinding.computeDigest(
        sessionId: 'sess-1',
        runtimeGeneration: 9,
        ownerAccountId: _owner,
        aiProfileId: profile.aiProfileId,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        conversationId: localBinding.evidence.conversationId,
        personaVersion: 1,
        personaDigest: profile.persona.digest,
        authGeneration: localBinding.authGeneration,
        modelScope: const AgentModelScope(),
      );
      expect(binding.bindingDigest, recomputed);

      expect(
        material.preset,
        const OfficialAgentPresetRef(
          id: 'jingyu-persona',
          interpolate: false,
          complete: true,
        ),
      );
      // Braces in the persona text are carried verbatim; no interpolation.
      expect(material.persona.prompt, profile.persona.text);
      expect(material.persona.prompt, contains('{{name}}'));
      expect(material.persona.prompt, contains(_sentinel));
      expect(material.persona.version, binding.personaVersion);
      expect(material.persona.digest, binding.personaDigest);
      expect(material.time.snapshotId, snapshot.time.snapshotId);
      expect(material.time.authorizationSource, 'local_agent_binding');
      expect(material.time.authorizationVersion, binding.authGeneration);
      expect(material.memorySource.kind, OfficialAgentMemoryKind.none);
      expect(material.memorySource.revision, 0);

      // Wire JSON: core recomputes/validates its canonical digest, the wire
      // codec validates the delivery contract; both decoders agree.
      final encoded = material.encode();
      final wire = (jsonDecode(encoded) as Map).cast<String, Object?>();
      final coreBinding = AgentPresetBinding.fromJson(
        (wire['binding'] as Map).cast<String, Object?>(),
      );
      expect(coreBinding.toJson(), binding.toJson());
      expect(coreBinding.bindingDigest, binding.bindingDigest);
      final decoded = OfficialAgentMaterial.decode(encoded);
      expect(decoded.toJson(), material.toJson());
      expect(decoded.persona.prompt, profile.persona.text);
      expect(decoded.time.snapshotId, snapshot.time.snapshotId);

      // Persona text is internal: never printed by the models' toString.
      expect(material.toString(), isNot(contains(_sentinel)));
      expect(material.persona.toString(), isNot(contains(_sentinel)));
      expect(binding.toString(), isNot(contains(_sentinel)));
    });

    test('maps conversationId, profile/override model scope, session and recall memory source', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(
        rig,
        aiAccountId: _aiA,
        modelScope: LocalModelScope(
          providers: <String>['provider-x'],
          models: <String>['model-y'],
        ),
      );
      // Live direct consent gives this AI a host profile id and a conversation.
      rig.model.setDirectState(
        _aiA,
        _ready(
          profileId: 'profile-a',
          revision: 2,
          enabled: true,
          conversationId: 'conv-a',
        ),
      );
      final expectation = _resolveExpectation(rig, runtimeGeneration: 9);
      expect(expectation.aiId, 'profile-a');
      final snapshot = rig.service.captureRequest(
        requestId: 'req-2',
        aiAccountId: _aiA,
      )!;
      expect(snapshot.binding.evidence.conversationId, 'conv-a');
      expect(snapshot.time.scope, 'conv-a');

      const nowMs = 1700000001000;
      final material = buildOfficialAgentMaterial(
        snapshot: snapshot,
        runtimeGeneration: 9,
        sessionId: null,
        nowMs: nowMs,
      );
      expect(material.binding.aiProfileId, 'profile-a');
      expect(material.binding.conversationId, 'conv-a');
      expect(material.binding.sessionId, isNull);
      expect(
        material.binding.modelScope,
        const OfficialAgentModelScope(
          providers: <String>['provider-x'],
          models: <String>['model-y'],
          restricted: true,
        ),
      );
      expect(material.time.scope, 'conv-a');
      final wire = (jsonDecode(material.encode()) as Map).cast<String, Object?>();
      final wireBinding = (wire['binding'] as Map).cast<String, Object?>();
      expect(wireBinding['conversationId'], 'conv-a');
      expect(wireBinding.containsKey('sessionId'), isFalse);
      expect(wireBinding['modelScope'], <String, Object?>{
        'providers': <String>['provider-x'],
        'models': <String>['model-y'],
        'restricted': true,
      });
      expect(
        AgentPresetBinding.fromJson(wireBinding).conversationId,
        'conv-a',
      );

      // Explicit model-scope override wins over the profile's scope and changes
      // the canonical digest (modelScope is part of the binding digest).
      final overridden = buildOfficialAgentMaterial(
        snapshot: snapshot,
        runtimeGeneration: 9,
        nowMs: nowMs,
        modelScope: const OfficialAgentModelScope(
          providers: <String>['only-a'],
          models: <String>[],
          restricted: true,
        ),
      );
      expect(overridden.binding.modelScope.providers, <String>['only-a']);
      expect(overridden.binding.modelScope.models, isEmpty);
      expect(
        overridden.binding.bindingDigest,
        isNot(material.binding.bindingDigest),
      );
      expect(
        AgentPresetBinding.fromJson(
          (jsonDecode(overridden.encode()) as Map)['binding']
              .cast<String, Object?>(),
        ).modelScope.providers,
        <String>['only-a'],
      );

      // Memory source mapping: PR1 `none` -> revision 0; authorized recall
      // keeps its revision, and the payload never carries recall contents.
      final recallSnapshot = LocalAgentRequestSnapshot(
        profile: snapshot.profile,
        binding: snapshot.binding,
        time: snapshot.time,
        memorySource: LocalMemorySource.ownerRecallAuthorized(
          recallEnabled: true,
          recallRevision: 2,
        ),
      );
      final recall = buildOfficialAgentMaterial(
        snapshot: recallSnapshot,
        runtimeGeneration: 9,
        nowMs: nowMs,
      );
      expect(recall.memorySource.kind, OfficialAgentMemoryKind.ownerRecallAuthorized);
      expect(recall.memorySource.revision, 2);
      final recallWire = (jsonDecode(recall.encode()) as Map)
          .cast<String, Object?>();
      expect(recallWire['memorySource'], <String, Object?>{
        'kind': 'ownerRecallAuthorized',
        'revision': 2,
      });
      expect(material.memorySource.kind, OfficialAgentMemoryKind.none);
      expect(material.memorySource.revision, 0);
    });

    test('rejects inconsistent authorization evidence or scope and never echoes persona', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      _resolveExpectation(rig);
      final snapshot = rig.service.captureRequest(
        requestId: 'req-bad',
        aiAccountId: _aiA,
      )!;

      RequestTimeSnapshot timeWith({
        required int authorizationVersion,
        required String authorizationSource,
      }) => RequestTimeSnapshot.create(
        fixedAtUtc: DateTime.utc(2026, 12, 18, 0, 0, 0),
        inputs: RequestTimeInputs(
          scope: snapshot.time.scope,
          requestId: 'req-bad-time',
          ianaZone: 'Asia/Shanghai',
          utcOffsetMinutes: 480,
          authorizationVersion: authorizationVersion,
          authorizationSource: authorizationSource,
        ),
      );

      // Local authorization evidence must match the binding generation.
      final mismatched = LocalAgentRequestSnapshot(
        profile: snapshot.profile,
        binding: snapshot.binding,
        time: timeWith(
          authorizationVersion: snapshot.binding.authGeneration + 1,
          authorizationSource: 'local_agent_binding',
        ),
        memorySource: snapshot.memorySource,
      );
      Object? caught;
      try {
        buildOfficialAgentMaterial(
          snapshot: mismatched,
          runtimeGeneration: 9,
          nowMs: 1000,
        );
      } catch (error) {
        caught = error;
      }
      expect(caught, isA<FormatException>());
      expect(caught.toString(), isNot(contains(_sentinel)));
      expect(caught.toString(), isNot(contains('{{name}}')));

      // Only local_agent_binding is enforced; other sources pass through.
      final otherSource = LocalAgentRequestSnapshot(
        profile: snapshot.profile,
        binding: snapshot.binding,
        time: timeWith(
          authorizationVersion: 999,
          authorizationSource: 'legacy_source',
        ),
        memorySource: snapshot.memorySource,
      );
      final passedThrough = buildOfficialAgentMaterial(
        snapshot: otherSource,
        runtimeGeneration: 9,
        nowMs: 1000,
      );
      expect(passedThrough.time.authorizationSource, 'legacy_source');
      expect(passedThrough.time.authorizationVersion, 999);

      // Unrestricted scope is not deliverable (core requires restricted: true).
      expect(
        () => buildOfficialAgentMaterial(
          snapshot: snapshot,
          runtimeGeneration: 9,
          nowMs: 1000,
          modelScope: const OfficialAgentModelScope(
            providers: <String>[],
            models: <String>[],
            restricted: false,
          ),
        ),
        throwsA(isA<FormatException>()),
      );
      // Negative generations/timestamps fail closed before minting.
      expect(
        () => buildOfficialAgentMaterial(
          snapshot: snapshot,
          runtimeGeneration: -1,
          nowMs: 1000,
        ),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => buildOfficialAgentMaterial(
          snapshot: snapshot,
          runtimeGeneration: 0,
          nowMs: -1,
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });

  // ------------------------------------------------------------------ publish

  group('OfficialAgentBindingSync.publishForExpectation', () {
    test('delivers matching material with the default request id and returns the receipt', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(
        rig,
        aiAccountId: _aiA,
        text: 'P0 核心：$_sentinel；{{name}} 原样',
      );
      final expectation = _resolveExpectation(
        rig,
        runtimeGeneration: 9,
        sessionId: 'sess-1',
      );

      final receipt = await rig.sync!.publishForExpectation(expectation);

      expect(receipt, isNotNull);
      expect(receipt!.accepted, isTrue);
      expect(receipt.reason, isNull);
      expect(receipt.account, _owner);
      expect(receipt.generation, 9);
      expect(rig.calls.map((call) => call.method).toList(), <String>[
        'bindAgentMaterial',
      ]);
      final args = (rig.calls.single.arguments as Map).cast<String, Object?>();
      expect(args.keys.toList(), <String>['material']);
      final material = rig.materials.single;
      expect(material.account, _owner);
      expect(material.binding.ownerAccountId, _owner);
      expect(material.binding.authGeneration, expectation.authGeneration);
      expect(material.binding.personaVersion, expectation.personaVersion);
      expect(material.binding.runtimeGeneration, 9);
      expect(material.binding.sessionId, 'sess-1');
      expect(material.binding.state, OfficialAgentBindingState.active);
      expect(material.persona.prompt, contains(_sentinel));
      expect(material.persona.prompt, contains('{{name}}'));
      expect(material.time.requestId, 'dsh-open:${expectation.authGeneration}:9');
      expect(material.time.scope, 'dsh:${expectation.aiId}');
      expect(material.time.authorizationSource, 'local_agent_binding');
      expect(material.time.authorizationVersion, expectation.authGeneration);
      expect(receipt.bindingDigest, material.binding.bindingDigest);

      // The delivered JSON is accepted by both strict decoders.
      final wire = (jsonDecode(args['material']! as String) as Map)
          .cast<String, Object?>();
      final coreBinding = AgentPresetBinding.fromJson(
        (wire['binding'] as Map).cast<String, Object?>(),
      );
      expect(coreBinding.bindingDigest, material.binding.bindingDigest);
      expect(OfficialAgentMaterial.fromJson(wire).toJson(), material.toJson());
      expect(_revokeCount(rig), 0);
    });

    test('mismatched or placeholder expectations return null and send nothing', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      final expectation = _resolveExpectation(rig, runtimeGeneration: 9);
      expect(expectation.authGeneration, 1);

      OfficialUiExpectation withOverrides({
        String? accountId,
        String? aiId,
        int? authGeneration,
        int? personaVersion,
        String? bindingDigest,
        String? presetId,
      }) => OfficialUiExpectation(
        accountId: accountId ?? expectation.accountId,
        aiId: aiId ?? expectation.aiId,
        aiName: expectation.aiName,
        authGeneration: authGeneration ?? expectation.authGeneration,
        personaVersion: personaVersion ?? expectation.personaVersion,
        bindingDigest: bindingDigest ?? expectation.bindingDigest,
        runtimeGeneration: expectation.runtimeGeneration,
        sessionId: expectation.sessionId,
        expectedPresetId: presetId ?? expectation.expectedPresetId,
      );

      final staleCandidates = <String, OfficialUiExpectation>{
        // G2 placeholder: no real binding generation.
        'placeholder': OfficialUiExpectation(
          accountId: _owner,
          aiId: expectation.aiId,
          aiName: '小鲸',
        ),
        'future generation': withOverrides(authGeneration: 99),
        'wrong account': withOverrides(accountId: 'other-owner'),
        'wrong ai profile id': withOverrides(aiId: 'other-ai-profile'),
        'wrong persona version': withOverrides(personaVersion: 99),
        'wrong local evidence digest': withOverrides(
          bindingDigest: List<String>.filled(64, 'f').join(),
        ),
        'wrong preset': withOverrides(presetId: 'standard'),
      };
      for (final entry in staleCandidates.entries) {
        final receipt = await rig.sync!.publishForExpectation(entry.value);
        expect(
          receipt,
          isNull,
          reason: '${entry.key} must not publish',
        );
      }
      expect(rig.calls, isEmpty);
      expect(rig.materials, isEmpty);
    });

    test('persona change retires the old generation: old expectation is not sent, new one publishes', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(
        rig,
        aiAccountId: _aiA,
        version: 1,
        text: 'P0 v1 $_sentinel {{name}}',
      );
      final oldExpectation = _resolveExpectation(rig, runtimeGeneration: 9);
      final first = await rig.sync!.publishForExpectation(oldExpectation);
      expect(first?.accepted, isTrue);
      final firstMaterial = rig.materials.single;
      expect(firstMaterial.persona.prompt, contains('P0 v1'));
      expect(firstMaterial.binding.personaVersion, 1);

      // Offline persona update: PR1 retires generation 1 and mints a new one.
      final updated = await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(version: 2, text: 'P0 v2 $_sentinel {{name}}'),
      );
      expect(updated, isNotNull);
      expect(
        rig.service.bindingForGeneration(oldExpectation.authGeneration)!.isActive,
        isFalse,
      );

      final bindsBefore = _bindCount(rig);
      final stale = await rig.sync!.publishForExpectation(oldExpectation);
      expect(stale, isNull);
      expect(
        _bindCount(rig),
        bindsBefore,
        reason: 'the retired generation must never reach the runtime',
      );

      final newExpectation = _resolveExpectation(rig, runtimeGeneration: 9);
      expect(
        newExpectation.authGeneration,
        greaterThan(oldExpectation.authGeneration),
      );
      expect(newExpectation.personaVersion, 2);
      final second = await rig.sync!.publishForExpectation(newExpectation);
      expect(second, isNotNull);
      expect(second!.accepted, isTrue);
      final secondMaterial = rig.materials.last;
      expect(secondMaterial.persona.prompt, contains('P0 v2'));
      expect(secondMaterial.persona.prompt, contains('{{name}}'));
      expect(secondMaterial.binding.authGeneration, newExpectation.authGeneration);
      expect(secondMaterial.binding.personaVersion, 2);
      expect(
        secondMaterial.binding.bindingDigest,
        isNot(firstMaterial.binding.bindingDigest),
      );
      expect(second.bindingDigest, secondMaterial.binding.bindingDigest);
    });

    test('reconnect with the same requestId reuses the T1 snapshot and sends identical material', () async {
      int now = 1797552000000;
      final rig = _SyncHarness(nowMs: () => now);
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      final expectation = _resolveExpectation(
        rig,
        runtimeGeneration: 9,
        sessionId: 'sess-1',
      );

      final first = await rig.sync!.publishForExpectation(expectation);
      expect(first?.accepted, isTrue);
      final firstMaterial = rig.materials.single;

      // Retry/reconnect: the wall clock moved, but the same expectation and
      // default requestId reuse the T1 snapshot and the ledger binding time.
      now += 600000;
      final retry = await rig.sync!.publishForExpectation(expectation);
      expect(retry?.accepted, isTrue);
      expect(rig.materials, hasLength(2));
      final retryMaterial = rig.materials.last;
      expect(retryMaterial.time.snapshotId, firstMaterial.time.snapshotId);
      expect(retryMaterial.time.fixedAtMs, firstMaterial.time.fixedAtMs);
      expect(
        retryMaterial.time.requestId,
        'dsh-open:${expectation.authGeneration}:9',
      );
      expect(retryMaterial.binding.bindingDigest, firstMaterial.binding.bindingDigest);
      expect(retryMaterial.toJson(), firstMaterial.toJson());
      expect(
        (rig.calls.last.arguments as Map)['material'],
        (rig.calls.first.arguments as Map)['material'],
        reason: 'a retry of the same binding is byte-identical',
      );

      // After a runtime restart the local authGeneration is unchanged, but the
      // material carries the new runtimeGeneration and a fresh request id.
      final reconnected = _resolveExpectation(
        rig,
        runtimeGeneration: 10,
        sessionId: 'sess-1',
      );
      expect(reconnected.authGeneration, expectation.authGeneration);
      final afterRestart = await rig.sync!.publishForExpectation(reconnected);
      expect(afterRestart?.accepted, isTrue);
      final restartMaterial = rig.materials.last;
      expect(restartMaterial.binding.authGeneration, expectation.authGeneration);
      expect(restartMaterial.binding.runtimeGeneration, 10);
      expect(
        restartMaterial.time.requestId,
        'dsh-open:${expectation.authGeneration}:10',
      );
      expect(
        restartMaterial.time.snapshotId,
        isNot(firstMaterial.time.snapshotId),
      );
      expect(
        restartMaterial.binding.bindingDigest,
        isNot(firstMaterial.binding.bindingDigest),
      );

      // An explicit requestId overrides the default and is idempotent per
      // (scope, requestId); a different requestId captures a fresh instant.
      final explicit1 = await rig.sync!.publishForExpectation(
        reconnected,
        requestId: 'retry-explicit',
      );
      final explicit2 = await rig.sync!.publishForExpectation(
        reconnected,
        requestId: 'retry-explicit',
      );
      expect(explicit1?.accepted, isTrue);
      expect(explicit2?.accepted, isTrue);
      final explicitMaterials = rig.materials.sublist(rig.materials.length - 2);
      expect(
        explicitMaterials[1].time.snapshotId,
        explicitMaterials[0].time.snapshotId,
      );
      expect(explicitMaterials[0].time.requestId, 'retry-explicit');
      expect(
        explicitMaterials[0].time.snapshotId,
        isNot(restartMaterial.time.snapshotId),
      );

      final another = await rig.sync!.publishForExpectation(
        reconnected,
        requestId: 'retry-other',
      );
      expect(another?.accepted, isTrue);
      expect(
        rig.materials.last.time.snapshotId,
        isNot(explicitMaterials[0].time.snapshotId),
      );
      expect(rig.materials.last.time.requestId, 'retry-other');
    });

    test('a null runtimeGeneration publishes as generation 0 with the ...:0 request id', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      final expectation = rig.service.resolve(
        OfficialAgentBindingInput(
          model: rig.model,
          accountId: _owner,
          runtimeStatus: null,
          sessionId: null,
        ),
      );
      expect(expectation, isNotNull);
      expect(expectation!.runtimeGeneration, isNull);

      final receipt = await rig.sync!.publishForExpectation(expectation);
      expect(receipt?.accepted, isTrue);
      final material = rig.materials.single;
      expect(material.binding.runtimeGeneration, 0);
      expect(
        material.time.requestId,
        'dsh-open:${expectation.authGeneration}:0',
      );
    });

    test('dual AI payloads stay isolated and revoke targets the requested AI', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(
        rig,
        aiAccountId: _aiA,
        displayName: '小鲸',
        text: 'P0 A $_sentinel {{name}}',
      );
      final expA = _resolveExpectation(rig, runtimeGeneration: 9);
      expect(expA.aiId, LocalAgentProfile.localProfileIdFor(_owner, _aiA));
      final receiptA = await rig.sync!.publishForExpectation(expA);
      expect(receiptA?.accepted, isTrue);
      final materialA = rig.materials.last;

      // Select B (sticky conversation) and bind it; A stays active.
      rig.model.selectStickyAi(_aiB, conversation: 'conv-b');
      await _upsertProfile(
        rig,
        aiAccountId: _aiB,
        displayName: '小汐',
        text: 'P0 B $_sentinel {{name}}',
      );
      final expB = _resolveExpectation(rig, runtimeGeneration: 9);
      expect(expB.aiId, LocalAgentProfile.localProfileIdFor(_owner, _aiB));
      expect(expB.authGeneration, greaterThan(expA.authGeneration));
      final receiptB = await rig.sync!.publishForExpectation(expB);
      expect(receiptB?.accepted, isTrue);
      final materialB = rig.materials.last;

      expect(materialA.binding.aiAccountId, _aiA);
      expect(materialB.binding.aiAccountId, _aiB);
      expect(materialB.binding.aiProfileId, isNot(materialA.binding.aiProfileId));
      expect(
        materialB.binding.bindingDigest,
        isNot(materialA.binding.bindingDigest),
      );
      expect(
        materialB.binding.authGeneration,
        isNot(materialA.binding.authGeneration),
      );
      expect(materialA.persona.prompt, 'P0 A $_sentinel {{name}}');
      expect(materialB.persona.prompt, 'P0 B $_sentinel {{name}}');
      expect(materialA.persona.prompt, isNot(contains('P0 B')));
      expect(materialB.persona.prompt, isNot(contains('P0 A')));
      // Both AIs remain active locally (switching selection does not retire the
      // other); publishing A again still yields A's payload only.
      final againA = await rig.sync!.publishForExpectation(expA);
      expect(againA?.accepted, isTrue);
      expect(rig.materials.last.binding.aiAccountId, _aiA);
      expect(rig.materials.last.persona.prompt, 'P0 A $_sentinel {{name}}');
      expect(rig.materials.last.binding.bindingDigest, materialA.binding.bindingDigest);
      final againB = await rig.sync!.publishForExpectation(expB);
      expect(againB?.accepted, isTrue);
      expect(rig.materials.last.binding.aiAccountId, _aiB);

      // Revoke A by its profile id; B is untouched.
      final revokeA = await rig.sync!.revoke(account: _owner, aiId: expA.aiId);
      expect(revokeA?.accepted, isTrue);
      expect(rig.calls.last.method, 'revokeAgentBinding');
      expect(
        (rig.calls.last.arguments as Map).cast<String, Object?>(),
        <String, Object?>{'account': _owner, 'aiId': expA.aiId},
      );
      final stillB = await rig.sync!.publishForExpectation(expB);
      expect(stillB?.accepted, isTrue);
      expect(rig.materials.last.binding.aiAccountId, _aiB);
    });

    test('rejections and transport failures never pretend success', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      final expectation = _resolveExpectation(rig);

      // Native semantic rejection: accepted=false, stale_generation.
      rig.bindResponder = (material) => OfficialAgentBindingReceipt(
        accepted: false,
        account: material.account,
        generation: 9,
        reason: OfficialAgentBindingReason.staleGeneration,
      );
      final stale = await rig.sync!.publishForExpectation(expectation);
      expect(stale, isNotNull);
      expect(stale!.accepted, isFalse);
      expect(stale.reason, 'stale_generation');
      expect(stale.bindingDigest, isNull);

      // Native rejection without a driver: runtime_unavailable.
      rig.bindResponder = (material) => OfficialAgentBindingReceipt(
        accepted: false,
        account: material.account,
        generation: 9,
        reason: OfficialAgentBindingReason.runtimeUnavailable,
      );
      final unavailable = await rig.sync!.publishForExpectation(expectation);
      expect(unavailable?.accepted, isFalse);
      expect(unavailable?.reason, 'runtime_unavailable');

      // PlatformException on the channel -> typed exception in the client,
      // reported as a rejected receipt (never thrown, never success).
      rig.bindResponder = null;
      rig.bindError = PlatformException(
        code: 'runtime_unavailable',
        message: 'bridge gone /data/secret token=abc',
      );
      final transport = await rig.sync!.publishForExpectation(expectation);
      expect(transport, isNotNull);
      expect(transport!.accepted, isFalse);
      expect(transport.bindingDigest, isNull);
      expect(transport.reason, 'runtime_unavailable');
      expect(transport.account, _owner);
      expect(transport.toString(), isNot(contains('bridge gone')));
      expect(transport.toString(), isNot(contains('token=')));

      // A native bad_args error is normalized to a stable reason code and is
      // still not a success.
      rig.bindError = PlatformException(
        code: 'bad_args',
        message: 'material is malformed',
      );
      final badArgs = await rig.sync!.publishForExpectation(expectation);
      expect(badArgs?.accepted, isFalse);
      expect(badArgs?.reason, 'runtime_unavailable');
      expect(badArgs.toString(), isNot(contains('material is malformed')));

      // A malformed native "accepted" reply (missing digest) is not accepted:
      // the receipt cannot be verified, so it is reported as a rejection and
      // nothing is recorded as published.
      rig.bindError = null;
      rig.rawBindReply = <String, Object?>{
        'accepted': true,
        'account': _owner,
        'generation': 9,
      };
      final malformed = await rig.sync!.publishForExpectation(expectation);
      expect(malformed, isNotNull);
      expect(malformed!.accepted, isFalse);
      expect(malformed.reason, 'invalid_material');
      expect(malformed.bindingDigest, isNull);
      rig.rawBindReply = null;

      // A valid-shaped but mismatched bindingDigest in an "accepted" reply is
      // rejected the same way (never success, never recorded).
      rig.rawBindReply = <String, Object?>{
        'accepted': true,
        'account': _owner,
        'generation': 9,
        'bindingDigest': List<String>.filled(64, 'a').join(),
      };
      final wrongDigest = await rig.sync!.publishForExpectation(expectation);
      expect(wrongDigest, isNotNull);
      expect(wrongDigest!.accepted, isFalse);
      expect(wrongDigest.reason, 'invalid_material');
      rig.rawBindReply = null;

      // Missing channel: OfficialRuntimeException -> rejected receipt.
      _messenger.setMockMethodCallHandler(_channel, null);
      final missing = await rig.sync!.publishForExpectation(expectation);
      expect(missing, isNotNull);
      expect(missing!.accepted, isFalse);
      expect(missing.reason, 'runtime_unavailable');
      expect(missing.bindingDigest, isNull);

      // None of the failures recorded a published binding, so revokeIfChanged
      // does not issue a spurious revoke.
      final revokesBefore = _revokeCount(rig);
      await rig.sync!.revokeIfChanged(expectation);
      expect(_revokeCount(rig), revokesBefore);
    });

    test('withInvoker wiring delivers through the binding channel and maps invoker failures', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start(invoker: true);
      await _upsertProfile(rig, aiAccountId: _aiA);
      final expectation = _resolveExpectation(rig);

      final ok = await rig.sync!.publishForExpectation(expectation);
      expect(ok?.accepted, isTrue);
      expect(ok?.bindingDigest, rig.materials.single.binding.bindingDigest);
      expect(rig.invokerCalls.single['method'], 'bindAgentMaterial');
      final args = rig.invokerCalls.single['args']! as Map<String, Object?>;
      expect(args.keys.toList(), <String>['material']);
      expect((jsonDecode(args['material']! as String) as Map)['account'], _owner);

      // A typed transport error and an unexpected error are both reported as
      // rejected receipts without escaping to the caller.
      rig.bindError = const OfficialRuntimeException(
        'runtime_unavailable',
        'invoker offline',
      );
      final typed = await rig.sync!.publishForExpectation(expectation);
      expect(typed?.accepted, isFalse);
      expect(typed?.reason, 'runtime_unavailable');
      expect(typed.toString(), isNot(contains('invoker offline')));

      rig.bindError = StateError('boom');
      final generic = await rig.sync!.publishForExpectation(expectation);
      expect(generic?.accepted, isFalse);
      expect(generic?.reason, 'runtime_unavailable');

      rig.bindError = null;
      final revoked = await rig.sync!.revoke(account: _owner);
      expect(revoked?.accepted, isTrue);
      expect(rig.invokerCalls.last['method'], 'revokeAgentBinding');
      final revokeArgs = rig.invokerCalls.last['args']! as Map<String, Object?>;
      expect(revokeArgs, <String, Object?>{'account': _owner});
    });
  });

  // ------------------------------------------------------------------ revoke

  group('revocation and change-triggered withdrawal', () {
    test('revokeAgentBinding is called with the requested account/AI and failures are honest', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      final expectation = _resolveExpectation(rig);

      // Local revocation (PR1) retires the binding; the old expectation is not
      // sent anymore.
      final published = await rig.sync!.publishForExpectation(expectation);
      expect(published?.accepted, isTrue);
      await rig.service.setLocalGrant(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        enabled: false,
      );
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);
      final bindsBefore = _bindCount(rig);
      final stale = await rig.sync!.publishForExpectation(expectation);
      expect(stale, isNull);
      expect(_bindCount(rig), bindsBefore);

      // Runtime withdrawal for that AI: aiId key present.
      final revokedAi = await rig.sync!.revoke(
        account: _owner,
        aiId: expectation.aiId,
      );
      expect(revokedAi?.accepted, isTrue);
      expect(rig.calls.last.method, 'revokeAgentBinding');
      expect(
        (rig.calls.last.arguments as Map).cast<String, Object?>(),
        <String, Object?>{'account': _owner, 'aiId': expectation.aiId},
      );

      // Account-wide withdrawal: aiId key omitted.
      final revokedAll = await rig.sync!.revoke(account: _owner);
      expect(revokedAll?.accepted, isTrue);
      expect(
        (rig.calls.last.arguments as Map).cast<String, Object?>(),
        <String, Object?>{'account': _owner},
      );

      // Channel failure: rejected receipt, nothing thrown.
      rig.revokeError = PlatformException(
        code: 'runtime_unavailable',
        message: 'bridge gone',
      );
      final failed = await rig.sync!.revoke(account: _owner);
      expect(failed, isNotNull);
      expect(failed!.accepted, isFalse);
      expect(failed.reason, 'runtime_unavailable');
      expect(failed.toString(), isNot(contains('bridge gone')));

      // Re-granting locally allocates a new generation; the new expectation
      // publishes again, never the revoked one.
      rig.revokeError = null;
      await rig.service.setLocalGrant(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        enabled: true,
      );
      final regranted = _resolveExpectation(rig);
      expect(
        regranted.authGeneration,
        greaterThan(expectation.authGeneration),
      );
      final fresh = await rig.sync!.publishForExpectation(regranted);
      expect(fresh?.accepted, isTrue);
      expect(rig.materials.last.binding.authGeneration, regranted.authGeneration);
    });

    test('revokeIfChanged withdraws only obsolete material and handles logout/account switch', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      final expectation = _resolveExpectation(rig, runtimeGeneration: 9);

      // Nothing published yet: no-op.
      await rig.sync!.revokeIfChanged(expectation);
      expect(rig.calls, isEmpty);

      final first = await rig.sync!.publishForExpectation(expectation);
      expect(first?.accepted, isTrue);
      expect(_bindCount(rig), 1);
      expect(_revokeCount(rig), 0);

      // Unchanged expectation: still a no-op.
      await rig.sync!.revokeIfChanged(expectation);
      expect(_revokeCount(rig), 0);

      // Persona change -> new generation; revokeIfChanged withdraws the
      // previously published binding of that AI.
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(version: 2, text: 'P0 v2 $_sentinel {{name}}'),
      );
      final changed = _resolveExpectation(rig, runtimeGeneration: 9);
      expect(changed.authGeneration, greaterThan(expectation.authGeneration));
      await rig.sync!.revokeIfChanged(changed);
      expect(_revokeCount(rig), 1);
      expect(
        (rig.calls.last.arguments as Map).cast<String, Object?>(),
        <String, Object?>{'account': _owner, 'aiId': expectation.aiId},
      );
      // Repeated call is idempotent (the published record was cleared).
      await rig.sync!.revokeIfChanged(changed);
      expect(_revokeCount(rig), 1);

      // The new generation publishes normally; a local account revocation
      // (logout/revoke) is followed by a runtime withdrawal via revokeIfChanged.
      final republished = await rig.sync!.publishForExpectation(changed);
      expect(republished?.accepted, isTrue);
      expect(_bindCount(rig), 2);
      await rig.service.revokeLocalAccount(_owner);
      await rig.sync!.revokeIfChanged(null);
      expect(_revokeCount(rig), 2);
      expect(
        (rig.calls.last.arguments as Map).cast<String, Object?>(),
        <String, Object?>{'account': _owner, 'aiId': changed.aiId},
      );
      final afterLogout = await rig.sync!.publishForExpectation(changed);
      expect(afterLogout, isNull);
      expect(_bindCount(rig), 2);

      // Account switch: the published binding of the old owner is withdrawn
      // when the expectation now belongs to the new owner.
      final newModel = _SyncModel(account: 'owner-2');
      final other = _SyncHarness(model: newModel);
      addTearDown(other.dispose);
      await other.start();
      await other.service.upsertLocalProfile(
        ownerAccountId: 'owner-2',
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
      );
      final newOwnerExpectation = other.service.resolve(
        OfficialAgentBindingInput(
          model: newModel,
          accountId: 'owner-2',
          runtimeStatus: _runningStatus(account: 'owner-2', generation: 9),
          sessionId: null,
        ),
      )!;
      await other.sync!.revokeIfChanged(newOwnerExpectation);
      expect(_revokeCount(other), 0);
      final publishedOther = await other.sync!.publishForExpectation(
        newOwnerExpectation,
      );
      expect(publishedOther?.accepted, isTrue);
      expect(_bindCount(other), 1);
      // Switching to an owner that has no published binding withdraws old owner.
      final switched = OfficialUiExpectation(
        accountId: 'owner-3',
        aiId: newOwnerExpectation.aiId,
        aiName: '小鲸',
        authGeneration: newOwnerExpectation.authGeneration,
        personaVersion: newOwnerExpectation.personaVersion,
        bindingDigest: newOwnerExpectation.bindingDigest,
        runtimeGeneration: 9,
      );
      await other.sync!.revokeIfChanged(switched);
      expect(_revokeCount(other), 1);
      expect(
        (other.calls.last.arguments as Map).cast<String, Object?>(),
        <String, Object?>{
          'account': 'owner-2',
          'aiId': newOwnerExpectation.aiId,
        },
      );
    });

    test('multi-AI published bindings: switching does not retire the other; revoking A while the expectation still names B withdraws only A', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      await _upsertProfile(rig, aiAccountId: _aiB, displayName: '小汐');

      // A published, then the user closes the page and opens B.
      rig.model.selectStickyAi(_aiA, conversation: 'conv-a');
      final expA = _resolveExpectation(rig);
      expect((await rig.sync!.publishForExpectation(expA))?.accepted, isTrue);
      rig.model.selectStickyAi(_aiB, conversation: 'conv-b');
      final expB = _resolveExpectation(rig);
      expect((await rig.sync!.publishForExpectation(expB))?.accepted, isTrue);
      expect(_bindCount(rig), 2);
      expect(expB.aiId, isNot(expA.aiId));

      // Both A and B are current active local bindings: reconciling against
      // B's expectation keeps A (an owner may hold several AIs at once).
      await rig.sync!.revokeIfChanged(expB);
      expect(_revokeCount(rig), 0);

      // A's grant is revoked while the expectation still names B (entry's
      // expectation does not change). The diff must withdraw A's old runtime
      // binding and must not touch B.
      await rig.service.setLocalGrant(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        enabled: false,
      );
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);
      await rig.sync!.revokeIfChanged(expB);
      expect(_revokeCount(rig), 1);
      expect(
        (rig.calls.last.arguments as Map).cast<String, Object?>(),
        <String, Object?>{'account': _owner, 'aiId': expA.aiId},
      );
      // B is still active and matching: repeated reconcile is a no-op.
      await rig.sync!.revokeIfChanged(expB);
      expect(_revokeCount(rig), 1);

      // Now revoke B: only B is withdrawn, and A is never re-revoked.
      await rig.service.setLocalGrant(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        enabled: false,
      );
      await rig.sync!.revokeIfChanged(expB);
      expect(_revokeCount(rig), 2);
      expect(
        (rig.calls.last.arguments as Map).cast<String, Object?>(),
        <String, Object?>{'account': _owner, 'aiId': expB.aiId},
      );
    });

    test('a rejected or throwing revoke keeps the record pending; the next revokeIfChanged/revoke retries without any new change', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      final expOld = _resolveExpectation(rig);
      expect((await rig.sync!.publishForExpectation(expOld))?.accepted, isTrue);

      // Change persona -> old generation obsolete, new expectation.
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(version: 2, text: 'P0 v2 $_sentinel {{name}}'),
      );
      final expNew = _resolveExpectation(rig);
      expect(expNew.authGeneration, greaterThan(expOld.authGeneration));

      // Driver rejects the revoke (accepted=false): record stays pending.
      rig.revokeResponder = (account, aiId) => OfficialAgentBindingReceipt(
        accepted: false,
        account: account,
        generation: 9,
        reason: OfficialAgentBindingReason.runtimeUnavailable,
      );
      await rig.sync!.revokeIfChanged(expNew);
      expect(_revokeCount(rig), 1);
      expect(
        (rig.calls.last.arguments as Map).cast<String, Object?>(),
        <String, Object?>{'account': _owner, 'aiId': expOld.aiId},
      );

      // Same (unchanged) expectation again: retried, still rejected.
      await rig.sync!.revokeIfChanged(expNew);
      expect(_revokeCount(rig), 2);

      // Driver throws a platform error: mapped to a rejected receipt, kept pending.
      rig.revokeResponder = null;
      rig.revokeError = PlatformException(
        code: 'runtime_unavailable',
        message: 'driver lost',
      );
      await rig.sync!.revokeIfChanged(expNew);
      expect(_revokeCount(rig), 3);
      final failedReceipt = await rig.sync!.revoke(
        account: _owner,
        aiId: expOld.aiId,
      );
      expect(failedReceipt, isNotNull);
      expect(failedReceipt!.accepted, isFalse);
      expect(failedReceipt.reason, 'runtime_unavailable');
      expect(failedReceipt.toString(), isNot(contains('driver lost')));
      expect(_revokeCount(rig), 4);

      // Driver accepts again: only now is the record removed; further
      // reconciles are no-ops.
      rig.revokeError = null;
      rig.revokeResponder = null;
      await rig.sync!.revokeIfChanged(expNew);
      expect(_revokeCount(rig), 5);
      await rig.sync!.revokeIfChanged(expNew);
      expect(_revokeCount(rig), 5);

      // New generation still publishes and is not mistaken for the pending old one.
      final fresh = await rig.sync!.publishForExpectation(expNew);
      expect(fresh?.accepted, isTrue);
    });

    test('an explicit revoke that fails stays pending and is retried by revokeIfChanged even when the expectation still matches', () async {
      final rig = _SyncHarness();
      addTearDown(rig.dispose);
      await rig.start();
      await _upsertProfile(rig, aiAccountId: _aiA);
      final exp = _resolveExpectation(rig);
      expect((await rig.sync!.publishForExpectation(exp))?.accepted, isTrue);

      rig.revokeResponder = (account, aiId) => OfficialAgentBindingReceipt(
        accepted: false,
        account: account,
        generation: 9,
        reason: OfficialAgentBindingReason.runtimeUnavailable,
      );
      final failed = await rig.sync!.revoke(account: _owner, aiId: exp.aiId);
      expect(failed?.accepted, isFalse);
      expect(_revokeCount(rig), 1);

      // The expectation still matches the local binding, but the failed
      // explicit withdrawal is pending, so it is retried (and succeeds).
      rig.revokeResponder = null;
      await rig.sync!.revokeIfChanged(exp);
      expect(_revokeCount(rig), 2);
      expect(rig.calls.last.method, 'revokeAgentBinding');
      // Accepted revoke removed the record; next reconcile is a no-op.
      await rig.sync!.revokeIfChanged(exp);
      expect(_revokeCount(rig), 2);

      // And republishing the still-active binding works again.
      final again = await rig.sync!.publishForExpectation(exp);
      expect(again?.accepted, isTrue);
      expect(_bindCount(rig), 2);
    });
  });
}
