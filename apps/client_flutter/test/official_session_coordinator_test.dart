// R3/G3b PR2 tests: session mapping/generation coordinator.
//
// Real PR1 preparer + real G3a local material service + real mapping store
// (in-memory/ClientPersistence doubles) with fake history/driver/publisher:
// initial prepare, reuse, append (supported / unsupported / rejected), rebuild
// on edit/recall/floor/artifact change, same-text-different-ID, revoke and AI
// account switching fences, DSH restart (reuse / re-attach / rebuild) and
// cross-restart recovery. No host, real DSH runtime or tool execution.

import 'dart:convert';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_agent_binding_channel.dart';
import 'package:client_flutter/features/official_agent/official_agent_host.dart';
import 'package:client_flutter/features/official_agent/official_agent_material_sync.dart';
import 'package:client_flutter/features/official_agent/official_history_source.dart';
import 'package:client_flutter/features/official_agent/official_identity_gate.dart';
import 'package:client_flutter/features/official_agent/official_local_agent_screen.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_provider.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart'
    show OfficialRuntimeStatus;
import 'package:client_flutter/features/official_agent/official_session_driver.dart';
import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:client_flutter/features/official_agent/official_session_preparer.dart';
import 'package:client_flutter/features/official_agent/official_session_sync.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart'
    show OfficialWebController, OfficialWebPhase;
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart'
    show OfficialWebKeys;
import 'package:client_flutter/features/official_agent/official_web_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart' show ClientPersistence;
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/official_session.dart';
import 'package:material_ui/material_ui.dart';

import 'official_local_provider_test.dart' show FakeLocalAgentSource, ProviderModel;
import 'official_standalone_home_entry_test.dart'
    show LocalOnlyEntryModel, standaloneStatus;
import 'official_web_screen_test.dart'
    show FakeOfficialRuntime, FakeOfficialWebSurface,
        ManualScheduler, fakeRuntimeStatus, pumpUntilPhase;

const String _owner = 'owner-1';
const String _ownerB = 'owner-2';
const String _aiA = 'ai-account-a';
const String _aiB = 'ai-account-b';
const String _profileA = 'profile-a';
const String _profileB = 'profile-b';
const String _convA = 'conv-a';
const String _convB = 'conv-b';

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

LocalPersonaSnapshot _persona() =>
    LocalPersonaSnapshot.fromText(version: 1, text: '人格正文');

final class _T {
  const _T({
    this.userId,
    this.aiId,
    this.userText = '问题',
    this.aiText = '回答',
    this.assistantRevision = 0,
    this.artifacts = const <OfficialHistoryArtifact>[],
  });

  final String? userId;
  final String? aiId;
  final String userText;
  final String aiText;
  final int assistantRevision;
  final List<OfficialHistoryArtifact> artifacts;
}

OfficialHistorySourceSnapshot _snapshot(
  List<_T> turns, {
  String owner = _owner,
  String aiProfile = _profileA,
  String aiAccount = _aiA,
  String conversation = _convA,
  int? cutoffSeq,
  int? sourceRevision,
  int? firstVisibleSeq,
  String aiDisplayName = '小鲸',
}) {
  final rows = <OfficialHistorySourceMessage>[];
  var seq = 1;
  for (var i = 0; i < turns.length; i++) {
    final turn = turns[i];
    final userSeq = seq++;
    final aiSeq = seq++;
    final userId = turn.userId ?? 'u$i';
    rows.add(
      OfficialHistorySourceMessage(
        messageId: userId,
        seq: userSeq,
        revision: 0,
        role: OfficialHistoryRole.user,
        senderId: owner,
        text: turn.userText,
        atUtcMs: 1790000000000 + i * 2000,
      ),
    );
    rows.add(
      OfficialHistorySourceMessage(
        messageId: turn.aiId ?? 'a$i',
        seq: aiSeq,
        revision: turn.assistantRevision,
        role: OfficialHistoryRole.assistant,
        senderId: aiAccount,
        text: turn.aiText,
        atUtcMs: 1790000001000 + i * 2000,
        replyToMessageId: userId,
        artifacts: turn.artifacts,
      ),
    );
  }
  final selection = selectOfficialHistoryTurns(
    messages: rows,
    ownerAccountId: owner,
    aiProfileId: aiProfile,
    aiAccountId: aiAccount,
    conversationId: conversation,
    cutoffSeq: cutoffSeq ?? (rows.isEmpty ? 0 : seq),
    sourceRevision: sourceRevision,
    firstVisibleSeq: firstVisibleSeq,
  );
  return OfficialHistorySourceSnapshot(
    selection: selection,
    aiDisplayName: aiDisplayName,
    grantRevision: 3,
  );
}

final class _FakeHistorySource implements OfficialHistorySource {
  OfficialHistorySourceSnapshot? snapshot;
  final Map<String, OfficialHistorySourceSnapshot> byAiAccount =
      <String, OfficialHistorySourceSnapshot>{};
  int calls = 0;

  @override
  Future<OfficialHistorySourceSnapshot?> loadOfficialHistory({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    String? knownConversationId,
  }) async {
    calls++;
    return byAiAccount[aiAccountId] ?? snapshot;
  }
}

final class _FakeSession {
  _FakeSession({
    required this.boundary,
    required this.seedDigest,
    required this.events,
  });

  bool exists = true;
  bool persistedComplete = true;
  bool attached = false;
  bool workspaceReady = false;
  bool listed = false;
  bool followReady = false;
  bool firstScreenReady = false;
  int? boundary;
  String? seedDigest;
  final List<OfficialSeedEvent> events;
}

final class _FakeDriver implements OfficialSessionDriver {
  final Map<String, _FakeSession> sessions = <String, _FakeSession>{};
  final List<String> calls = <String>[];
  final List<String> created = <String>[];
  final List<String> attachedIds = <String>[];
  final List<String> retiredIds = <String>[];
  final List<int> appendExpectedBoundaries = <int>[];
  final List<int> createGenerations = <int>[];
  final List<int> attachGenerations = <int>[];

  bool appendSupported = true;
  bool appendReject = false;
  bool attachFails = false;
  bool inspectThrows = false;
  bool retireAccepted = true;
  int inspectCalls = 0;
  int createCalls = 0;
  int attachCalls = 0;
  int retireCalls = 0;
  int appendCalls = 0;
  OfficialHistorySeed? lastSeed;
  void Function()? onCreate;

