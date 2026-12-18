// R3/G3a local material provider tests: offline profile -> select AI -> read
// persona -> binding, dual-AI isolation, persona/authorization changes,
// revocation, request-time + memory source, account switch, real
// `bindingProvider` wiring into `OfficialAgentController` and persistence.
//
// Fake model + fake source + fake G1 runtime + in-memory persistence only: no
// host HTTP, platform channel or real network.

import 'dart:convert';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_provider.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart' show ClientPersistence;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';

import 'official_web_screen_test.dart'
    show FakeOfficialRuntime, ManualScheduler, fakeRuntimeStatus;
import 'ui_test.dart' show TestShellModel;

const String _owner = 'owner-1';
const String _aiA = 'ai-account-a';
const String _aiB = 'ai-account-b';
const String _sentinel = 'PROVIDER_PERSONA_SENTINEL_{{name}}';

LocalPersonaSnapshot _persona({int version = 1, String? text}) =>
    LocalPersonaSnapshot.fromText(
      version: version,
      text: text ?? 'P0 核心：名字=小鲸；口癖=$_sentinel',
    );

ShellOwnedAi _owned(String account, String name) =>
    ShellOwnedAi(accountId: account, displayName: name, disabled: false);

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

/// UI-only shell model with controllable account, own AIs, selection and
/// direct-consent states.
class ProviderModel extends TestShellModel {
  ProviderModel({String? account = _owner}) {
    connectedAccountId = account;
  }

  List<ShellOwnedAi> aiAccounts = <ShellOwnedAi>[
    _owned(_aiA, '小鲸'),
    _owned(_aiB, '小汐'),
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

  void selectConversationForTest(String? id) {
    selectedConversationId = id;
    notifyListeners();
  }

  void switchAccount(String? account) {
    connectedAccountId = account;
    notifyListeners();
  }

  void setDirectState(String aiAccount, ShellOwnAiDirectState state) {
    directStates[aiAccount] = state;
    notifyListeners();
  }
}

class FakeLocalAgentSource implements LocalAgentSource {
  final Map<String, LocalAgentPersonaDraft> cached =
      <String, LocalAgentPersonaDraft>{};
  final Map<String, LocalAgentHostMaterial> host =
      <String, LocalAgentHostMaterial>{};
  final List<String> cachedReads = <String>[];
  final List<String> hostReads = <String>[];
  Object? hostError;

  @override
  Future<LocalAgentPersonaDraft?> readCachedPersona(String aiAccountId) async {
    cachedReads.add(aiAccountId);
    return cached[aiAccountId];
  }

  @override
  Future<LocalAgentHostMaterial?> readHostMaterial({
    required String ownerAccountId,
    required String aiAccountId,
    String? knownProfileId,
  }) async {
    hostReads.add(aiAccountId);
    final error = hostError;
    if (error != null) throw error;
    return host[aiAccountId];
  }
}

/// One service + model + fake runtime + controller wiring.
class ServiceRig {
  ServiceRig({
    ProviderModel? model,
    InMemoryLocalAgentMaterialPersistence? persistence,
    this.sessionId,
    bool withController = true,
  }) : model = model ?? ProviderModel(),
       persistence = persistence ?? InMemoryLocalAgentMaterialPersistence(),
       source = FakeLocalAgentSource() {
    runtime.emit(
      fakeRuntimeStatus(phase: 'running', account: 'owner-1', generation: 9),
    );
    service = OfficialLocalAgentService(
      model: this.model,
      persistence: this.persistence,
      source: source,
      clock: FakeClock(DateTime.utc(2026, 12, 18, 0, 30)),
    );
    if (withController) {
      entry = OfficialAgentController(
        model: this.model,
        runtime: runtime,
        scheduler: ManualScheduler(),
        sessionId: sessionId,
        bindingProvider: service.resolve,
        bindingListenable: service,
      );
    }
  }

  final ProviderModel model;
  final InMemoryLocalAgentMaterialPersistence persistence;
  final FakeLocalAgentSource source;
  final String? sessionId;
  final FakeOfficialRuntime runtime = FakeOfficialRuntime();
  late final OfficialLocalAgentService service;
  OfficialAgentController? entry;

  Future<void> initialize() async {
    await service.initialize();
    await service.settle();
    await entry?.initialize();
  }

  Future<void> dispose() async {
    entry?.dispose();
    service.dispose();
    await runtime.close();
  }
}

class _MemoryClientPersistence implements ClientPersistence {
  _MemoryClientPersistence([Map<String, Object?>? initial])
    : _data = initial == null
          ? null
          : (jsonDecode(jsonEncode(initial)) as Map).cast<String, Object?>();