  @override
  Future<OfficialSessionInspection> inspectSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  }) async {
    calls.add('inspect');
    inspectCalls++;
    if (inspectThrows) throw StateError('inspect failed');
    final session = sessions[sessionId];
    if (session == null || !session.exists) {
      return const OfficialSessionInspection(
        exists: false,
        persistedComplete: false,
        errorCode: OfficialSessionDriverReason.notFound,
      );
    }
    return OfficialSessionInspection(
      exists: session.exists,
      persistedComplete: session.persistedComplete,
      attached: session.attached,
      workspaceReady: session.workspaceReady,
      listed: session.listed,
      followReady: session.followReady,
      firstScreenReady: session.firstScreenReady,
      eventCount: session.events.length,
      boundary: session.boundary,
      seedDigest: session.seedDigest,
    );
  }

  @override
  Future<OfficialSessionCreateReceipt> createSeededSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required OfficialHistorySeed seed,
  }) async {
    calls.add('create');
    lastSeed = seed;
    createCalls++;
    created.add(sessionId);
    createGenerations.add(sessionGeneration);
    onCreate?.call();
    sessions[sessionId] = _FakeSession(
      boundary: seed.boundary,
      seedDigest: seed.digest,
      events: List<OfficialSeedEvent>.of(seed.events),
    );
    return OfficialSessionCreateReceipt(
      accepted: true,
      persisted: true,
      eventCount: seed.events.length,
      boundary: seed.boundary,
      seedDigest: seed.digest,
    );
  }

  @override
  Future<OfficialSessionAttachReceipt> attachSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    String? workspaceId,
  }) async {
    calls.add('attach');
    attachCalls++;
    attachedIds.add(sessionId);
    attachGenerations.add(sessionGeneration);
    if (attachFails) {
      return const OfficialSessionAttachReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.attachFailed,
      );
    }
    final session = sessions[sessionId];
    if (session == null || !session.exists) {
      return const OfficialSessionAttachReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.attachFailed,
      );
    }
    session
      ..attached = true
      ..workspaceReady = true
      ..listed = true
      ..followReady = true
      ..firstScreenReady = true;
    return const OfficialSessionAttachReceipt(
      accepted: true,
      workspaceReady: true,
      listed: true,
      followReady: true,
      firstScreenReady: true,
    );
  }

  @override
  Future<OfficialSessionRetireReceipt> retireSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required String reason,
  }) async {
    calls.add('retire');
    retireCalls++;
    retiredIds.add(sessionId);
    if (!retireAccepted) {
      return const OfficialSessionRetireReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
    sessions.remove(sessionId);
    return const OfficialSessionRetireReceipt(accepted: true);
  }

  @override
  Future<OfficialSessionAppendReceipt> appendSeededEvents({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required int expectedBoundary,
    required List<OfficialSeedEvent> events,
  }) async {
    calls.add('append');
    appendCalls++;
    appendExpectedBoundaries.add(expectedBoundary);
    if (!appendSupported) {
      return const OfficialSessionAppendReceipt(
        accepted: false,
        supported: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
    if (appendReject) {
      return const OfficialSessionAppendReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
    final session = sessions[sessionId];
    if (session == null || !session.exists) {
      return const OfficialSessionAppendReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.notFound,
      );
    }
    if (session.boundary != expectedBoundary) {
      return const OfficialSessionAppendReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.sessionConflict,
      );
    }
    if (events.isNotEmpty && events.first.seq != expectedBoundary) {
      return const OfficialSessionAppendReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.invalidSeed,
      );
    }
    session.events.addAll(events);
    session.boundary = expectedBoundary + events.length;
    session.seedDigest = 'appended-${session.boundary}';
    return OfficialSessionAppendReceipt(
      accepted: true,
      boundary: session.boundary,
      seedDigest: session.seedDigest,
    );
  }
}

final class _MemoryClientPersistence implements ClientPersistence {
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

/// One service + store + coordinator rig. The driver and journal are durable
/// across [restart], the coordinator/preparer are rebuilt.
final class _Rig {
  _Rig({
    required this.model,
    required this.service,
    required this.history,
    required this.driver,
    required this.journalStore,
    required this.mappingPersistence,
    required this.clientPersistence,
    required this.store,
    required this.published,
    required this.log,
  });

  final ProviderModel model;
  final OfficialLocalAgentService service;
  final _FakeHistorySource history;
  final _FakeDriver driver;
  final InMemoryOfficialSessionJournalStore journalStore;
  final InMemoryOfficialSessionMappingPersistence mappingPersistence;
  final _MemoryClientPersistence clientPersistence;
  final List<OfficialUiExpectation> published;
  final List<String> log;

  OfficialSessionMappingStore store;
  late OfficialSessionPreparer preparer;
  late OfficialSessionCoordinator coordinator;
  bool publishResult = true;
  int now = 1000;
  int _id = 0;
  int _batch = 0;

  static Future<_Rig> create({
    bool withB = false,
    bool useClientPersistence = false,
    bool useStoreLoader = false,
    Map<String, Object?>? initialMappingSection,
  }) async {
    final ProviderModel model = ProviderModel()
      ..aiAccounts = <ShellOwnedAi>[
        _owned(_aiA, '小鲸'),
        if (withB) _owned(_aiB, '小汐'),
      ];
    final service = OfficialLocalAgentService(
      model: model,
      persistence: InMemoryLocalAgentMaterialPersistence(),
      source: FakeLocalAgentSource(),
    );
    await service.initialize();
    await service.settle();
    await service.upsertLocalProfile(
      ownerAccountId: _owner,
      aiAccountId: _aiA,
      aiDisplayName: '小鲸',
      persona: _persona(),
      aiProfileId: _profileA,
    );
    if (withB) {
      await service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiB,
        aiDisplayName: '小汐',
        persona: _persona(),
        aiProfileId: _profileB,
      );
    }
    model.setDirectState(
      _aiA,
      _ready(
        profileId: _profileA,
        revision: 1,
        enabled: true,
        conversationId: _convA,
      ),
    );
    if (withB) {
      model.setDirectState(
        _aiB,
        _ready(
          profileId: _profileB,
          revision: 1,
          enabled: true,
          conversationId: _convB,
        ),
      );
    }
    // Force evidence adoption + binding creation for A (the selected AI).
    service.captureRequest(requestId: 'warm-a', aiAccountId: _aiA);
    if (withB) {
      service.captureRequest(requestId: 'warm-b', aiAccountId: _aiB);
    }
    await service.settle();

    final clientPersistence = _MemoryClientPersistence(
      initialMappingSection == null
          ? null
          : <String, Object?>{
              officialSessionMappingSection: initialMappingSection,
            },
    );
    final mappingPersistence = InMemoryOfficialSessionMappingPersistence();
    final OfficialSessionMappingStore store;
    if (useClientPersistence) {
      store = await OfficialSessionMappingStore.load(
        ClientPersistenceOfficialSessionMappingPersistence(clientPersistence),
      );
    } else {
      store = await OfficialSessionMappingStore.load(mappingPersistence);
    }
    final rig = _Rig(
      model: model,
      service: service,
      history: _FakeHistorySource(),
      driver: _FakeDriver(),
      journalStore: InMemoryOfficialSessionJournalStore(),
      mappingPersistence: mappingPersistence,
      clientPersistence: clientPersistence,
      store: store,
      published: <OfficialUiExpectation>[],
      log: <String>[],
    );
    if (useStoreLoader) {
      rig._buildCoordinator(useLoader: true);
    } else {
      rig._buildCoordinator();
    }
    return rig;
  }

  void _buildCoordinator({bool useLoader = false}) {
    OfficialSessionCoordinator? coordinatorRef;
    final preparer = OfficialSessionPreparer(
      historySource: history,
      driver: driver,
      journalStore: journalStore,
      onPublished: (receipt, seed, journal) async {
        final coordinator = coordinatorRef;
        if (coordinator != null) {
          await coordinator.onPublished(receipt, seed, journal);
        }
      },
      newSessionId: () => 'dsh-${++_id}',
      newImportBatchId: () => 'batch-${++_batch}',
      nowMs: () => now,
    );
    final coordinator = OfficialSessionCoordinator(
      localAgent: service,
      historySource: history,
      preparer: preparer,
      driver: driver,
      store: useLoader ? null : store,
      storeLoader: useLoader
          ? () => OfficialSessionMappingStore.load(
              ClientPersistenceOfficialSessionMappingPersistence(
                clientPersistence,
              ),
            )
          : null,
      publishBinding: (expectation) async {
        published.add(expectation);
        log.add(
          'publish:${expectation.sessionId}:${expectation.sessionGeneration}:${expectation.expectedBoundary}',
        );
        return publishResult;
      },
      modelListenable: model,
      newSessionId: () => 'dsh-${++_id}',
      nowMs: () => now,
    );
    coordinatorRef = coordinator;
    this.preparer = preparer;
    this.coordinator = coordinator;
  }