  Map<String, Object?>? _data;

  @override
  Future<Map<String, Object?>?> read() async => _data == null
      ? null
      : (jsonDecode(jsonEncode(_data)) as Map).cast<String, Object?>();

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    _data = (jsonDecode(jsonEncode(snapshot)) as Map).cast<String, Object?>();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('offline profile -> select AI -> read persona -> binding', () {
    test('offline archive produces a real expectation + request time snapshot without any host call', () async {
      final rig = ServiceRig(model: ProviderModel()..aiAccounts = [_owned(_aiA, '小鲸')]);
      addTearDown(rig.dispose);
      await rig.initialize();

      final persona = _persona(version: 1);
      final profile = await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: persona,
      );
      expect(profile, isNotNull);
      expect(profile!.hasLocalProfileId, isTrue);
      expect(profile.presetId, 'jingyu-persona');
      expect(rig.source.hostReads, isEmpty);
      expect(rig.source.cachedReads, [_aiA]);

      final OfficialUiExpectation? expectation = rig.entry!.currentExpectation;
      expect(expectation, isNotNull);
      expect(expectation!.accountId, _owner);
      expect(expectation.aiId, profile.aiProfileId);
      expect(expectation.aiName, '小鲸');
      expect(expectation.authGeneration, 1);
      expect(expectation.personaVersion, 1);
      expect(expectation.bindingDigest, hasLength(64));
      expect(expectation.expectedPresetId, 'jingyu-persona');
      expect(expectation.runtimeGeneration, 9);
      expect(expectation.sessionId, isNull);
      expect(expectation.expectedBoundary, 0);

      // No persona text in expectation/log-safe strings.
      expect(expectation.toString(), isNot(contains(_sentinel)));
      expect(rig.entry!.errorMessage, isNull);

      // The local profile + binding survive as ledger state.
      final binding = rig.service.activeBindingFor(_owner, _aiA)!;
      expect(binding.authGeneration, 1);
      expect(binding.personaDigest, persona.digest);
      expect(binding.bindingDigest, expectation.bindingDigest);
      expect(binding.evidence.grantEnabled, isTrue);
      expect(binding.evidence.grantRevision, 1);
      expect(binding.evidence.recallEnabled, isFalse);

      // One request snapshot, no guessed local time, memory source none.
      final request = rig.service.captureRequest(requestId: 'req-1')!;
      expect(request.scope, 'dsh:${profile.aiProfileId}');
      expect(request.time.localDate, isNull);
      expect(request.time.localTime, isNull);
      expect(request.time.timeZoneEvidence, TimeZoneEvidence.unknown);
      expect(request.time.authorizationVersion, 1);
      expect(request.time.authorizationSource, 'local_agent_binding');
      expect(request.memorySource.kind, LocalMemorySourceKind.none);
      expect(request.timeTail(), contains('当前本地时间：未知'));
      expect(request.timeTail(), contains('地点：未知'));
      expect(jsonEncode(request.toJson()), isNot(contains(_sentinel)));

      // Retry reuses the snapshot; explicit offset is the only local time.
      final offset = rig.service.captureRequest(
        requestId: 'req-2',
        utcOffsetMinutes: 480,
      )!;
      expect(offset.time.localDate, '2026-12-18');
      expect(offset.time.localTime, '08:30');
      expect(offset.time.authorizationVersion, 1);
    });

    test('no profile/persona means honest null, never a fabricated binding', () async {
      final rig = ServiceRig();
      addTearDown(rig.dispose);
      await rig.initialize();
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.captureRequest(requestId: 'r-none'), isNull);
      // Opening yields the existing readable "no bindable AI" error, not a page.
      await rig.entry!.enterOfficialUi();
      expect(rig.entry!.pageExpectation, isNull);
      expect(rig.runtime.openTargets, isEmpty);
      expect(rig.entry!.errorMessage, contains('没有可绑定的 AI'));
    });

    test('cached persona hydrates offline but no authorization is invented; explicit local grant binds it', () async {
      final rig = ServiceRig(
        model: ProviderModel()..aiAccounts = [_owned(_aiA, '小鲸')],
      );
      addTearDown(rig.dispose);
      rig.source.cached[_aiA] = LocalAgentPersonaDraft(
        aiProfileId: 'profile-cached',
        displayName: '缓存名',
        persona: _persona(version: 2),
      );
      await rig.initialize();
      final profile = rig.service.profileFor(_owner, _aiA);
      expect(profile, isNotNull);
      expect(profile!.aiProfileId, 'profile-cached');
      expect(profile.persona.version, 2);
      expect(profile.aiDisplayName, '小鲸', reason: 'own-AI displayName wins');
      expect(rig.source.hostReads, isEmpty);
      // No authorization was fabricated from the cache alone.
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);

      final auth = await rig.service.setLocalGrant(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        enabled: true,
      );
      expect(auth, isNotNull);
      final expectation = rig.entry!.currentExpectation!;
      expect(expectation.aiId, 'profile-cached');
      expect(expectation.personaVersion, 2);
      expect(expectation.authGeneration, 1);
      expect(expectation.aiName, '小鲸');
    });
  });

  group('own-AI selection, dual-AI isolation and switching', () {
    test('placeholder priority is shared; A/B stay active, switching does not retire the other, A persona change only bumps A', () async {
      final model = ProviderModel()
        ..aiAccounts = [
          const ShellOwnedAi(accountId: 'ai-disabled', displayName: '停用的', disabled: true),
          _owned(_aiA, '小鲸'),
          _owned(_aiB, '小汐'),
        ];
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      final personaA1 = _persona(version: 1, text: 'P0：A 人格 v1');
      final personaB = _persona(version: 1, text: 'P0：B 人格 v1');
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: personaA1,
      );
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        aiDisplayName: '小汐',
        persona: personaB,
      );

      // No selection: first enabled own AI = A.
      final aFirst = rig.entry!.currentExpectation!;
      expect(aFirst.aiId, LocalAgentProfile.localProfileIdFor(_owner, _aiA));
      expect(aFirst.aiName, '小鲸');
      expect(aFirst.authGeneration, 1);
      final aBinding1 = rig.service.activeBindingFor(_owner, _aiA)!;
      expect(aBinding1.authGeneration, 1);

      // Select B via the selected conversation's sticky own AI.
      model.selectStickyAi(_aiB, conversation: 'conv-b');
      final bFirst = rig.entry!.currentExpectation!;
      expect(bFirst.aiId, LocalAgentProfile.localProfileIdFor(_owner, _aiB));
      expect(bFirst.aiName, '小汐');
      expect(bFirst.authGeneration, 2);
      // A is still active and untouched.
      expect(rig.service.activeBindingFor(_owner, _aiA)!.authGeneration, 1);
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);
      expect(rig.service.activeBindingFor(_owner, _aiA)!.isActive, isTrue);

      // Switch back: A keeps generation 1 (idempotent, not retired by the switch).
      model.selectStickyAi(_aiA, conversation: 'conv-a');
      final aAgain = rig.entry!.currentExpectation!;
      expect(aAgain.authGeneration, 1);
      expect(aAgain.bindingDigest, aFirst.bindingDigest);
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);
      expect(rig.service.nextAuthGeneration, 3);

      // Changing A's persona (offline update) retires only A and allocates a
      // new A generation; B's binding stays active with its old generation.
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(version: 2, text: 'P0：A 人格 v2 {{name}}'),
      );
      expect(rig.service.bindingForGeneration(1)!.isActive, isFalse);
      expect(
        rig.service.bindingForGeneration(1)!.retiredReason,
        LocalAgentRetireReason.evidenceChanged,
      );
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);
      final aUpdated = rig.entry!.currentExpectation!;
      expect(aUpdated.authGeneration, 3);
      expect(aUpdated.personaVersion, 2);
      expect(aUpdated.bindingDigest, isNot(aFirst.bindingDigest));
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);
      expect(rig.service.activeBindingFor(_owner, _aiA)!.authGeneration, 3);

      // Request snapshots are per AI and do not cross.
      final reqA = rig.service.captureRequest(requestId: 'dual-a')!;
      final reqB = rig.service.captureRequest(
        requestId: 'dual-b',
        aiAccountId: _aiB,
      )!;
      expect(reqA.scope, 'dsh:${LocalAgentProfile.localProfileIdFor(_owner, _aiA)}');
      expect(reqB.scope, 'dsh:${LocalAgentProfile.localProfileIdFor(_owner, _aiB)}');
      expect(reqA.time.authorizationVersion, 3);
      expect(reqB.time.authorizationVersion, 2);
      expect(reqA.personaVersion, 2);
      expect(reqB.personaVersion, 1);
    });

    test('host direct-consent state is authoritative: adopts host profileId, revocation returns null and only affects that AI; mismatch fails closed', () async {
      final model = ProviderModel();
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
      );
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        aiDisplayName: '小汐',
        persona: _persona(),
        aiProfileId: 'profile-b',
      );
      // B is selected by the ready direct chat and binds with host evidence.
      // A was auto-bound (local id + local authorization) when the archive
      // notified the controller; that binding is generation 1.
      model.setDirectState(
        _aiB,
        _ready(profileId: 'profile-b', revision: 1, enabled: true, conversationId: 'conv-b'),
      );
      final bBound = rig.entry!.currentExpectation!;
      expect(bBound.aiId, 'profile-b');
      expect(bBound.authGeneration, 2);
      expect(rig.service.activeBindingFor(_owner, _aiA)!.authGeneration, 1);
      expect(rig.service.activeBindingFor(_owner, _aiB)!.evidence.conversationId, 'conv-b');

      // A: local profile adopts the host profile id from the live consent and
      // gets its own generation; B stays active at generation 2.
      model.setDirectState(
        _aiA,
        _ready(profileId: 'profile-a', revision: 1, enabled: true, conversationId: 'conv-a'),
      );
      final aBound = rig.entry!.currentExpectation!;
      expect(aBound.aiId, 'profile-a');
      expect(aBound.authGeneration, 3);
      expect(rig.service.profileFor(_owner, _aiA)!.aiProfileId, 'profile-a');
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);

      // Select B explicitly and revoke A's grant while B is selected: A's old
      // generation is retired immediately (non-selected revocation), B stays.
      model.selectStickyAi(_aiB, conversation: 'conv-b');
      expect(rig.entry!.currentExpectation!.authGeneration, 2);
      model.setDirectState(
        _aiA,
        _ready(profileId: 'profile-a', revision: 2, enabled: false, conversationId: 'conv-a'),
      );
      final revoked = rig.service.activeBindingFor(_owner, _aiA);
      expect(revoked, isNull);
      expect(
        rig.service.bindingForGeneration(3)!.state,
        LocalAgentBindingState.revoked,
      );
      expect(rig.service.authorizationFor(_owner, _aiA)!.grantEnabled, isFalse);
      expect(rig.entry!.currentExpectation!.authGeneration, 2);
      // B is untouched and still captures a request.
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);
      final reqB = rig.service.captureRequest(requestId: 'b-after-revoke', aiAccountId: _aiB);
      expect(reqB, isNotNull);
      expect(reqB!.memorySource.kind, LocalMemorySourceKind.none);

      // Re-grant A with a new revision; selecting A allocates a new generation,
      // never the revoked one.
      model.setDirectState(
        _aiA,
        _ready(profileId: 'profile-a', revision: 3, enabled: true, conversationId: 'conv-a'),
      );
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);
      model.selectStickyAi(_aiA, conversation: 'conv-a');
      final reGranted = rig.entry!.currentExpectation!;
      expect(reGranted.authGeneration, 4);
      expect(rig.service.bindingForGeneration(3)!.isActive, isFalse);
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);

      // Identity mismatch: the live consent names a different host profile.
      model.setDirectState(
        _aiA,
        _ready(profileId: 'profile-someone-else', revision: 4, enabled: true, conversationId: 'conv-a'),
      );
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);
      expect(
        rig.service.bindingForGeneration(4)!.retiredReason,
        LocalAgentRetireReason.mismatch,
      );
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);
    });

    test('disabled/removed AI bindings are retired when the own-AI list is known; an empty list is not treated as revocation', () async {
      final model = ProviderModel();
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
      );
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        aiDisplayName: '小汐',
        persona: _persona(),
      );
      model.selectStickyAi(_aiA, conversation: 'conv-a');
      expect(rig.entry!.currentExpectation!.authGeneration, 1);
      model.selectStickyAi(_aiB, conversation: 'conv-b');
      expect(rig.entry!.currentExpectation!.authGeneration, 2);

      // A is disabled by the host: its binding is retired, B keeps its own.
      model.aiAccounts = [
        const ShellOwnedAi(accountId: _aiA, displayName: '小鲸', disabled: true),
        _owned(_aiB, '小汐'),
      ];
      model.selectStickyAi(_aiB, conversation: 'conv-b');
      final b = rig.entry!.currentExpectation!;
      expect(b.authGeneration, 2);
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);
      expect(
        rig.service.bindingForGeneration(1)!.retiredReason,
        LocalAgentRetireReason.revoked,
      );
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);

      // A transiently empty own-AI list (not loaded) is not a revocation.
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
      );
      model.aiAccounts = const <ShellOwnedAi>[];
      model.ownAiLoadedForTest = false;
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.activeBindingFor(_owner, _aiB)!.authGeneration, 2);

      // An explicitly loaded empty list retires the owner's remaining bindings.
      model.ownAiLoadedForTest = true;
      model.notifyListeners();
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.activeBindingFor(_owner, _aiB), isNull);
    });
  });

  group('online optional refresh (fake host source)', () {
    test('host persona/consent/recall/policy refresh changes the generation and labels the memory source', () async {
      final model = ProviderModel()..aiAccounts = [_owned(_aiA, '小鲸')];
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(version: 1, text: 'P0：本地旧人格'),
      );

      rig.source.host[_aiA] = LocalAgentHostMaterial(
        aiProfileId: 'profile-a',
        persona: _persona(version: 2, text: 'P0：宿主新人格 {{name}}'),
        consentKnown: true,
        grantEnabled: true,
        grantRevision: 4,
        conversationId: 'conv-a',
        recallEnabled: true,
        recallRevision: 3,
        agentPolicyRevision: 7,
      );
      expect(await rig.service.refreshOnline(), isTrue);
      expect(rig.source.hostReads, [_aiA]);
      final first = rig.entry!.currentExpectation!;
      expect(first.aiId, 'profile-a');
      expect(first.personaVersion, 2);
      // Upserting the local profile auto-bound generation 1 (local id + local
      // authorization); the host refresh changed evidence and moved to 2.
      expect(first.authGeneration, 2);
      expect(rig.service.bindingForGeneration(1)!.isActive, isFalse);
      final evidence = rig.service.activeBindingFor(_owner, _aiA)!.evidence;
      expect(evidence.conversationId, 'conv-a');
      expect(evidence.grantRevision, 4);
      expect(evidence.recallEnabled, isTrue);
      expect(evidence.recallRevision, 3);
      expect(evidence.agentPolicyRevision, 7);
      // scope now uses the canonical conversation id.
      final request = rig.service.captureRequest(requestId: 'online-1')!;
      expect(request.scope, 'conv-a');
      expect(request.memorySource.kind, LocalMemorySourceKind.ownerRecallAuthorized);
      expect(request.memorySource.recallRevision, 3);
      expect(request.time.authorizationVersion, 2);

      // Idempotent refresh (same host evidence) keeps the generation.
      expect(await rig.service.refreshOnline(), isFalse);
      expect(rig.entry!.currentExpectation!.authGeneration, 2);

      // Host persona edit → new generation; the old one is retired.
      rig.source.host[_aiA] = LocalAgentHostMaterial(
        aiProfileId: 'profile-a',
        persona: _persona(version: 3, text: 'P0：宿主人格 v3'),
        consentKnown: true,
        grantEnabled: true,
        grantRevision: 4,
        conversationId: 'conv-a',
        recallEnabled: true,
        recallRevision: 3,
        agentPolicyRevision: 7,
      );
      expect(await rig.service.refreshOnline(), isTrue);
      final second = rig.entry!.currentExpectation!;
      expect(second.personaVersion, 3);
      expect(second.authGeneration, 3);
      expect(second.bindingDigest, isNot(first.bindingDigest));
      expect(rig.service.bindingForGeneration(2)!.isActive, isFalse);

      // Host revokes the grant → provider returns null and retires the binding.
      rig.source.host[_aiA] = LocalAgentHostMaterial(
        aiProfileId: 'profile-a',
        consentKnown: true,
        grantEnabled: false,
        grantRevision: 6,
        conversationId: 'conv-a',
        recallEnabled: true,
        recallRevision: 3,
        agentPolicyRevision: 7,
      );
      expect(await rig.service.refreshOnline(), isTrue);
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);
      expect(rig.service.bindingForGeneration(3)!.state, LocalAgentBindingState.revoked);
      expect(rig.service.captureRequest(requestId: 'online-revoked'), isNull);
    });

    test('a host read failure never leaks persona/transport text or fabricates a binding', () async {
      final model = ProviderModel();
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
      );
      final before = rig.entry!.currentExpectation!;
      rig.source.hostError = StateError('SECRET_$_sentinel');
      // The source failure is swallowed by the service: no throw, no leak.
      expect(await rig.service.refreshOnline(), isFalse);
      // The provider itself never crashes or echoes the error text.
      final after = rig.entry!.currentExpectation!;
      expect(after.authGeneration, before.authGeneration);
      expect(after.bindingDigest, before.bindingDigest);
      expect(rig.service.lastError ?? '', isNot(contains(_sentinel)));
      expect(after.toString(), isNot(contains(_sentinel)));
      expect(rig.entry!.errorMessage, isNull);
    });
  });

  group('account switch / logout / persistence', () {
    test('account switch retires the old owner\'s bindings; switching back allocates new generations; logout retires too', () async {
      final model = ProviderModel();
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
      );
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        aiDisplayName: '小汐',
        persona: _persona(),
      );
      model.selectStickyAi(_aiA, conversation: 'conv-a');
      expect(rig.entry!.currentExpectation!.authGeneration, 1);
      model.selectStickyAi(_aiB, conversation: 'conv-b');
      expect(rig.entry!.currentExpectation!.authGeneration, 2);

      // Switch to another owner: all owner-1 bindings are retired.
      model.switchAccount('owner-2');
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);
      expect(rig.service.activeBindingFor(_owner, _aiB), isNull);
      expect(rig.service.bindingForGeneration(1)!.state, LocalAgentBindingState.retired);
      expect(rig.service.bindingForGeneration(2)!.state, LocalAgentBindingState.retired);
      expect(
        rig.service.bindingForGeneration(1)!.retiredReason,
        LocalAgentRetireReason.ownerChanged,
      );

      // Switch back: new generations, never the old numbers.
      model.switchAccount(_owner);
      model.selectStickyAi(_aiA, conversation: 'conv-a');
      final backA = rig.entry!.currentExpectation!;
      expect(backA.authGeneration, 3);
      model.selectStickyAi(_aiB, conversation: 'conv-b');
      final backB = rig.entry!.currentExpectation!;
      expect(backB.authGeneration, 4);

      // Logout (null account) retires the signed-in owner's bindings.
      model.switchAccount(null);
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);
      expect(rig.service.activeBindingFor(_owner, _aiB), isNull);
      expect(rig.service.bindingForGeneration(3)!.isActive, isFalse);
      expect(rig.service.bindingForGeneration(4)!.isActive, isFalse);
    });

    test('explicit local account revoke retires all bindings and disables authorizations', () async {
      final model = ProviderModel();
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
      );
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        aiDisplayName: '小汐',
        persona: _persona(),
      );
      model.selectStickyAi(_aiA, conversation: 'conv-a');
      expect(rig.entry!.currentExpectation, isNotNull);
      model.selectStickyAi(_aiB, conversation: 'conv-b');
      expect(rig.entry!.currentExpectation, isNotNull);
      final before = rig.service.nextAuthGeneration;

      final retired = await rig.service.revokeLocalAccount(_owner);
      expect(retired, 2);
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.activeBindingFor(_owner, _aiA), isNull);
      expect(rig.service.activeBindingFor(_owner, _aiB), isNull);
      expect(rig.service.authorizationFor(_owner, _aiA)!.grantEnabled, isFalse);
      expect(rig.service.authorizationFor(_owner, _aiB)!.grantEnabled, isFalse);

      // Re-granting A after an account revoke needs a brand-new generation.
      await rig.service.setLocalGrant(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        enabled: true,
      );
      model.selectStickyAi(_aiA, conversation: 'conv-a');
      final reGranted = rig.entry!.currentExpectation!;
      expect(reGranted.authGeneration, greaterThanOrEqualTo(before));
      expect(rig.service.bindingForGeneration(1)!.isActive, isFalse);
      expect(rig.service.bindingForGeneration(2)!.isActive, isFalse);
    });

    test('archive survives a service restart: same generation replays, changed evidence allocates the next', () async {
      final persistence = InMemoryLocalAgentMaterialPersistence();
      final model = ProviderModel();
      final first = ServiceRig(model: model, persistence: persistence);
      await first.initialize();
      await first.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(version: 1),
      );
      final gen1 = first.entry!.currentExpectation!;
      expect(gen1.authGeneration, 1);
      final digest1 = gen1.bindingDigest;
      await first.service.flush();
      await first.dispose();

      // New process/service over the same encrypted archive.
      final second = ServiceRig(model: model, persistence: persistence);
      addTearDown(second.dispose);
      await second.initialize();
      final replayed = second.entry!.currentExpectation!;
      expect(replayed.authGeneration, 1);
      expect(replayed.bindingDigest, digest1);
      expect(replayed.personaVersion, 1);
      expect(second.service.nextAuthGeneration, 2);

      await second.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(version: 2),
      );
      final next = second.entry!.currentExpectation!;
      expect(next.authGeneration, 2);
      expect(next.personaVersion, 2);
      expect(second.service.bindingForGeneration(1)!.isActive, isFalse);
    });

    test('the account-scoped ClientPersistence adapter keeps the archive in its own section and survives restart', () async {
      final client = _MemoryClientPersistence(<String, Object?>{
        'shell': <String, Object?>{'keep': true},
      });
      final adapter = ClientPersistenceLocalAgentMaterialPersistence(client);
      final store = await LocalAgentMaterialStore.load(adapter);
      final profile = LocalAgentProfile.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
      );
      final auth = LocalAgentAuthorization.local(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        conversationId: 'conv-a',
      );
      store
        ..upsertProfile(profile)
        ..setAuthorization(auth);
      final binding = store.syncBinding(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        profile: profile,
        evidence: LocalBindingEvidence.fromAuthorization(
          profile: profile,
          authorization: auth,
        ),
      )!;
      await store.flush();

      // Other sections of the account snapshot are preserved.
      final snapshot = (await client.read())!;
      expect(snapshot['shell'], <String, Object?>{'keep': true});
      expect(
        (snapshot['officialAgentMaterial'] as Map)['schema'],
        localAgentMaterialSchema,
      );
      // The archive lives under its own section; the persisted archive is the
      // internal encrypted store, and a restart replays the same generation.
      expect(ClientPersistenceLocalAgentMaterialPersistence.defaultSection, 'officialAgentMaterial');
      final reopened = await LocalAgentMaterialStore.load(
        ClientPersistenceLocalAgentMaterialPersistence(client),
      );
      expect(reopened.activeBinding(_owner, _aiA)!.authGeneration, binding.authGeneration);
      expect(reopened.profile(_owner, _aiA)!.persona.text, profile.persona.text);
    });

    test('an unreadable archive fails closed: no binding, no overwrite, no persona echo', () async {
      final persistence = InMemoryLocalAgentMaterialPersistence(
        <String, Object?>{'schema': 999, 'junk': _sentinel},
      );
      final rig = ServiceRig(persistence: persistence);
      addTearDown(rig.dispose);
      await rig.initialize();
      expect(rig.service.ready, isFalse);
      expect(rig.service.lastError, isNotNull);
      expect(rig.service.lastError, isNot(contains(_sentinel)));
      expect(rig.entry!.currentExpectation, isNull);
      expect(rig.service.captureRequest(requestId: 'broken'), isNull);
      // The corrupt archive was not overwritten by an empty one.
      expect(persistence.stored!['schema'], 999);
    });
  });

  group('OfficialAgentController wiring (bindingListenable + sameIdentity)', () {
    test('a persona change clears the open page before the next entry, which binds the new generation', () async {
      final model = ProviderModel()..aiAccounts = [_owned(_aiA, '小鲸')];
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(version: 1),
      );
      final entry = rig.entry!;
      await entry.enterOfficialUi();
      expect(entry.pageExpectation, isNotNull);
      expect(entry.pageExpectation!.authGeneration, 1);
      expect(entry.pageExpectation!.personaVersion, 1);
      expect(entry.pageExpectation!.runtimeGeneration, 9);
      expect(entry.controller.state.phase, isNot(OfficialWebPhase.closed));

      // Persona edit through the local archive notifies the controller (via
      // bindingListenable) exactly like a model change: old page + expectation
      // are dropped before the next entry.
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(version: 2),
      );
      expect(entry.pageExpectation, isNull);
      expect(entry.controller.state.phase, OfficialWebPhase.closed);
      final fresh = entry.currentExpectation!;
      expect(fresh.authGeneration, 2);
      expect(fresh.personaVersion, 2);
      expect(fresh.sameIdentity(OfficialUiExpectation(
        accountId: fresh.accountId,
        aiId: fresh.aiId,
        aiName: fresh.aiName,
        authGeneration: 1,
        personaVersion: 1,
        bindingDigest: fresh.bindingDigest,
      )), isFalse);

      await entry.enterOfficialUi();
      expect(entry.pageExpectation!.authGeneration, 2);
      expect(entry.pageExpectation!.personaVersion, 2);
      expect(rig.runtime.openTargets, hasLength(2));
    });

    test('revocation while the page is open clears it; no new page is fabricated; no-AI error stays readable', () async {
      final model = ProviderModel()..aiAccounts = [_owned(_aiA, '小鲸')];
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
      );
      model.setDirectState(
        _aiA,
        _ready(profileId: 'profile-a', revision: 1, enabled: true, conversationId: 'conv-a'),
      );
      final entry = rig.entry!;
      await entry.enterOfficialUi();
      expect(entry.pageExpectation, isNotNull);

      // Live consent revoked (ready + enabled=false, revision+1).
      model.setDirectState(
        _aiA,
        _ready(profileId: 'profile-a', revision: 2, enabled: false, conversationId: 'conv-a'),
      );
      expect(entry.currentExpectation, isNull);
      expect(entry.pageExpectation, isNull);
      expect(entry.controller.state.phase, OfficialWebPhase.closed);

      await entry.enterOfficialUi();
      expect(entry.pageExpectation, isNull);
      expect(rig.runtime.openTargets, hasLength(1));
      expect(entry.errorMessage, contains('没有可绑定的 AI'));

      // The old generation is not current and re-authorizing allocates a new one.
      final oldGen = rig.service.bindingsFor(_owner, _aiA).first.authGeneration;
      expect(rig.service.bindingForGeneration(oldGen)!.isActive, isFalse);
      model.setDirectState(
        _aiA,
        _ready(profileId: 'profile-a', revision: 3, enabled: true, conversationId: 'conv-a'),
      );
      final reAuthorized = entry.currentExpectation!;
      expect(reAuthorized.authGeneration, greaterThan(oldGen));
    });
  });

  group('time + memory source through the provider', () {
    test('explicit offset only, idempotent request retries, memory labels, per-generation authorization version', () async {
      final model = ProviderModel()..aiAccounts = [_owned(_aiA, '小鲸')];
      final rig = ServiceRig(model: model);
      addTearDown(rig.dispose);
      await rig.initialize();
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 0, 30));
      // A separate service with a controllable clock over the same model and
      // an injected RequestTimeClock keeps this test deterministic.
      final timedService = OfficialLocalAgentService(
        model: model,
        persistence: InMemoryLocalAgentMaterialPersistence(),
        source: rig.source,
        clock: clock,
      );
      addTearDown(timedService.dispose);
      await timedService.initialize();
      await timedService.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: _persona(),
        authorization: LocalAgentAuthorization.local(
          ownerAccountId: _owner,
          aiAccountId: _aiA,
          conversationId: 'conv-a',
          recallEnabled: true,
          recallRevision: 2,
        ),
      );

      final first = timedService.captureRequest(requestId: 'retry-1')!;
      expect(first.scope, 'conv-a');
      expect(first.time.localDate, isNull);
      expect(first.time.localTime, isNull);
      expect(first.time.timeZoneEvidence, TimeZoneEvidence.unknown);
      expect(first.time.authorizationSource, 'local_agent_binding');
      expect(first.time.authorizationVersion, 1);
      expect(first.memorySource.kind, LocalMemorySourceKind.ownerRecallAuthorized);
      expect(first.memorySource.recallRevision, 2);
      expect(LocalAgentRequestSnapshot.channel, RequestChannel.agent);
      expect(first.timeTail(), startsWith('【当前时间与授权证据｜入口：Agent】'));

      clock.advance(const Duration(minutes: 10));
      final retry = timedService.captureRequest(requestId: 'retry-1')!;
      expect(retry.time.snapshotId, first.time.snapshotId);
      expect(retry.time.fixedAtMs, first.time.fixedAtMs);

      final next = timedService.captureRequest(
        requestId: 'next-1',
        utcOffsetMinutes: 480,
      )!;
      expect(next.time.snapshotId, isNot(first.time.snapshotId));
      expect(next.time.localDate, '2026-12-18');
      expect(next.time.localTime, '08:40');
      // Still the same generation/evidence for this request.
      expect(next.time.authorizationVersion, 1);

      // Change evidence (recall revision) → new generation → a new request
      // captures the new authorization version.
      await timedService.setLocalAuthorization(
        LocalAgentAuthorization.local(
          ownerAccountId: _owner,
          aiAccountId: _aiA,
          conversationId: 'conv-a',
          recallEnabled: true,
          recallRevision: 3,
        ),
      );
      final afterChange = timedService.captureRequest(requestId: 'gen-2')!;
      expect(afterChange.time.authorizationVersion, 2);
      expect(afterChange.memorySource.recallRevision, 3);
      // A retry of the old request id keeps its old snapshot/version.
      final oldRetry = timedService.captureRequest(requestId: 'retry-1')!;
      expect(oldRetry.time.authorizationVersion, 1);
      expect(oldRetry.time.snapshotId, first.time.snapshotId);

      // Disabling recall removes the claim (memory source none) and changes
      // the generation.
      await timedService.setLocalAuthorization(
        LocalAgentAuthorization.local(
          ownerAccountId: _owner,
          aiAccountId: _aiA,
          conversationId: 'conv-a',
          recallEnabled: false,
          recallRevision: 4,
        ),
      );
      final noRecall = timedService.captureRequest(requestId: 'gen-3')!;
      expect(noRecall.memorySource.kind, LocalMemorySourceKind.none);
      expect(noRecall.time.authorizationVersion, 3);
    });
  });
}