  /// Simulates an app restart: a fresh mapping store loaded from the same
  /// durable persistence + a fresh preparer/coordinator; driver/journal stay.
  Future<void> restart() async {
    coordinator.dispose();
    // The client-persistence archive is only used when the previous store was
    // created from it; otherwise use the in-memory durable double.
    final raw = await clientPersistence.read();
    if (raw != null && raw.containsKey(officialSessionMappingSection)) {
      store = await OfficialSessionMappingStore.load(
        ClientPersistenceOfficialSessionMappingPersistence(clientPersistence),
      );
    } else {
      store = await OfficialSessionMappingStore.load(mappingPersistence);
    }
    _buildCoordinator();
  }

  OfficialAgentBindingInput get inputA => OfficialAgentBindingInput(
    model: model,
    accountId: _owner,
    runtimeStatus: fakeRuntimeStatus(
      phase: 'running',
      account: _owner,
      generation: 9,
    ),
    sessionId: null,
  );

  OfficialAgentBindingInput inputFor(String account, {int generation = 9}) =>
      OfficialAgentBindingInput(
        model: model,
        accountId: account,
        runtimeStatus: fakeRuntimeStatus(
          phase: 'running',
          account: account,
          generation: generation,
        ),
        sessionId: null,
      );

  Future<void> dispose() async {
    coordinator.dispose();
    service.dispose();
  }
}

String _keyA() => officialSessionLogicalKey(_owner, _profileA, _convA);
String _keyB() => officialSessionLogicalKey(_owner, _profileB, _convB);

/// The private web distribution has no injected DSH Go opener. A stored
/// selection only takes effect after a new document and may fail to restore.
// The production runtime sends the freshly read status to its broadcast
// stream before returning it to the caller. Bound the echo so a regression
// terminates with an assertion instead of an endless microtask loop.
class _BroadcastingRuntime extends FakeOfficialRuntime {
  int echoes = 0;
  bool Function()? echoRefresh;

  @override
  Future<OfficialRuntimeStatus> refresh() async {
    final value = await super.refresh();
    if (echoRefresh?.call() == true && echoes < 6) {
      echoes++;
      emit(value);
    }
    return value;
  }
}

class _LocalWebSurface extends FakeOfficialWebSurface {
  final restored = <String>[];
  bool rejectRestore = false;
  bool finishRestore = true;
  String? visible = 'another-session';

  void report({String? request}) {
    post('JingyuOfficialWebState', {
      'kind': 'standaloneHome',
      'requestId': request ?? requestId,
      'pageGeneration': pageGeneration,
      'pageLoaded': true,
      'interactive': true,
      'tokenCleared': true,
      'hasBoundMain': visible?.isNotEmpty == true,
      'visibleSessionId': visible,
    });
  }

  @override
  Future<void> evaluate(String script) async {
    if (script.contains("kind: 'standaloneHome'")) {
      report();
      return;
    }
    if (script.contains("setItem('dsh.sessions.current'")) {
      final id = RegExp(r'var sessionId = "([^"]+)";').firstMatch(script)![1]!;
      expect(script, contains('window.location.replace'));
      expect(script, contains('url.origin !=='));
      expect(script, isNot(contains('current-test-launch-token')));
      restored.add(id);
      if (rejectRestore) {
        post('JingyuOfficialWebState', {
          'kind': 'openResult',
          'via': 'localRestore',
          'ok': false,
          'requestId': requestId,
          'pageGeneration': pageGeneration,
        });
      } else if (finishRestore) {
        visible = id;
        finishLoad();
      }
      return;
    }
    await super.evaluate(script);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('local session requires a tap, binds before inspection, and selects only a proven mapping', (tester) async {
    const owner = 'local_0123456789abcdef0123456789abcdef';
    final model = LocalOnlyEntryModel(localOwner: owner);
    final persistence = InMemoryLocalAgentMaterialPersistence();
    final service = OfficialLocalAgentService(model: model, persistence: persistence);
    await service.initialize();
    final profile = (await service.upsertLocalProfile(
      ownerAccountId: owner,
      aiAccountId: 'local-ai-1',
      aiDisplayName: '本机小鲸',
      persona: _persona(),
      modelScope: LocalModelScope(providers: ['device'], models: ['small']),
    ))!;
    await service.flush();
    final runtime = _BroadcastingRuntime()..emit(standaloneStatus(account: owner));
    final history = _FakeHistorySource();
    final driver = _FakeDriver();
    final store = await OfficialSessionMappingStore.load(
      InMemoryOfficialSessionMappingPersistence(),
    );
    final materials = <OfficialAgentMaterial>[];
    final revoked = <String>[];
    final sync = OfficialAgentBindingSync.withInvoker(
      service: service,
      invoke: (method, args) async {
        if (method == OfficialAgentBindingContract.revokeMethod) {
          expect(args!['account'], owner);
          revoked.add(args['aiId']! as String);
          return {'accepted': true, 'account': owner, 'generation': 7};
        }
        final material = OfficialAgentMaterial.fromJson(
          jsonDecode(args!['material']! as String),
        );
        materials.add(material);
        driver.calls.add('bind');
        return {
          'accepted': true,
          'account': owner,
          'generation': 7,
          'bindingDigest': material.binding.bindingDigest,
        };
      },
    );
    Future<bool> publish(OfficialUiExpectation expectation) async =>
        (await sync.publishForExpectation(expectation))?.accepted == true;
    late final OfficialSessionCoordinator coordinator;
    coordinator = OfficialSessionCoordinator(
      localAgent: service,
      historySource: history,
      driver: driver,
      store: store,
      publishBinding: publish,
      preparer: OfficialSessionPreparer(
        historySource: history,
        driver: driver,
        isLocalOnly: () => true,
        journalStore: InMemoryOfficialSessionJournalStore(),
        onPublished: (receipt, seed, journal) =>
            coordinator.onPublished(receipt, seed, journal),
      ),
    );
    final gate = OfficialIdentityGate(
      mappingStoreLoader: () async => store,
      activeIdentity: () {
        final b = service.activeBindingFor(owner, profile.aiAccountId);
        if (b == null) return null;
        return OfficialIdentity(
          ownerAccountId: owner,
          aiProfileId: profile.aiProfileId,
          aiAccountId: profile.aiAccountId,
          authGeneration: b.authGeneration,
          personaVersion: b.personaVersion,
          bindingDigest: b.bindingDigest,
        );
      },
    );
    final surface = _LocalWebSurface();
    final scheduler = ManualScheduler();
    var attached = false;
    final entry = OfficialAgentController(
      model: model,
      runtime: runtime,
      scheduler: scheduler,
      bindingProvider: service.resolve,
      bindingListenable: Listenable.merge([service, coordinator]),
      bindingRevoker: sync.revokeIfChanged,
      bindingPublisher: (exp, _) => publish(exp),
      sessionTargetResolver: coordinator.resolveTarget,
      sessionTargetProvider: coordinator.currentTarget,
      controllerFactory: (r, clock) => OfficialWebController(
        runtime: r,
        scheduler: clock,
        identityGate: gate,
      ),
      surfaceBuilder: (_, onCreated) {
        if (!attached) {
          attached = true;
          WidgetsBinding.instance.addPostFrameCallback((_) => onCreated(surface));
        }
        return const SizedBox.expand();
      },
    );
    final host = OfficialAgentHost.injected(
      model, entry, localAgentService: service, modelPersistence: persistence,
    );
    addTearDown(coordinator.dispose);
    addTearDown(runtime.close);
    await tester.pumpWidget(MaterialApp(home: OfficialLocalAgentScreen(host: host)));
    await tester.pumpAndSettle();
    expect(find.text('独立 DSH 在官方界面中选择模型'), findsOneWidget);
    expect(find.text('本机模型中心'), findsOneWidget);
    expect(find.textContaining('不会自动配置 DSH 的模型服务'), findsOneWidget);
    expect(find.textContaining('需要配置模型才能使用本机 Agent'), findsNothing);
    expect(driver.calls, isEmpty);
    await entry.enterOfficialUi(localProfileId: 'wrong-profile');
    expect(driver.calls, isEmpty);
    expect(runtime.openTargets, isEmpty);
    await tester.pumpAndSettle();
    final button = find.byKey(OfficialLocalAgentScreen.localSessionKey);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await pumpUntilPhase(tester, entry.controller, OfficialWebPhase.ready);
    await tester.pumpAndSettle();
    expect(history.calls, 0);
    expect(driver.calls, ['bind', 'inspect', 'create', 'inspect', 'attach', 'bind']);
    expect(driver.lastSeed!.events, isEmpty);
    expect(driver.lastSeed!.metadata.conversationId,
        officialLocalConversationId(profile.aiProfileId));
    expect(materials.first.binding.bindingDigest, driver.lastSeed!.metadata.bindingDigest);
    expect(materials.last.binding.bindingDigest, driver.lastSeed!.metadata.bindingDigest);
    for (final material in materials) {
      expect(material.time.scope, driver.lastSeed!.metadata.conversationId);
      expect(material.time.scope, material.binding.conversationId);
      expect(material.time.authorizationSource, localAgentAuthorizationSource);
      expect(material.time.authorizationVersion, material.binding.authGeneration);
    }
    expect(runtime.openTargets, [null]);
    expect(entry.controller.state.expectation.isStandaloneHome, isTrue);
    expect(entry.controller.state.expectation.sessionId, isNull);
    expect(surface.goBridgeCalls, isEmpty);
    expect(surface.restored, [driver.created.single]);
    expect(surface.visible, driver.created.single);
    final firstRequest = surface.requestId;

    // Re-enter the same visible conversation without a document hop.
    await entry.controller.returnToJingyan();
    await tester.pumpAndSettle();
    runtime.echoRefresh = () =>
        entry.controller.state.phase == OfficialWebPhase.locating;
    await tester.ensureVisible(button);
    await tester.tap(button);
    await pumpUntilPhase(tester, entry.controller, OfficialWebPhase.ready);
    runtime.echoRefresh = null;
    expect(
      runtime.echoes,
      1,
      reason: 'a status echo must not restart an active reveal',
    );
    expect(surface.restored, hasLength(1));
    expect(surface.loads, hasLength(1));

    await entry.controller.returnToJingyan();
    await tester.pumpAndSettle();
    driver.calls.clear();
    surface.visible = 'another-session';
    surface.rejectRestore = true;
    await tester.ensureVisible(button);
    await tester.tap(button);
    await pumpUntilPhase(tester, entry.controller, OfficialWebPhase.retry);
    expect(entry.controller.state.inputAllowed, isFalse);
    expect(entry.controller.state.masked, isTrue);
    expect(driver.calls, ['bind', 'inspect', 'bind']);
    expect(driver.createCalls, 1);
    expect(history.calls, 0);
    expect(surface.restored, [driver.created.single, driver.created.single]);

    // A retry must not downgrade to plain home. Neither a stale document nor
    // Go's storage-only success message proves the visible composer.
    surface.rejectRestore = false;
    surface.finishRestore = false;
    await tester.pump();
    await tester.tap(find.byKey(OfficialWebKeys.retryButton));
    for (var i = 0; i < 120 && surface.restored.length < 3; ++i) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(surface.restored, hasLength(3));
    // A same-origin restore can take longer than the entire locate budget.
    // No stale proof or input is accepted while the document is in flight.
    scheduler.advance(const Duration(seconds: 25));
    await tester.pump();
    expect(entry.controller.state.phase, OfficialWebPhase.loading);
    expect(entry.controller.state.inputAllowed, isFalse);
    surface.report(request: firstRequest);
    await tester.pump();
    expect(entry.controller.state.masked, isTrue);
    // The document and shell can be interactive well before the main
    // conversation is bound. This time still belongs to the page load.
    surface.visible = null;
    surface.finishLoad();
    await tester.pump();
    scheduler.advance(const Duration(seconds: 20));
    await tester.pump();
    expect(entry.controller.state.phase, OfficialWebPhase.loading);
    expect(entry.controller.state.inputAllowed, isFalse);
    surface.visible = 'another-session';
    surface.report();
    await tester.pump();
    scheduler.advance(const Duration(seconds: 11));
    await tester.pump();
    expect(entry.controller.state.phase, OfficialWebPhase.locating);
    expect(surface.restored, hasLength(3));
    surface.visible = driver.created.single;
    surface.report(request: firstRequest);
    surface.post('DshAppState', {'session': driver.created.single});
    surface.post('DshAppOpen', {'ok': true});
    await tester.pump();
    expect(entry.controller.state.inputAllowed, isFalse);
    expect(entry.controller.state.masked, isTrue);
    surface.report();
    await pumpUntilPhase(tester, entry.controller, OfficialWebPhase.ready);
    expect(entry.controller.state.inputAllowed, isTrue);
    expect(surface.restored, hasLength(3));
    expect(driver.createCalls, 1);

    await entry.controller.returnToJingyan();
    await tester.pumpAndSettle();
    driver.calls.clear();
    driver.inspectThrows = true;
    await entry.enterOfficialUi(localProfileId: profile.aiProfileId);
    expect(driver.calls, ['bind', 'inspect']);
    expect(entry.overlayVisible, isFalse);
    expect(driver.retireCalls, 0);
    expect(driver.createCalls, 1);
    expect(entry.errorMessage, isNotNull);
    expect(entry.pageReturned, isTrue);
    expect(revoked, isEmpty);

    // Even after a failed reuse and an interrupted selection, a kept
    // standalone WebView must never reveal the previously authorized session.
    await service.setLocalGrant(
      ownerAccountId: owner, aiAccountId: profile.aiAccountId, enabled: false,
    );
    await tester.pumpAndSettle();
    expect(entry.controller.state.phase, OfficialWebPhase.closed);
    expect(entry.pageExpectation, isNull);
    expect(surface.disposes, 1);
    expect(revoked, [profile.aiProfileId]);
    expect(driver.retireCalls, 1);
    expect(history.calls, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  group('initial prepare, provisional publish, reuse and restart', () {
    test('initial prepare publishes provisional boundary 0 before PR1 create/attach and returns the verified target', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      expect(rig.driver.calls, isEmpty);

      final target = await rig.coordinator.resolveTarget(rig.inputA);
      expect(target, isNotNull);
      expect(target!.sessionId, 'dsh-1');
      expect(target.sessionGeneration, 1);
      expect(target.expectedBoundary, 12, reason: '2 turns x 6 seed events');
      // Provisional publish (boundary 0) happened before create/attach.
      expect(rig.published, hasLength(1));
      expect(rig.published.single.sessionId, 'dsh-1');
      expect(rig.published.single.sessionGeneration, 1);
      expect(rig.published.single.expectedBoundary, 0);
      expect(rig.published.single.aiName, '小鲸');
      expect(rig.driver.created, <String>['dsh-1']);
      expect(rig.driver.createGenerations, <int>[1]);
      expect(rig.driver.attachedIds, <String>['dsh-1']);
      expect(rig.driver.calls, containsAllInOrder(<String>['create', 'attach']));

      final mapping = rig.store.mappingFor(_keyA())!;
      expect(mapping.state, OfficialSessionMappingState.active);
      expect(mapping.sessionId, 'dsh-1');
      expect(mapping.sessionGeneration, 1);
      expect(mapping.expectedBoundary, 12);
      expect(mapping.ownerAccountId, _owner);
      expect(mapping.aiProfileId, _profileA);
      expect(mapping.aiAccountId, _aiA);
      expect(mapping.conversationId, _convA);
      expect(mapping.bindingDigest, isNot(isEmpty));
      expect(mapping.sourceCutoffSeq, 5);
      expect(rig.store.sourceMapFor(_keyA())!.sources, hasLength(4));
      expect(
        rig.store.sourceMapFor(_keyA())!.sources.first.messageId,
        'u0',
      );
      final journal = await rig.journalStore.read(_keyA());
      expect(journal, isNotNull);
      expect(journal!.stage, OfficialSessionImportStage.published);
      expect(journal.sessionId, 'dsh-1');
      expect(journal.sessionGeneration, 1);
      expect(journal.boundary, 12);
      expect(journal.importBatchId, rig.store.mappingFor(_keyA())!.importBatchId);

      // The synchronous lookup exposes the committed target.
      final current = rig.coordinator.currentTarget(rig.inputA);
      expect(current, target);

      // Unchanged history reuses the same session/generation/boundary: only
      // an inspection is made, no create/attach/append or provisional publish.
      final reused = await rig.coordinator.resolveTarget(rig.inputA);
      expect(reused, target);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 1);
      expect(rig.published, hasLength(1));
      expect(rig.driver.inspectCalls, greaterThanOrEqualTo(1));
    });

    test('the mapping archive survives a restart and the same target is reused without re-import', () async {
      final rig = await _Rig.create(useClientPersistence: true);
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');
      await rig.restart();
      expect(rig.store.mappingFor(_keyA())!.sessionId, 'dsh-1');
      expect(rig.store.mappingFor(_keyA())!.expectedBoundary, 12);

      final second = await rig.coordinator.resolveTarget(rig.inputA);
      expect(second, first);
      expect(rig.driver.created, <String>['dsh-1'], reason: 'no re-import');
      expect(rig.driver.createCalls, 1);
      expect(rig.published, hasLength(1));
    });

    test('a failed provisional publish creates nothing and a later retry recovers', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      rig.publishResult = false;
      final failed = await rig.coordinator.resolveTarget(rig.inputA);
      expect(failed, isNull);
      expect(rig.driver.calls, isEmpty, reason: 'never create without binding');
      expect(rig.store.mappingFor(_keyA()), isNull);
      expect(rig.coordinator.currentTarget(rig.inputA), isNull);

      rig.publishResult = true;
      final recovered = await rig.coordinator.resolveTarget(rig.inputA);
      expect(recovered, isNotNull);
      expect(recovered!.sessionGeneration, 1);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.created, hasLength(1));
      expect(rig.driver.created.single, recovered.sessionId);
      expect(rig.store.mappingFor(_keyA())!.sessionGeneration, 1);
      expect(rig.store.mappingFor(_keyA())!.state, OfficialSessionMappingState.active);
    });

    test('a target resolved through a lazy store loader is available after load', () async {
      final rig = await _Rig.create(useClientPersistence: true, useStoreLoader: true);
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      // Before the loader resolves, the synchronous lookup is honestly null.
      expect(rig.coordinator.currentTarget(rig.inputA), isNull);
      final target = await rig.coordinator.resolveTarget(rig.inputA);
      expect(target, isNotNull);
      expect(rig.coordinator.currentTarget(rig.inputA), target);
    });
  });

  group('append supported vs unsupported', () {
    test('append keeps sessionId + sessionGeneration and advances the boundary/watermarks', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.expectedBoundary, 12);

      rig.history.snapshot = _snapshot(
        const <_T>[_T(), _T(), _T()],
        sourceRevision: 1,
      );
      final appended = await rig.coordinator.resolveTarget(rig.inputA);
      expect(appended, isNotNull);
      expect(appended!.sessionId, 'dsh-1');
      expect(appended.sessionGeneration, 1, reason: 'append keeps generation');
      expect(appended.expectedBoundary, 18);
      expect(rig.driver.appendCalls, 1);
      expect(rig.driver.appendExpectedBoundaries, <int>[12]);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.retiredIds, isEmpty);
      expect(rig.driver.attachedIds, <String>['dsh-1']);
      expect(rig.published, hasLength(1), reason: 'no provisional publish for append');

      final mapping = rig.store.mappingFor(_keyA())!;
      expect(mapping.sessionId, 'dsh-1');
      expect(mapping.sessionGeneration, 1);
      expect(mapping.expectedBoundary, 18);
      expect(mapping.sourceCutoffSeq, 7);
      expect(mapping.sourceRevision, 1);
      expect(mapping.seedDigest, 'appended-18');
      expect(rig.store.sourceMapFor(_keyA())!.sources, hasLength(6));
      expect(
        rig.store.sourceMapFor(_keyA())!.sources.last.messageId,
        'a2',
      );
      expect(rig.store.sourceMapFor(_keyA())!.sources.last.eventStart, 15);
      expect(rig.store.sourceMapFor(_keyA())!.sources.last.eventEnd, 15);
      expect(
        rig.driver.sessions['dsh-1']!.events.map((e) => e.seq).toList(),
        List<int>.generate(18, (i) => i),
        reason: 'appended events continue the DSH log sequence',
      );
      expect(rig.coordinator.currentTarget(rig.inputA), appended);

      // A second unchanged resolve reuses; no duplicate append.
      final reused = await rig.coordinator.resolveTarget(rig.inputA);
      expect(reused, appended);
      expect(rig.driver.appendCalls, 1);
      expect(rig.store.mappingFor(_keyA())!.expectedBoundary, 18);

      // Survives restart.
      await rig.restart();
      final afterRestart = await rig.coordinator.resolveTarget(rig.inputA);
      expect(afterRestart, appended);
      expect(rig.driver.appendCalls, 1);
    });

    test('an unsupported append rebuilds a new session + generation and retires the old one', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.driver.appendSupported = false;
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');

      rig.history.snapshot = _snapshot(const <_T>[_T(), _T(), _T()]);
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt, isNotNull);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rebuilt.expectedBoundary, 18);
      expect(rig.driver.appendCalls, 1);
      expect(rig.driver.created, <String>['dsh-1', 'dsh-2']);
      expect(rig.driver.retiredIds, <String>['dsh-1']);
      expect(rig.store.isFenced(_keyA(), sessionId: 'dsh-1'), isTrue);
      expect(rig.store.isFenced(_keyA(), sessionGeneration: 1), isTrue);
      final mapping = rig.store.mappingFor(_keyA())!;
      expect(mapping.state, OfficialSessionMappingState.active);
      expect(mapping.sessionId, 'dsh-2');
      expect(mapping.sessionGeneration, 2);
      expect(mapping.expectedBoundary, 18);
      expect(rig.store.retiredFor(_keyA()).single.sessionId, 'dsh-1');
      // The new generation got its own provisional binding first.
      expect(rig.published, hasLength(2));
      expect(rig.published.last.sessionId, 'dsh-2');
      expect(rig.published.last.expectedBoundary, 0);
    });

    test('a rejected append rebuilds instead of pretending it appended', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');

      rig.driver.appendReject = true;
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt, isNotNull);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rebuilt.expectedBoundary, 12);
      expect(rig.driver.appendCalls, 1);
      expect(rig.driver.retiredIds, <String>['dsh-1']);
      expect(rig.store.mappingFor(_keyA())!.sessionId, 'dsh-2');
    });

    test('a failed old retire survives rebuild in pendingRetires and drains on the next reconcile', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');

      // Old retire fails during the rebuild triggered by a removed old source.
      rig.driver.retireAccepted = false;
      rig.history.snapshot = _snapshot(
        const <_T>[_T(userId: 'u1', aiId: 'a1')],
        cutoffSeq: 5,
      );
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt, isNotNull);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rig.driver.retiredIds, contains('dsh-1'));
      // The new journal keeps the old target as pendingRetires even though the
      // old mapping is now only a tombstone in the mapping store.
      var journal = await rig.journalStore.read(_keyA());
      expect(journal!.sessionId, 'dsh-2');
      expect(journal.stage, OfficialSessionImportStage.published);
      expect(journal.pendingRetires, hasLength(1));
      expect(journal.pendingRetires.single.sessionId, 'dsh-1');
      expect(rig.store.retiredFor(_keyA()).single.sessionId, 'dsh-1');
      expect(rig.driver.sessions.containsKey('dsh-1'), isTrue);

      // Next reconcile retries the old target through the mapping tombstone and
      // PR1 pendingRetires, without touching the current dsh-2 session.
      rig.driver.retireAccepted = true;
      final reused = await rig.coordinator.resolveTarget(rig.inputA);
      expect(reused!.sessionId, 'dsh-2');
      expect(reused.sessionGeneration, 2);
      expect(rig.driver.sessions.containsKey('dsh-1'), isFalse);
      expect(rig.driver.sessions.containsKey('dsh-2'), isTrue);
      journal = await rig.journalStore.read(_keyA());
      expect(journal!.sessionId, 'dsh-2');
      expect(journal.stage, OfficialSessionImportStage.published);
      expect(journal.pendingRetires, isEmpty);
      final lastRetire = rig.driver.retiredIds.last;
      expect(lastRetire, 'dsh-1');
    });
  });

  group('rebuild on history changes', () {
    Future<_Rig> prepared([List<_T> turns = const <_T>[_T(), _T()]]) async {
      final rig = await _Rig.create();
      rig.history.snapshot = _snapshot(turns);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');
      return rig;
    }

    test('an edited/removed old source (selection omits it) rebuilds a new generation', () async {
      final rig = await prepared(
        const <_T>[
          _T(userId: 'u0', aiId: 'a0'),
          _T(userId: 'u1', aiId: 'a1'),
        ],
      );
      addTearDown(rig.dispose);
      // The first turn was edited/recalled: PR1 selection omits it, while the
      // snapshot head/cutoff stays at the same seq.
      rig.history.snapshot = _snapshot(
        const <_T>[_T(userId: 'u1', aiId: 'a1')],
        cutoffSeq: 5,
      );
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt, isNotNull);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rebuilt.expectedBoundary, 6);
      expect(rig.driver.retiredIds, <String>['dsh-1']);
      expect(rig.store.isFenced(_keyA(), sessionId: 'dsh-1'), isTrue);
      expect(
        rig.store.sourceMapFor(_keyA())!.sources.map((s) => s.messageId),
        <String>['u1', 'a1'],
      );
      expect(rig.driver.appendCalls, 0, reason: 'never append a removed source');
    });

    test('a recalled turn (recall before it reaches the old log) rebuilds; it is never appended', () async {
      final rig = await prepared(
        const <_T>[
          _T(userId: 'u0', aiId: 'a0'),
          _T(userId: 'u1', aiId: 'a1'),
        ],
      );
      addTearDown(rig.dispose);
      // Trailing turn recalled: the old log still contains it, the new
      // selection does not. The snapshot head stays at seq 4 -> cutoff 5.
      rig.history.snapshot = _snapshot(
        const <_T>[_T(userId: 'u0', aiId: 'a0')],
        cutoffSeq: 5,
      );
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rebuilt.expectedBoundary, 6);
      expect(rig.driver.appendCalls, 0);
      expect(rig.driver.retiredIds, <String>['dsh-1']);
      expect(
        rig.store.sourceMapFor(_keyA())!.sources.map((s) => s.messageId),
        <String>['u0', 'a0'],
      );
    });

    test('a changed old source revision rebuilds', () async {
      final rig = await prepared(
        const <_T>[
          _T(userId: 'u0', aiId: 'a0'),
          _T(userId: 'u1', aiId: 'a1'),
        ],
      );
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(
        const <_T>[
          _T(userId: 'u0', aiId: 'a0'),
          _T(userId: 'u1', aiId: 'a1', assistantRevision: 2),
        ],
        cutoffSeq: 5,
      );
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rig.driver.appendCalls, 0);
    });

    test('a changed visibility floor rebuilds even with an unchanged prefix', () async {
      final rig = await prepared(const <_T>[_T()]);
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(
        const <_T>[_T(), _T()],
        firstVisibleSeq: 2,
      );
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rig.driver.appendCalls, 0);
    });

    test('artifact accessibility or version change rebuilds; read-ref-only churn reuses', () async {
      const artifact = OfficialHistoryArtifact(
        attachmentId: 'att-1',
        artifactId: 'art-1',
        version: 1,
        name: 'report.pdf',
        mime: 'application/pdf',
        accessible: true,
        refId: 'ref-a',
      );
      final rig = await prepared(const <_T>[_T(artifacts: <OfficialHistoryArtifact>[artifact])]);
      addTearDown(rig.dispose);
      // Ref-only change: same semantics -> reuse.
      rig.history.snapshot = _snapshot(
        const <_T>[
          _T(
            artifacts: <OfficialHistoryArtifact>[
              OfficialHistoryArtifact(
                attachmentId: 'att-1',
                artifactId: 'art-1',
                version: 1,
                name: 'report.pdf',
                mime: 'application/pdf',
                accessible: true,
                refId: 'ref-b',
              ),
            ],
          ),
        ],
      );
      final reused = await rig.coordinator.resolveTarget(rig.inputA);
      expect(reused!.sessionId, 'dsh-1');
      expect(rig.driver.createCalls, 1);

      // Accessibility change -> rebuild.
      rig.history.snapshot = _snapshot(
        const <_T>[
          _T(
            artifacts: <OfficialHistoryArtifact>[
              OfficialHistoryArtifact(
                attachmentId: 'att-1',
                artifactId: 'art-1',
                version: 1,
                name: 'report.pdf',
                mime: 'application/pdf',
                accessible: false,
                refId: 'ref-b',
              ),
            ],
          ),
        ],
      );
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rig.driver.createCalls, 2);
    });
  });

  group('same text, different IDs and watermark-only movement', () {
    test('two turns with identical text but different source IDs are both kept', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(
        const <_T>[
          _T(userId: 'u-same-1', aiId: 'a-same-1', userText: '同一句', aiText: '同一答'),
          _T(userId: 'u-same-2', aiId: 'a-same-2', userText: '同一句', aiText: '同一答'),
        ],
      );
      final target = await rig.coordinator.resolveTarget(rig.inputA);
      expect(target!.expectedBoundary, 12, reason: 'both turns imported');
      final sources = rig.store.sourceMapFor(_keyA())!.sources;
      expect(sources.map((s) => s.messageId).toSet(), <String>{
        'u-same-1',
        'a-same-1',
        'u-same-2',
        'a-same-2',
      });
      expect(
        rig.driver.sessions['dsh-1']!.events
            .where((e) => e.type == 'message')
            .map((e) => e.sourceId),
        containsAll(<String>['u-same-1', 'u-same-2']),
      );
    });

    test('a new same-text source after a prefix appends without collapsing text', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(
        const <_T>[
          _T(userId: 'u-same-1', aiId: 'a-same-1', userText: '同一句', aiText: '同一答'),
        ],
      );
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.expectedBoundary, 6);
      rig.history.snapshot = _snapshot(
        const <_T>[
          _T(userId: 'u-same-1', aiId: 'a-same-1', userText: '同一句', aiText: '同一答'),
          _T(userId: 'u-same-2', aiId: 'a-same-2', userText: '同一句', aiText: '同一答'),
        ],
      );
      final appended = await rig.coordinator.resolveTarget(rig.inputA);
      expect(appended!.sessionId, first.sessionId);
      expect(appended.sessionGeneration, first.sessionGeneration);
      expect(appended.expectedBoundary, 12);
      expect(rig.driver.appendCalls, 1);
      final appendedEvents = rig.driver.sessions['dsh-1']!.events
          .where((e) => e.type == 'message' && e.seq >= 6)
          .map((e) => e.sourceId)
          .toList();
      expect(appendedEvents, <String>['u-same-2', 'a-same-2']);
    });

    test('watermark-only movement with the same selected turns reuses', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()], cutoffSeq: 3, sourceRevision: 1);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      rig.history.snapshot = _snapshot(const <_T>[_T()], cutoffSeq: 9, sourceRevision: 5);
      final second = await rig.coordinator.resolveTarget(rig.inputA);
      expect(second, first);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.appendCalls, 0);
    });
  });

  group('revoke, AI switch and account switch fences', () {
    test('revoking the binding fences the old mapping immediately; no target or old session survives', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      final target = await rig.coordinator.resolveTarget(rig.inputA);
      expect(target, isNotNull);
      expect(rig.coordinator.currentTarget(rig.inputA), target);

      // Live consent revoked (G3a ledger retires the binding).
      rig.model.setDirectState(
        _aiA,
        _ready(
          profileId: _profileA,
          revision: 2,
          enabled: false,
          conversationId: _convA,
        ),
      );
      // Drain the listener's reconcile before resolving again.
      final resolved = await rig.coordinator.resolveTarget(rig.inputA);
      expect(resolved, isNull);
      expect(rig.coordinator.currentTarget(rig.inputA), isNull);
      final mapping = rig.store.mappingFor(_keyA())!;
      expect(mapping.state, OfficialSessionMappingState.revoked);
      expect(rig.store.isFenced(_keyA(), sessionId: 'dsh-1'), isTrue);
      expect(rig.store.isFenced(_keyA(), sessionGeneration: 1), isTrue);
      expect(rig.driver.retiredIds, contains('dsh-1'));
      expect(rig.driver.createCalls, 1, reason: 'no new session after revoke');
      // The old mapping never resurrects even if the same history is resolved.
      expect(rig.coordinator.currentTarget(rig.inputA), isNull);
      expect(rig.published, hasLength(1));
    });

    test('revoking A never retires B; dual-AI mappings stay independent', () async {
      final rig = await _Rig.create(withB: true);
      addTearDown(rig.dispose);
      rig.history.byAiAccount[_aiA] = _snapshot(const <_T>[_T()]);
      rig.history.byAiAccount[_aiB] = _snapshot(
        const <_T>[_T()],
        aiProfile: _profileB,
        aiAccount: _aiB,
        conversation: _convB,
        aiDisplayName: '小汐',
      );
      final targetA = await rig.coordinator.resolveTarget(rig.inputA);
      expect(targetA, isNotNull);
      expect(rig.store.mappingFor(_keyA())!.aiAccountId, _aiA);

      // Switch selection to B and prepare B's mapping (generation 1 for B).
      rig.model.selectStickyAi(_aiB, conversation: _convB);
      final targetB = await rig.coordinator.resolveTarget(rig.inputA);
      expect(targetB, isNotNull);
      expect(targetB!.sessionId, isNot(targetA!.sessionId));
      final String aSession = targetA.sessionId!;
      final String bSession = targetB.sessionId!;
      expect(rig.store.mappingFor(_keyB())!.aiAccountId, _aiB);
      expect(rig.store.mappingFor(_keyB())!.sessionGeneration, 1);

      // Revoke A only (B is selected; A's revocation is non-selected).
      rig.model.setDirectState(
        _aiA,
        _ready(
          profileId: _profileA,
          revision: 2,
          enabled: false,
          conversationId: _convA,
        ),
      );
      // B still resolves (reuses its own session), A's mapping is fenced.
      final resolvedB = await rig.coordinator.resolveTarget(rig.inputA);
      expect(resolvedB, targetB);
      expect(rig.store.mappingFor(_keyA())!.state, OfficialSessionMappingState.revoked);
      expect(rig.store.mappingFor(_keyB())!.state, OfficialSessionMappingState.active);
      expect(rig.store.isFenced(_keyA(), sessionId: aSession), isTrue);
      expect(rig.store.isFenced(_keyB(), sessionId: bSession), isFalse);
      expect(rig.driver.retiredIds, <String>[aSession]);
      expect(rig.coordinator.currentTarget(rig.inputA), targetB);
    });

    test('switching account fences the old owner mapping and never offers it to the new account', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      final target = await rig.coordinator.resolveTarget(rig.inputA);
      expect(target, isNotNull);

      rig.model.switchAccount(_ownerB);
      // A's old mapping is fenced (owner mismatch + ledger retire); B has no
      // binding/history and resolves nothing.
      final resolvedB = await rig.coordinator.resolveTarget(
        rig.inputFor(_ownerB),
      );
      expect(resolvedB, isNull);
      expect(rig.store.mappingFor(_keyA())!.state, isNot(OfficialSessionMappingState.active));
      expect(rig.coordinator.currentTarget(rig.inputA), isNull);
      expect(rig.store.isFenced(_keyA(), sessionId: 'dsh-1'), isTrue);
      expect(rig.driver.retiredIds, contains('dsh-1'));
    });

    test('a revoke during create leaves no active mapping and no target', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      rig.driver.onCreate = () {
        rig.model.setDirectState(
          _aiA,
          _ready(
            profileId: _profileA,
            revision: 2,
            enabled: false,
            conversationId: _convA,
          ),
        );
      };
      final target = await rig.coordinator.resolveTarget(rig.inputA);
      expect(target, isNull);
      final mapping = rig.store.mappingFor(_keyA());
      expect(mapping == null || !mapping.isActive, isTrue);
      expect(rig.coordinator.currentTarget(rig.inputA), isNull);
    });
  });

  group('DSH restart and repair', () {
    test('a runtimeGeneration change with a usable session reuses history without re-import', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      final first = await rig.coordinator.resolveTarget(
        rig.inputFor(_owner, generation: 9),
      );
      final afterRestart = await rig.coordinator.resolveTarget(
        rig.inputFor(_owner, generation: 10),
      );
      expect(afterRestart, first);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.appendCalls, 0);
      expect(rig.driver.attachCalls, 1);
    });

    test('a DSH restart that lost the workspace attach re-attaches the same session ID', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');
      // Simulate a restart where the session log survived but attach did not.
      rig.driver.sessions['dsh-1']!
        ..attached = false
        ..workspaceReady = false
        ..listed = false
        ..followReady = false
        ..firstScreenReady = false;
      final repaired = await rig.coordinator.resolveTarget(
        rig.inputFor(_owner, generation: 10),
      );
      expect(repaired, isNotNull);
      expect(repaired!.sessionId, 'dsh-1');
      expect(repaired.sessionGeneration, 1);
      expect(repaired.expectedBoundary, 12);
      expect(rig.driver.createCalls, 1, reason: 'same ID re-attached, not re-created');
      expect(rig.driver.attachCalls, 2);
      expect(rig.driver.attachedIds, <String>['dsh-1', 'dsh-1']);
      expect(rig.store.mappingFor(_keyA())!.sessionId, 'dsh-1');
      expect(rig.driver.retiredIds, isEmpty);
    });

    test('a session missing after a DSH restart rebuilds a new generation', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');
      rig.driver.sessions.remove('dsh-1'); // lost on restart
      final rebuilt = await rig.coordinator.resolveTarget(
        rig.inputFor(_owner, generation: 10),
      );
      expect(rebuilt, isNotNull);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rebuilt.expectedBoundary, 6);
      expect(rig.driver.created, <String>['dsh-1', 'dsh-2']);
      expect(rig.store.isFenced(_keyA(), sessionId: 'dsh-1'), isTrue);
    });

    test('a shorter durable boundary on the same session rebuilds instead of attaching', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T(), _T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');
      expect(first.expectedBoundary, 12);
      // Complete log but truncated (e.g. DSH rollback lost the tail): it does
      // not cover the mapping's proven boundary.
      rig.driver.sessions['dsh-1']!.boundary = 6;
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt, isNotNull);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rebuilt.expectedBoundary, 12);
      // Only the new session is attached; the old truncated session is never
      // re-attached.
      expect(rig.driver.attachedIds, <String>['dsh-1', 'dsh-2']);
      expect(rig.driver.retiredIds, contains('dsh-1'));
    });

    test('a mismatched seed digest on a usable session rebuilds instead of reusing', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');
      rig.driver.sessions['dsh-1']!.seedDigest = 'b' * 64;
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt, isNotNull);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rig.driver.attachedIds, <String>['dsh-1', 'dsh-2']);
      expect(rig.driver.retiredIds, contains('dsh-1'));
    });

    test('missing readback proof (null seedDigest/boundary) rebuilds fail-closed', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      final first = await rig.coordinator.resolveTarget(rig.inputA);
      expect(first!.sessionId, 'dsh-1');
      rig.driver.sessions['dsh-1']!
        ..seedDigest = null
        ..boundary = null;
      final rebuilt = await rig.coordinator.resolveTarget(rig.inputA);
      expect(rebuilt, isNotNull);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      expect(rig.driver.attachedIds, <String>['dsh-1', 'dsh-2']);
      expect(rig.driver.retiredIds, contains('dsh-1'));
    });
  });

  group('recoverability after a failed final publish', () {
    test('the target is recoverable when the entry final publish fails (journal attached/published)', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      final target = await rig.coordinator.resolveTarget(rig.inputA);
      expect(target, isNotNull);
      // The entry-side final publish is outside the coordinator; simulate it
      // failing and then re-resolving: the same target must come back without
      // creating a second session.
      rig.publishResult = false;
      final recovered = await rig.coordinator.resolveTarget(rig.inputA);
      expect(recovered, target);
      expect(rig.driver.createCalls, 1);
      expect(rig.store.mappingFor(_keyA())!.sessionId, target!.sessionId);
    });

    test('an interrupted prepare journal is adopted with the same session ID on retry', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      rig.history.snapshot = _snapshot(const <_T>[_T()]);
      final selection = rig.history.snapshot!.selection;
      final binding = rig.service.activeBindingFor(_owner, _aiA)!;
      final profile = rig.service.profileFor(_owner, _aiA)!;
      final core = AgentPresetBinding.create(
        presetId: 'jingyu-persona',
        sessionId: 'dsh-1',
        runtimeGeneration: 9,
        ownerAccountId: _owner,
        aiProfileId: _profileA,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        conversationId: _convA,
        personaVersion: profile.persona.version,
        personaDigest: profile.persona.digest,
        authGeneration: binding.authGeneration,
        state: AgentPresetState.active,
        createdAtMs: 900,
        updatedAtMs: 900,
      );
      final seed = buildOfficialHistorySeed(
        metadata: OfficialHistorySeedMetadata(
          ownerAccountId: _owner,
          aiProfileId: _profileA,
          aiAccountId: _aiA,
          aiDisplayName: '小鲸',
          conversationId: _convA,
          personaVersion: profile.persona.version,
          authGeneration: binding.authGeneration,
          sessionGeneration: 1,
          importBatchId: 'batch-1',
          sourceCutoffSeq: selection.sourceCutoffSeq,
          sourceRevision: selection.sourceRevision,
          bindingDigest: core.bindingDigest,
        ),
        turns: selection.turns,
      );
      // Simulate a crash right after the journal was durably registered as
      // 'preparing' (before any driver call): the preallocated ID and seed
      // digest are already on disk.
      await rig.journalStore.write(
        OfficialSessionImportJournal(
          ownerAccountId: _owner,
          aiProfileId: _profileA,
          aiAccountId: _aiA,
          conversationId: _convA,
          sessionId: 'dsh-1',
          sessionGeneration: 1,
          authGeneration: binding.authGeneration,
          personaVersion: profile.persona.version,
          bindingDigest: core.bindingDigest,
          importBatchId: 'batch-1',
          sourceCutoffSeq: selection.sourceCutoffSeq,
          sourceRevision: selection.sourceRevision,
          firstVisibleSeq: selection.firstVisibleSeq,
          seedDigest: seed.digest,
          boundary: 0,
          stage: OfficialSessionImportStage.preparing,
          attempts: 1,
          updatedAtMs: 900,
        ),
      );
      final target = await rig.coordinator.resolveTarget(rig.inputA);
      expect(target, isNotNull);
      expect(target!.sessionId, 'dsh-1', reason: 'preallocated ID adopted, not replaced');
      expect(target.sessionGeneration, 1);
      expect(rig.driver.created, <String>['dsh-1']);
      expect(rig.driver.createCalls, 1);
      final journal = await rig.journalStore.read(_keyA());
      expect(journal!.stage, OfficialSessionImportStage.published);
      expect(journal.importBatchId, 'batch-1');
      expect(rig.store.mappingFor(_keyA())!.importBatchId, 'batch-1');
    });
  });
}
