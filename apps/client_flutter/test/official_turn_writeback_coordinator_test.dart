// R3/G4b write-back coordinator tests.
//
// Real G3a local material service + real G3b preparer/coordinator/mapping store
// + real G4b coordinator and ledger store, with fake history / fake DSH session
// driver / fake committed-turn driver / fake host transport. No host, private
// DSH runtime, model or tool execution.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_history_source.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_provider.dart';
import 'package:client_flutter/features/official_agent/official_session_driver.dart';
import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:client_flutter/features/official_agent/official_session_preparer.dart';
import 'package:client_flutter/features/official_agent/official_session_sync.dart';
import 'package:client_flutter/features/official_agent/official_turn_driver.dart';
import 'package:client_flutter/features/official_agent/official_turn_writeback_coordinator.dart';
import 'package:client_flutter/features/official_agent/official_turn_writeback_store.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/official_agent/official_web_models.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart'
    show R3Error, R3Json, TurnReceipt, TurnSource;
import 'package:jingyu_core/official_session.dart';

import 'official_local_provider_test.dart'
    show FakeLocalAgentSource, ProviderModel;
import 'official_web_screen_test.dart' show fakeRuntimeStatus;

const String _owner = 'owner-1';
const String _aiA = 'ai-account-a';
const String _profileA = 'profile-a';
const String _convA = 'conv-a';
const int _baseMs = 1790000000000;

// ----------------------------------------------------------------- history

final class _FakeHistorySource implements OfficialHistorySource {
  OfficialHistorySourceSnapshot? snapshot;
  int calls = 0;

  @override
  Future<OfficialHistorySourceSnapshot?> loadOfficialHistory({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    String? knownConversationId,
  }) async {
    calls++;
    return snapshot;
  }
}

OfficialHistorySourceSnapshot _snapshot(
  List<OfficialHistorySourceMessage> rows, {
  int? cutoffSeq,
  int? sourceRevision,
  int? firstVisibleSeq,
}) {
  final selection = selectOfficialHistoryTurns(
    messages: rows,
    ownerAccountId: _owner,
    aiProfileId: _profileA,
    aiAccountId: _aiA,
    conversationId: _convA,
    cutoffSeq:
        cutoffSeq ??
        (rows.isEmpty ? 0 : rows.map((r) => r.seq).reduce(math.max) + 1),
    sourceRevision: sourceRevision ?? 0,
    firstVisibleSeq: firstVisibleSeq,
  );
  return OfficialHistorySourceSnapshot(
    selection: selection,
    aiDisplayName: '小鲸',
    grantRevision: 3,
  );
}

/// Two seeded history turns ("称呼我为老板" / "周报要求") at seq 1..4.
List<OfficialHistorySourceMessage> _seedRows() => <OfficialHistorySourceMessage>[
  OfficialHistorySourceMessage(
    messageId: 'u0',
    seq: 1,
    revision: 0,
    role: OfficialHistoryRole.user,
    senderId: _owner,
    text: '称呼我为老板',
    atUtcMs: _baseMs,
  ),
  OfficialHistorySourceMessage(
    messageId: 'a0',
    seq: 2,
    revision: 0,
    role: OfficialHistoryRole.assistant,
    senderId: _aiA,
    text: '好的，老板',
    atUtcMs: _baseMs + 1000,
    replyToMessageId: 'u0',
  ),
  OfficialHistorySourceMessage(
    messageId: 'u1',
    seq: 3,
    revision: 0,
    role: OfficialHistoryRole.user,
    senderId: _owner,
    text: '周报要求：每周五提交',
    atUtcMs: _baseMs + 2000,
  ),
  OfficialHistorySourceMessage(
    messageId: 'a1',
    seq: 4,
    revision: 0,
    role: OfficialHistoryRole.assistant,
    senderId: _aiA,
    text: '收到，每周五提醒你',
    atUtcMs: _baseMs + 3000,
    replyToMessageId: 'u1',
  ),
];

List<OfficialHistorySourceMessage> _extraHistoryRows() =>
    <OfficialHistorySourceMessage>[
      OfficialHistorySourceMessage(
        messageId: 'u-extra',
        seq: 103,
        revision: 0,
        role: OfficialHistoryRole.user,
        senderId: _owner,
        text: '再记一条历史',
        atUtcMs: _baseMs + 9000,
      ),
      OfficialHistorySourceMessage(
        messageId: 'a-extra',
        seq: 104,
        revision: 0,
        role: OfficialHistoryRole.assistant,
        senderId: _aiA,
        text: '已记录',
        atUtcMs: _baseMs + 10000,
        replyToMessageId: 'u-extra',
      ),
    ];

// ----------------------------------------------------------- fake DSH session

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

final class _FakeSessionDriver implements OfficialSessionDriver {
  final Map<String, _FakeSession> sessions = <String, _FakeSession>{};
  final List<String> calls = <String>[];
  final List<String> created = <String>[];
  final List<int> createGenerations = <int>[];
  int inspectCalls = 0;
  int createCalls = 0;
  int attachCalls = 0;
  int retireCalls = 0;
  int appendCalls = 0;

  @override
  Future<OfficialSessionInspection> inspectSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  }) async {
    calls.add('inspect');
    inspectCalls++;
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
    createCalls++;
    created.add(sessionId);
    createGenerations.add(sessionGeneration);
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
    final session = sessions[sessionId];
    if (session == null || !session.exists) {
      return const OfficialSessionAppendReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.notFound,
      );
    }
    session.events.addAll(events);
    session.boundary = expectedBoundary + events.length;
    return OfficialSessionAppendReceipt(
      accepted: true,
      boundary: session.boundary,
      seedDigest: session.seedDigest,
    );
  }
}

// ---------------------------------------------------------- fake turn driver

final class _FakeTurnDriver extends OfficialTurnDriver {
  final Map<String, OfficialCommittedTurn> turns =
      <String, OfficialCommittedTurn>{};
  final List<String> calls = <String>[];
  final Set<String> acked = <String>{};
  int lookups = 0;
  int reads = 0;
  int ackCalls = 0;
  int modelCalls = 0;
  int toolCalls = 0;
  bool available = true;
  bool ackAccepted = true;

  @override
  Future<OfficialTurnReadback> readCommittedTurns({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    String? sinceTurnKey,
  }) async {
    calls.add('readCommittedTurns');
    reads++;
    if (!available) {
      return const OfficialTurnReadback(
        turns: <OfficialCommittedTurn>[],
        errorCode: OfficialTurnDriverReason.runtimeUnavailable,
      );
    }
    return OfficialTurnReadback(
      turns: List<OfficialCommittedTurn>.unmodifiable(turns.values),
    );
  }

  @override
  Future<OfficialTurnReadback> lookupTurn({
    required String account,
    required String turnKey,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  }) async {
    calls.add('lookup:$turnKey');
    lookups++;
    if (!available) {
      return const OfficialTurnReadback(
        turns: <OfficialCommittedTurn>[],
        errorCode: OfficialTurnDriverReason.runtimeUnavailable,
      );
    }
    final turn = turns[turnKey];
    return OfficialTurnReadback(
      turns: turn == null
          ? const <OfficialCommittedTurn>[]
          : <OfficialCommittedTurn>[turn],
    );
  }

  @override
  Future<OfficialTurnAckReceipt> acknowledgeTurn({
    required String account,
    required String turnKey,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  }) async {
    calls.add('ack:$turnKey');
    ackCalls++;
    if (!ackAccepted) {
      return const OfficialTurnAckReceipt(
        accepted: false,
        errorCode: OfficialTurnDriverReason.runtimeUnavailable,
      );
    }
    acked.add(turnKey);
    return OfficialTurnAckReceipt(accepted: true, turnKey: turnKey);
  }
}

// -------------------------------------------------------------- fake transport

final class _FakeTurnTransport implements OfficialTurnTransport {
  final Map<String, OfficialWritebackReceipt> committed =
      <String, OfficialWritebackReceipt>{};
  final Map<String, OfficialWritebackTurnReceipt> turns =
      <String, OfficialWritebackTurnReceipt>{};
  final List<OfficialWritebackRequest> submits = <OfficialWritebackRequest>[];
  final List<String> events = <String>[];
  int submitCalls = 0;
  int readTurnCalls = 0;
  int readOpCalls = 0;
  int _nextSeq = 100;
  Object? throwBeforeSubmit;
  Object? throwAfterCommit;
  bool hideTurnReadback = false;
  bool hideOperationReadback = false;

  /// Simulates the real host route, which carries no target and therefore
  /// computes private-share operation keys with the bound-chat target.
  bool hostKeysBoundForPrivateShare = false;

  OfficialWritebackReceipt? receiptForPart(
    String turnKey,
    OfficialWritebackPart part,
  ) {
    final turn = turns[turnKey];
    if (turn == null) return null;
    return turn.receiptFor(part);
  }

  List<OfficialWritebackReceipt> artifactReceipts(String turnKey) =>
      <OfficialWritebackReceipt>[
        for (final receipt in turns[turnKey]?.receipts ?? const [])
          if (receipt.part == OfficialWritebackPart.artifact) receipt,
      ];

  @override
  Future<OfficialWritebackTurnReceipt> submitTurn(
    OfficialWritebackRequest request,
  ) async {
    submitCalls++;
    submits.add(request);
    events.add('submit:${request.turn.turnKey}:${request.target.wire}');
    final before = throwBeforeSubmit;
    if (before != null) {
      throwBeforeSubmit = null;
      throw before;
    }
    final operations = officialWritebackOperationsForTurn(
      ownerAccountId: request.ownerAccountId,
      aiProfileId: request.aiProfileId,
      conversationId: request.conversationId,
      target:
          hostKeysBoundForPrivateShare &&
              request.target == OfficialWritebackTarget.privateShare
          ? 'bound_private_chat'
          : request.target.wire,
      targetId: request.targetId,
      turn: request.turn,
    );
    final receipts = <OfficialWritebackReceipt>[];
    var duplicate = true;
    for (final op in operations) {
      final existing = committed[op.operationKey];
      if (existing != null) {
        if (existing.digest != op.digest) {
          throw const OfficialTurnTransportException(
            'conflict',
            OfficialWritebackFailureKind.permanent,
          );
        }
        receipts.add(existing);
        continue;
      }
      duplicate = false;
      final seq = _nextSeq++;
      final artifact = op.artifact;
      final receipt = OfficialWritebackReceipt(
        operationKey: op.operationKey,
        part: op.part,
        messageId: 'msg-${op.part.wire}-$seq',
        conversationId: request.conversationId,
        seq: seq,
        stableSourceId: op.stableSourceId,
        turnKey: request.turn.turnKey,
        digest: op.digest,
        sentAt: DateTime.fromMillisecondsSinceEpoch(
          _baseMs + seq,
          isUtc: true,
        ).toIso8601String(),
        artifactId: artifact?.artifactId,
        artifactVersion: artifact?.version,
        attachmentId: artifact == null
            ? null
            : 'att-${artifact.artifactId}-v${artifact.version}',
        name: artifact?.name,
        mime: artifact?.mime,
        size: artifact?.size,
        sha256: artifact?.sha256,
        artifactState: artifact == null ? null : 'available',
      );
      committed[op.operationKey] = receipt;
      receipts.add(receipt);
    }
    final turnReceipt = OfficialWritebackTurnReceipt(
      turnKey: request.turn.turnKey,
      conversationId: request.conversationId,
      receipts: receipts,
      duplicate: duplicate,
    );
    turns[request.turn.turnKey] = turnReceipt;
    final after = throwAfterCommit;
    if (after != null) {
      throwAfterCommit = null;
      throw after;
    }
    return turnReceipt;
  }

  @override
  Future<OfficialWritebackTurnReceipt> readTurnReceipts(
    String aiProfileId,
    String turnKey,
  ) async {
    readTurnCalls++;
    events.add('readTurn:$turnKey');
    if (hideTurnReadback) {
      return OfficialWritebackTurnReceipt(
        turnKey: turnKey,
        conversationId: _convA,
        receipts: const <OfficialWritebackReceipt>[],
      );
    }
    return turns[turnKey] ??
        OfficialWritebackTurnReceipt(
          turnKey: turnKey,
          conversationId: _convA,
          receipts: const <OfficialWritebackReceipt>[],
        );
  }

  @override
  Future<OfficialWritebackReceipt?> readOperationReceipt(
    String aiProfileId,
    String operationKey,
  ) async {
    readOpCalls++;
    events.add('readOp');
    if (hideOperationReadback) return null;
    return committed[operationKey];
  }
}

final class _FakeShareExecutor implements OfficialSharedTurnExecutor {
  final List<OfficialWritebackRequest> requests = <OfficialWritebackRequest>[];
  final List<OfficialPreviewApproval> approvals = <OfficialPreviewApproval>[];
  int deliveries = 0;

  @override
  Future<OfficialWritebackTurnReceipt> deliver({
    required OfficialWritebackRequest request,
    required OfficialPreviewApproval approval,
  }) async {
    deliveries++;
    requests.add(request);
    approvals.add(approval);
    final operations = officialWritebackOperationsForTurn(
      ownerAccountId: request.ownerAccountId,
      aiProfileId: request.aiProfileId,
      conversationId: request.conversationId,
      target: request.target.wire,
      targetId: request.targetId,
      turn: request.turn,
    );
    final receipts = <OfficialWritebackReceipt>[];
    for (var i = 0; i < operations.length; i++) {
      final op = operations[i];
      final artifact = op.artifact;
      receipts.add(
        OfficialWritebackReceipt(
          operationKey: op.operationKey,
          part: op.part,
          messageId: 'share-${op.part.wire}-$i',
          conversationId: request.conversationId,
          seq: 500 + i,
          stableSourceId: op.stableSourceId,
          turnKey: request.turn.turnKey,
          digest: op.digest,
          sentAt: '2026-12-18T12:00:00.000Z',
          artifactId: artifact?.artifactId,
          artifactVersion: artifact?.version,
          attachmentId: artifact == null
              ? null
              : 'share-att-${artifact.artifactId}',
          name: artifact?.name,
          mime: artifact?.mime,
          size: artifact?.size,
          sha256: artifact?.sha256,
          artifactState: artifact == null ? null : 'available',
        ),
      );
    }
    return OfficialWritebackTurnReceipt(
      turnKey: request.turn.turnKey,
      conversationId: request.conversationId,
      receipts: receipts,
    );
  }
}

// -------------------------------------------------------------- turn helpers

String _b64(String text) => base64Encode(utf8.encode(text));

OfficialWritebackArtifact _reportArtifact({
  int version = 1,
  int? baseVersion,
  required String content,
}) {
  final bytes = utf8.encode(content);
  return OfficialWritebackArtifact(
    artifactId: 'weekly-report',
    version: version,
    baseVersion: baseVersion,
    name: '周报.rtf',
    mime: 'application/rtf',
    contentBase64: _b64(content),
    sha256: sha256.convert(bytes).toString(),
    size: bytes.length,
  );
}

OfficialCommittedTurn _committedTurn({
  required String turnKey,
  required String question,
  required String answer,
  required int boundary,
  List<OfficialWritebackArtifact> artifacts = const <OfficialWritebackArtifact>[],
}) => OfficialCommittedTurn(
  turnKey: turnKey,
  question: question,
  answer: answer,
  artifacts: artifacts,
  boundary: boundary,
  occurredAtMs: _baseMs + 5000,
);

R3Json _result({
  required String turnKey,
  String? question,
  required String answer,
  List<OfficialWritebackArtifact>? artifacts,
}) {
  final json = <String, Object?>{
    'turnKey': turnKey,
    'question': ?question,
    'text': answer,
  };
  if (artifacts != null) {
    json['artifacts'] = <Object?>[
      for (final artifact in artifacts) artifact.toJson(),
    ];
  }
  return json;
}

TurnSource _source({
  String source = 'turn-1',
  String sessionId = 'dsh-1',
  int generation = 1,
  int expectedBoundary = 12,
}) => (
  source: source,
  sessionId: sessionId,
  generation: generation,
  expectedBoundary: expectedBoundary,
);

String _key() => officialSessionLogicalKey(_owner, _profileA, _convA);

// ------------------------------------------------------------------------- rig

final class _Rig {
  _Rig({
    required this.model,
    required this.service,
    required this.history,
    required this.driver,
    required this.journalStore,
    required this.mappingPersistence,
    required this.ledgerPersistence,
    required this.turnDriver,
    required this.transport,
    required this.shareExecutor,
    required this.store,
    required this.ledger,
    required this.published,
  });

  final ProviderModel model;
  final OfficialLocalAgentService service;
  final _FakeHistorySource history;
  final _FakeSessionDriver driver;
  final InMemoryOfficialSessionJournalStore journalStore;
  final InMemoryOfficialSessionMappingPersistence mappingPersistence;
  final InMemoryOfficialTurnWritebackPersistence ledgerPersistence;
  final _FakeTurnDriver turnDriver;
  final _FakeTurnTransport transport;
  final _FakeShareExecutor? shareExecutor;
  final OfficialSessionMappingStore store;
  OfficialTurnWritebackStore ledger;
  final List<OfficialUiExpectation> published;

  late OfficialSessionPreparer preparer;
  late OfficialSessionCoordinator sessions;
  late OfficialTurnWritebackCoordinator writeback;
  int now = 1000000;
  int _id = 0;
  int _batch = 0;

  static Future<_Rig> create({bool withShareExecutor = false}) async {
    final model = ProviderModel()
      ..aiAccounts = <ShellOwnedAi>[
        const ShellOwnedAi(accountId: _aiA, displayName: '小鲸', disabled: false),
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
      persona: LocalPersonaSnapshot.fromText(version: 1, text: '人格正文'),
      aiProfileId: _profileA,
    );
    model.setDirectState(
      _aiA,
      ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        profileId: _profileA,
        revision: 1,
        enabled: true,
        conversationId: _convA,
      ),
    );
    service.captureRequest(requestId: 'warm', aiAccountId: _aiA);
    await service.settle();

    final mappingPersistence = InMemoryOfficialSessionMappingPersistence();
    final ledgerPersistence = InMemoryOfficialTurnWritebackPersistence();
    final store = await OfficialSessionMappingStore.load(mappingPersistence);
    final ledger = await OfficialTurnWritebackStore.load(ledgerPersistence);
    final rig = _Rig(
      model: model,
      service: service,
      history: _FakeHistorySource(),
      driver: _FakeSessionDriver(),
      journalStore: InMemoryOfficialSessionJournalStore(),
      mappingPersistence: mappingPersistence,
      ledgerPersistence: ledgerPersistence,
      turnDriver: _FakeTurnDriver(),
      transport: _FakeTurnTransport(),
      shareExecutor: withShareExecutor ? _FakeShareExecutor() : null,
      store: store,
      ledger: ledger,
      published: <OfficialUiExpectation>[],
    );
    rig._buildWriteback();
    rig._buildSessions();
    return rig;
  }

  void _buildWriteback() {
    writeback = OfficialTurnWritebackCoordinator(
      localAgent: service,
      turnDriver: turnDriver,
      transport: transport,
      store: ledger,
      mappingStoreLoader: () async => store,
      nowMs: () => now,
      shareExecutor: shareExecutor,
    );
  }

  void _buildSessions() {
    OfficialSessionCoordinator? coordinatorRef;
    final p = OfficialSessionPreparer(
      historySource: history,
      driver: driver,
      journalStore: journalStore,
      turnWriteback: writeback,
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
    final c = OfficialSessionCoordinator(
      localAgent: service,
      historySource: history,
      preparer: p,
      driver: driver,
      store: store,
      publishBinding: (expectation) async {
        published.add(expectation);
        return true;
      },
      modelListenable: model,
      newSessionId: () => 'dsh-${++_id}',
      nowMs: () => now,
    );
    coordinatorRef = c;
    preparer = p;
    sessions = c;
  }

  /// Reloads the durable ledger from its persistence and rebuilds the G4b
  /// coordinator (the mapping store / session coordinator keep running).
  Future<void> restartWriteback() async {
    writeback.dispose();
    ledger = await OfficialTurnWritebackStore.load(ledgerPersistence);
    _buildWriteback();
    // The G3b preparer still points at the old (disposed) coordinator; rebuild
    // the session stack so its delegate is the fresh one.
    sessions.dispose();
    _buildSessions();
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

  Future<OfficialUiSessionTarget> prepareInitial() async {
    history.snapshot = _snapshot(_seedRows());
    final target = await sessions.resolveTarget(inputA);
    expect(target, isNotNull, reason: 'initial prepare must resolve a target');
    expect(target!.sessionId, 'dsh-1');
    expect(target.sessionGeneration, 1);
    expect(target.expectedBoundary, 12);
    return target;
  }

  /// Registers a committed DSH turn and advances the fake session log boundary.
  void registerTurn(OfficialCommittedTurn turn, {String sessionId = 'dsh-1'}) {
    turnDriver.turns[turn.turnKey] = turn;
    final session = driver.sessions[sessionId];
    if (session != null && (session.boundary ?? 0) < turn.boundary) {
      session.boundary = turn.boundary;
    }
  }

  /// Host history rows for a written-back turn, built exactly from receipts
  /// (the host `GET /owner-direct-history` shape).
  List<OfficialHistorySourceMessage> writtenBackRows(
    String turnKey, {
    required String question,
    required String answer,
    required List<OfficialHistorySourceMessage> seed,
    bool withArtifacts = true,
  }) {
    final q = transport.receiptForPart(turnKey, OfficialWritebackPart.question)!;
    final a = transport.receiptForPart(turnKey, OfficialWritebackPart.answer)!;
    return <OfficialHistorySourceMessage>[
      ...seed,
      OfficialHistorySourceMessage(
        messageId: q.messageId,
        seq: q.seq,
        revision: 0,
        role: OfficialHistoryRole.user,
        senderId: _owner,
        text: question,
        atUtcMs: DateTime.parse(q.sentAt).toUtc().millisecondsSinceEpoch,
      ),
      OfficialHistorySourceMessage(
        messageId: a.messageId,
        seq: a.seq,
        revision: 0,
        role: OfficialHistoryRole.assistant,
        senderId: _aiA,
        text: answer,
        atUtcMs: DateTime.parse(a.sentAt).toUtc().millisecondsSinceEpoch,
        replyToMessageId: q.messageId,
        artifacts: withArtifacts
            ? <OfficialHistoryArtifact>[
                for (final receipt in transport.artifactReceipts(turnKey))
                  OfficialHistoryArtifact(
                    attachmentId: receipt.attachmentId!,
                    artifactId: receipt.artifactId,
                    version: receipt.artifactVersion,
                    name: receipt.name!,
                    mime: receipt.mime!,
                    accessible: receipt.artifactState == 'available',
                  ),
              ]
            : const <OfficialHistoryArtifact>[],
      ),
    ];
  }

  Future<void> dispose() async {
    writeback.dispose();
    sessions.dispose();
    service.dispose();
  }
}

/// Commits the standard first turn (question + answer + RTF artifact v1) and
/// returns the B1 receipt.
Future<TurnReceipt> _commitFirstTurn(
  _Rig rig, {
  int boundary = 18,
  int expectedBoundary = 12,
}) {
  rig.registerTurn(
    _committedTurn(
      turnKey: 'turn-1',
      question: '帮我写本周周报',
      answer: '周报已生成',
      boundary: boundary,
      artifacts: <OfficialWritebackArtifact>[
        _reportArtifact(content: 'v1-first-page'),
      ],
    ),
  );
  return rig.writeback.commitTurn(
    _source(expectedBoundary: expectedBoundary),
    _result(
      turnKey: 'turn-1',
      question: '帮我写本周周报',
      answer: '周报已生成',
    ),
  );
}

Matcher _r3Error(String code) => throwsA(
  isA<R3Error>().having((error) => error.code, 'code', code),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('bound write-back and G3b reuse', () {
    test('a bound turn writes question+answer+artifact v1, records receipts/versions/ack and updates the mapping/sourceMap', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      expect(rig.transport.submitCalls, 0);

      final receipt = await _commitFirstTurn(rig);
      expect(receipt.messages, hasLength(2));
      expect(receipt.artifacts, <String, String>{
        'weekly-report': 'att-weekly-report-v1',
      });
      final questionSourceId = 'turn-1:question';
      final answerSourceId = 'turn-1:answer';
      expect(receipt.messages.keys, containsAll(<String>[questionSourceId, answerSourceId]));

      // Transport called once with the stable op keys (question, answer, artifact).
      expect(rig.transport.submitCalls, 1);
      final submitted = rig.transport.submits.single;
      expect(submitted.target, OfficialWritebackTarget.boundPrivateChat);
      expect(submitted.sessionId, 'dsh-1');
      expect(submitted.sessionGeneration, 1);
      expect(submitted.authGeneration, 1);
      final expectedOps = officialWritebackOperationsForTurn(
        ownerAccountId: _owner,
        aiProfileId: _profileA,
        conversationId: _convA,
        turn: submitted.turn,
      );
      expect(expectedOps, hasLength(3));
      expect(expectedOps.map((op) => op.part), <OfficialWritebackPart>[
        OfficialWritebackPart.question,
        OfficialWritebackPart.answer,
        OfficialWritebackPart.artifact,
      ]);
      // Artifact bytes came from the fake DSH driver (`lookupTurn`), not the
      // B1 result, and were forwarded inline.
      expect(submitted.turn.artifacts.single.contentBase64, _b64('v1-first-page'));

      final key = _key();
      final ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.receipts, hasLength(3));
      expect(ledger.receipts.keys, unorderedEquals(expectedOps.map((op) => op.operationKey)));
      expect(ledger.artifactVersions, <String, int>{'weekly-report': 1});
      expect(ledger.outbox, isEmpty, reason: 'confirmed entries leave the outbox');
      expect(ledger.ackedTurnKeys, contains('turn-1'));
      expect(ledger.pendingAcks, isEmpty);
      expect(ledger.mappingUpdates, isEmpty, reason: 'mapping checkpoint applied');
      final artifactReceipt = ledger.receipts.values.firstWhere(
        (r) => r.part == OfficialWritebackPart.artifact,
      );
      expect(artifactReceipt.artifactId, 'weekly-report');
      expect(artifactReceipt.artifactVersion, 1);
      expect(artifactReceipt.attachmentId, 'att-weekly-report-v1');
      expect(artifactReceipt.artifactState, 'available');

      // Mapping/sourceMap updated in one checkpoint, same generation/binding.
      final mapping = rig.store.mappingFor(key)!;
      expect(mapping.state, OfficialSessionMappingState.active);
      expect(mapping.sessionId, 'dsh-1');
      expect(mapping.sessionGeneration, 1);
      expect(mapping.expectedBoundary, 18);
      final qReceipt = ledger.receipts.values.firstWhere(
        (r) => r.part == OfficialWritebackPart.question,
      );
      final aReceipt = ledger.receipts.values.firstWhere(
        (r) => r.part == OfficialWritebackPart.answer,
      );
      expect(mapping.sourceCutoffSeq, artifactReceipt.seq + 1);
      expect(mapping.sourceRevision, 0);
      expect(mapping.seedDigest, isNotEmpty);
      final sources = rig.store.sourceMapFor(key)!.sources;
      expect(sources, hasLength(6), reason: '2 seed turns + written-back turn');
      expect(sources[4].messageId, qReceipt.messageId);
      expect(sources[5].messageId, aReceipt.messageId);
      expect(sources[4].role, OfficialHistoryRole.user);
      expect(sources[5].role, OfficialHistoryRole.assistant);
      expect(sources[4].seq, qReceipt.seq);
      expect(sources[5].seq, aReceipt.seq);

      // The fake DSH driver only saw reads + the ack; no model/tool invocation.
      expect(rig.turnDriver.modelCalls, 0);
      expect(rig.turnDriver.toolCalls, 0);
      expect(rig.turnDriver.ackCalls, 1);
      expect(rig.turnDriver.acked, contains('turn-1'));
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.appendCalls, 0);
    });

    test('a driver-only committed turn (empty B1 result) is written back with the driver artifacts', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      // The committed turn (with real artifact bytes) exists only in the fake
      // DSH driver; the B1 result carries no parts at all.
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
          boundary: 18,
          artifacts: <OfficialWritebackArtifact>[
            _reportArtifact(content: 'v1-first-page'),
          ],
        ),
      );
      final receipt = await rig.writeback.commitTurn(
        _source(),
        const <String, Object?>{},
      );
      expect(receipt.messages, hasLength(2));
      expect(receipt.artifacts, <String, String>{
        'weekly-report': 'att-weekly-report-v1',
      });
      expect(rig.transport.submitCalls, 1);
      final submitted = rig.transport.submits.single;
      expect(submitted.turn.question, '帮我写本周周报');
      expect(submitted.turn.answer, '周报已生成');
      expect(submitted.turn.artifacts.single.contentBase64, _b64('v1-first-page'));
      expect(rig.ledger.ledgerFor(_key())!.receipts, hasLength(3));
      expect(rig.store.mappingFor(_key())!.expectedBoundary, 18);
    });

    test('the written-back turn in host history is reuse: no append, no new session/generation', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      await _commitFirstTurn(rig);
      final key = _key();
      final mappingBefore = rig.store.mappingFor(key)!;
      final publishedBefore = rig.published.length;

      // The host history now contains the written-back turn exactly as the
      // receipts describe it (same ids/seq/sentAt/artifact state).
      rig.history.snapshot = _snapshot(
        rig.writtenBackRows(
          'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
          seed: _seedRows(),
        ),
        cutoffSeq: 103,
      );
      final target = await rig.sessions.resolveTarget(rig.inputA);
      expect(target, isNotNull);
      expect(target!.sessionId, 'dsh-1');
      expect(target.sessionGeneration, 1, reason: 'reuse keeps the generation');
      expect(target.expectedBoundary, 18);
      expect(rig.driver.appendCalls, 0, reason: 'no appendSeededEvents');
      expect(rig.driver.createCalls, 1, reason: 'no new session');
      expect(rig.driver.attachCalls, 1, reason: 'no re-attach needed');
      expect(rig.driver.retireCalls, 0);
      expect(rig.published.length, publishedBefore, reason: 'no new binding published');
      final mappingAfter = rig.store.mappingFor(key)!;
      expect(mappingAfter.sessionId, mappingBefore.sessionId);
      expect(mappingAfter.sessionGeneration, mappingBefore.sessionGeneration);
      expect(mappingAfter.expectedBoundary, 18);
      expect(mappingAfter.sourceRevision, mappingBefore.sourceRevision);
      expect(mappingAfter.seedDigest, mappingBefore.seedDigest);
      expect(mappingAfter.authGeneration, mappingBefore.authGeneration);
      expect(rig.sessions.currentTarget(rig.inputA), target);
      // A second resolve stays reuse without any driver append/create.
      final again = await rig.sessions.resolveTarget(rig.inputA);
      expect(again, target);
      expect(rig.driver.appendCalls, 0);
      expect(rig.driver.createCalls, 1);
    });
  });

  group('replay, restart and ACK loss', () {
    test('replaying the same turn (same or other generation) returns the same receipts without extra transport or model/tool calls', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      final first = await _commitFirstTurn(rig);
      final key = _key();
      final sourcesAfterFirst = rig.store.sourceMapFor(key)!.sources.length;
      expect(rig.transport.submitCalls, 1);
      expect(rig.turnDriver.ackCalls, 1);

      final replay = await rig.writeback.commitTurn(
        _source(),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
        ),
      );
      expect(replay.messages, first.messages);
      expect(replay.artifacts, first.artifacts);
      expect(rig.transport.submitCalls, 1, reason: 'no extra submit');
      expect(rig.ledger.ledgerFor(key)!.receipts, hasLength(3));
      expect(rig.store.sourceMapFor(key)!.sources.length, sourcesAfterFirst);
      expect(rig.turnDriver.ackCalls, 1, reason: 'already acked');
      expect(rig.turnDriver.modelCalls, 0);
      expect(rig.turnDriver.toolCalls, 0);
      expect(rig.driver.createCalls, 1);

      // Same stable business keys also match when the DSH generation differs.
      final crossGeneration = await rig.writeback.commitTurn(
        _source(generation: 2, expectedBoundary: 18),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
        ),
      );
      expect(crossGeneration.messages, first.messages);
      expect(crossGeneration.artifacts, first.artifacts);
      expect(rig.transport.submitCalls, 1);
    });

    test('a restarted ledger still returns committed receipts without resubmitting', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      final first = await _commitFirstTurn(rig);
      await rig.restartWriteback();
      expect(rig.ledger.ledgerFor(_key())!.receipts, hasLength(3));
      final replay = await rig.writeback.commitTurn(
        _source(),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
        ),
      );
      expect(replay.messages, first.messages);
      expect(replay.artifacts, first.artifacts);
      expect(rig.transport.submitCalls, 1);
      expect(rig.turnDriver.ackCalls, 1);
    });

    test('ACK lost after host commit: receipts are read back (per operation) and the turn is not resubmitted', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
          boundary: 18,
          artifacts: <OfficialWritebackArtifact>[
            _reportArtifact(content: 'v1-first-page'),
          ],
        ),
      );
      rig.transport.throwAfterCommit = TimeoutException('ack lost');
      await expectLater(
        rig.writeback.commitTurn(
          _source(),
          _result(
            turnKey: 'turn-1',
            question: '帮我写本周周报',
            answer: '周报已生成',
          ),
        ),
        throwsA(isA<R3Error>()),
      );
      expect(rig.transport.submitCalls, 1);
      final key = _key();
      var ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.receipts, isEmpty, reason: 'no ack, no receipt recorded yet');
      expect(ledger.outbox, hasLength(3));
      expect(
        ledger.outbox.values.every(
          (entry) => entry.state == OfficialTurnOutboxState.unknown,
        ),
        isTrue,
      );
      expect(ledger.outbox.values.first.attempts, 1);

      // Hide the turn-level readback: the per-operation readback must adopt the
      // original receipts. The next commit reconciles before any retry.
      rig.transport.hideTurnReadback = true;
      final recovered = await rig.writeback.commitTurn(
        _source(),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
        ),
      );
      expect(rig.transport.submitCalls, 1, reason: 'no resubmission');
      expect(rig.transport.readOpCalls, greaterThanOrEqualTo(3));
      expect(recovered.messages, hasLength(2));
      ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.receipts, hasLength(3));
      expect(ledger.outbox, isEmpty);
      expect(ledger.artifactVersions, <String, int>{'weekly-report': 1});
      expect(ledger.ackedTurnKeys, contains('turn-1'));
      final mapping = rig.store.mappingFor(key)!;
      expect(mapping.expectedBoundary, 18);
      expect(rig.store.sourceMapFor(key)!.sources, hasLength(6));
    });

    test('transient failure backs off, then retryPending retries the SAME operation keys and completes', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
          boundary: 18,
          artifacts: <OfficialWritebackArtifact>[
            _reportArtifact(content: 'v1-first-page'),
          ],
        ),
      );
      rig.transport.throwBeforeSubmit = const OfficialTurnTransportException(
        'unavailable',
        OfficialWritebackFailureKind.transient,
      );
      final result = _result(
        turnKey: 'turn-1',
        question: '帮我写本周周报',
        answer: '周报已生成',
      );
      await expectLater(
        rig.writeback.commitTurn(_source(), result),
        _r3Error('unavailable'),
      );
      expect(rig.transport.submitCalls, 1);
      final key = _key();
      var ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.outbox, hasLength(3));
      expect(
        ledger.outbox.values.every(
          (entry) =>
              entry.state == OfficialTurnOutboxState.pending &&
              entry.attempts == 1 &&
              entry.nextAttemptAtMs == rig.now + 2000,
        ),
        isTrue,
      );

      // Before the 2s backoff expires nothing is submitted.
      await expectLater(
        rig.writeback.commitTurn(_source(), result),
        _r3Error('retry_backoff'),
      );
      expect(rig.transport.submitCalls, 1);
      expect(await rig.writeback.retryPending(), 0);
      expect(rig.transport.submitCalls, 1);

      rig.now += 2000;
      final resolved = await rig.writeback.retryPending();
      expect(resolved, 1);
      expect(rig.transport.submitCalls, 2);
      // Same stable operation keys on both attempts (no new keys for retries).
      expect(
        rig.transport.submits[0].turn.turnKey,
        rig.transport.submits[1].turn.turnKey,
      );
      final firstOps = officialWritebackOperationsForTurn(
        ownerAccountId: _owner,
        aiProfileId: _profileA,
        conversationId: _convA,
        turn: rig.transport.submits[0].turn,
      );
      final secondOps = officialWritebackOperationsForTurn(
        ownerAccountId: _owner,
        aiProfileId: _profileA,
        conversationId: _convA,
        turn: rig.transport.submits[1].turn,
      );
      expect(
        firstOps.map((op) => op.operationKey),
        secondOps.map((op) => op.operationKey),
      );
      ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.receipts, hasLength(3));
      expect(ledger.outbox, isEmpty);
      expect(rig.store.mappingFor(key)!.expectedBoundary, 18);
      expect(rig.store.sourceMapFor(key)!.sources, hasLength(6));
      expect(rig.turnDriver.acked, contains('turn-1'));
    });

    test('five transient attempts then stop; permanent/conflict failures stop immediately', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
          boundary: 18,
        ),
      );
      final result = _result(
        turnKey: 'turn-1',
        question: '帮我写本周周报',
        answer: '周报已生成',
      );
      const failure = OfficialTurnTransportException(
        'unavailable',
        OfficialWritebackFailureKind.transient,
      );
      for (var attempt = 1; attempt <= 5; attempt++) {
        rig.transport.throwBeforeSubmit = failure;
        await expectLater(
          rig.writeback.commitTurn(_source(), result),
          throwsA(isA<R3Error>()),
        );
        expect(rig.transport.submitCalls, attempt);
        rig.now += 100000;
      }
      final key = _key();
      var ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.receipts, isEmpty);
      expect(ledger.outbox.values.first.attempts, 5);
      expect(ledger.outbox.values.first.nextAttemptAtMs, isNull);
      expect(ledger.outbox.values.first.lastErrorCode, 'retry_exhausted');
      // Exhausted: neither another commit nor retryPending submits.
      rig.now += 1000000;
      await expectLater(
        rig.writeback.commitTurn(_source(), result),
        _r3Error('retry_exhausted'),
      );
      expect(await rig.writeback.retryPending(), 0);
      expect(rig.transport.submitCalls, 5);

      // A permanent conflict-class failure is not retried and drops the queue.
      final rig2 = await _Rig.create();
      addTearDown(rig2.dispose);
      await rig2.prepareInitial();
      rig2.registerTurn(
        _committedTurn(
          turnKey: 'turn-2',
          question: '冲突问题',
          answer: '冲突答复',
          boundary: 18,
        ),
      );
      rig2.transport.throwBeforeSubmit = const OfficialTurnTransportException(
        'conflict',
        OfficialWritebackFailureKind.permanent,
      );
      await expectLater(
        rig2.writeback.commitTurn(
          _source(source: 'turn-2'),
          _result(turnKey: 'turn-2', question: '冲突问题', answer: '冲突答复'),
        ),
        _r3Error('conflict'),
      );
      expect(rig2.transport.submitCalls, 1);
      expect(rig2.ledger.ledgerFor(_key())!.outbox, isEmpty);
      rig2.now += 1000000;
      expect(await rig2.writeback.retryPending(), 0);
      expect(rig2.transport.submitCalls, 1);
    });
  });

  group('artifact versions', () {
    test('artifact v2 with baseVersion=1 is accepted after v1; v1 is retained and history reuses', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      await _commitFirstTurn(rig);
      final key = _key();

      final v2 = _reportArtifact(
        version: 2,
        baseVersion: 1,
        content: 'v2-page-2-table',
      );
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-2',
          question: '第二页改表格',
          answer: '已改为表格',
          boundary: 24,
          artifacts: <OfficialWritebackArtifact>[v2],
        ),
      );
      final receipt = await rig.writeback.commitTurn(
        _source(
          source: 'turn-2',
          expectedBoundary: 18,
        ),
        _result(
          turnKey: 'turn-2',
          question: '第二页改表格',
          answer: '已改为表格',
          artifacts: <OfficialWritebackArtifact>[v2],
        ),
      );
      expect(receipt.artifacts, <String, String>{
        'weekly-report': 'att-weekly-report-v2',
      });
      expect(rig.transport.submitCalls, 2);
      final ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.artifactVersions, <String, int>{'weekly-report': 2});
      final artifactReceipts = ledger.receipts.values
          .where((r) => r.part == OfficialWritebackPart.artifact)
          .toList();
      expect(artifactReceipts, hasLength(2));
      expect(
        artifactReceipts.map((r) => r.artifactVersion),
        unorderedEquals(<int>[1, 2]),
      );
      expect(
        ledger.receipts.values
            .any((r) => r.artifactVersion == 1 && r.attachmentId == 'att-weekly-report-v1'),
        isTrue,
        reason: 'v1 receipt retained',
      );
      final mapping = rig.store.mappingFor(key)!;
      expect(mapping.expectedBoundary, 24);
      expect(rig.store.sourceMapFor(key)!.sources, hasLength(8));

      // Host history now has both written-back turns; the plan is still reuse.
      final rows = <OfficialHistorySourceMessage>[
        ...rig.writtenBackRows(
          'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
          seed: _seedRows(),
        ),
      ];
      final withTurn2 = rig.writtenBackRows(
        'turn-2',
        question: '第二页改表格',
        answer: '已改为表格',
        seed: rows,
      );
      rig.history.snapshot = _snapshot(withTurn2, cutoffSeq: 106);
      final target = await rig.sessions.resolveTarget(rig.inputA);
      expect(target, isNotNull);
      expect(target!.sessionId, 'dsh-1');
      expect(target.sessionGeneration, 1);
      expect(target.expectedBoundary, 24);
      expect(rig.driver.appendCalls, 0);
      expect(rig.driver.createCalls, 1);
    });

    test('stale baseVersion and same-version different content are rejected without network', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      await _commitFirstTurn(rig);
      final key = _key();

      // v3 claiming baseVersion=2 while the current version is 1: stale base,
      // rejected before any network call.
      final ahead = _reportArtifact(
        version: 3,
        baseVersion: 2,
        content: 'v3-ahead-of-current',
      );
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-3',
          question: '第三版',
          answer: '第三版已生成',
          boundary: 30,
          artifacts: <OfficialWritebackArtifact>[ahead],
        ),
      );
      await expectLater(
        rig.writeback.commitTurn(
          _source(source: 'turn-3', expectedBoundary: 18),
          _result(
            turnKey: 'turn-3',
            question: '第三版',
            answer: '第三版已生成',
            artifacts: <OfficialWritebackArtifact>[ahead],
          ),
        ),
        _r3Error('artifact_version_conflict'),
      );
      expect(rig.transport.submitCalls, 1, reason: 'no network on version conflict');
      expect(
        rig.ledger.ledgerFor(key)!.artifactVersions,
        <String, int>{'weekly-report': 1},
      );

      // v2 with baseVersion=1 is valid when the current version is 1.
      final v2 = _reportArtifact(
        version: 2,
        baseVersion: 1,
        content: 'v2-page-2-table',
      );
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-2',
          question: '第二页改表格',
          answer: '已改为表格',
          boundary: 24,
          artifacts: <OfficialWritebackArtifact>[v2],
        ),
      );
      await rig.writeback.commitTurn(
        _source(source: 'turn-2', expectedBoundary: 18),
        _result(
          turnKey: 'turn-2',
          question: '第二页改表格',
          answer: '已改为表格',
          artifacts: <OfficialWritebackArtifact>[v2],
        ),
      );
      expect(rig.transport.submitCalls, 2);

      // Same stable keys + different content digest is a conflict.
      await expectLater(
        rig.writeback.commitTurn(
          _source(source: 'turn-2', expectedBoundary: 24),
          _result(
            turnKey: 'turn-2',
            question: '第二页改表格',
            answer: '不同的答复',
            artifacts: <OfficialWritebackArtifact>[v2],
          ),
        ),
        _r3Error('conflict'),
      );
      expect(rig.transport.submitCalls, 2);
      final ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.artifactVersions, <String, int>{'weekly-report': 2});
      expect(ledger.receipts, hasLength(6));
    });
  });

  group('standalone and authorization fences', () {
    test('an unknown/standalone session returns an empty receipt with zero transport, driver or ledger writes', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      expect(rig.ledger.ledgerFor(_key()), isNull);
      final receipt = await rig.writeback.commitTurn(
        _source(
          source: 'turn-standalone',
          sessionId: 'dsh-standalone',
          generation: 1,
          expectedBoundary: 0,
        ),
        _result(
          turnKey: 'turn-standalone',
          question: '独立会话问题',
          answer: '独立会话答复',
        ),
      );
      expect(receipt.messages, isEmpty);
      expect(receipt.artifacts, isEmpty);
      expect(rig.transport.submitCalls, 0);
      expect(rig.transport.readTurnCalls, 0);
      expect(rig.turnDriver.calls, isEmpty);
      expect(rig.ledger.ledgers, isEmpty);
      // The bound session is untouched.
      final target = await rig.sessions.resolveTarget(rig.inputA);
      expect(target!.sessionId, 'dsh-1');
      expect(rig.driver.createCalls, 1);
    });

    test('revoked binding rejects a new writeback; committed receipts replay as duplicate', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      final first = await _commitFirstTurn(rig);
      expect(rig.transport.submitCalls, 1);
      await rig.service.revokeLocalAccount(_owner);
      await Future<void>.delayed(Duration.zero);
      await rig.service.settle();

      await expectLater(
        rig.writeback.commitTurn(
          _source(source: 'turn-2', expectedBoundary: 18),
          _result(turnKey: 'turn-2', question: '新问题', answer: '新答复'),
        ),
        throwsA(
          isA<R3Error>().having(
            (error) => error.code,
            'code',
            anyOf('revoked', 'stale_generation'),
          ),
        ),
      );
      expect(rig.transport.submitCalls, 1, reason: 'revoked never submits');

      final replay = await rig.writeback.commitTurn(
        _source(),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
        ),
      );
      expect(replay.messages, first.messages);
      expect(replay.artifacts, first.artifacts);
      expect(rig.transport.submitCalls, 1, reason: 'duplicate replay is not a new write');
    });

    test('account swap rejects a new writeback; committed receipts replay as duplicate', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      final first = await _commitFirstTurn(rig);
      rig.model.switchAccount('owner-2');
      await Future<void>.delayed(Duration.zero);
      await rig.service.settle();

      await expectLater(
        rig.writeback.commitTurn(
          _source(source: 'turn-2', expectedBoundary: 18),
          _result(turnKey: 'turn-2', question: '新问题', answer: '新答复'),
        ),
        throwsA(
          isA<R3Error>().having(
            (error) => error.code,
            'code',
            anyOf('revoked', 'stale_generation'),
          ),
        ),
      );
      expect(rig.transport.submitCalls, 1);
      final replay = await rig.writeback.commitTurn(
        _source(),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
        ),
      );
      expect(replay.messages, first.messages);
      expect(rig.transport.submitCalls, 1);
    });

    test('persona change rejects a new writeback; committed receipts replay as duplicate', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      final first = await _commitFirstTurn(rig);
      await rig.service.upsertLocalProfile(
        ownerAccountId: _owner,
        aiAccountId: _aiA,
        aiDisplayName: '小鲸',
        persona: LocalPersonaSnapshot.fromText(version: 2, text: '新人格正文'),
        aiProfileId: _profileA,
      );
      rig.service.captureRequest(requestId: 'warm2', aiAccountId: _aiA);
      await Future<void>.delayed(Duration.zero);
      await rig.service.settle();

      await expectLater(
        rig.writeback.commitTurn(
          _source(source: 'turn-2', expectedBoundary: 18),
          _result(turnKey: 'turn-2', question: '新问题', answer: '新答复'),
        ),
        throwsA(
          isA<R3Error>().having(
            (error) => error.code,
            'code',
            anyOf('revoked', 'stale_generation'),
          ),
        ),
      );
      expect(rig.transport.submitCalls, 1);
      final replay = await rig.writeback.commitTurn(
        _source(),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
        ),
      );
      expect(replay.messages, first.messages);
      expect(rig.transport.submitCalls, 1);
    });

    test('old generation: pending entries are never submitted; committed receipts still replay as duplicate', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      final first = await _commitFirstTurn(rig);
      final key = _key();

      // A second turn fails transiently and stays pending under generation 1.
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-pending',
          question: '待同步问题',
          answer: '待同步答复',
          boundary: 24,
        ),
      );
      rig.transport.throwBeforeSubmit = const OfficialTurnTransportException(
        'unavailable',
        OfficialWritebackFailureKind.transient,
      );
      await expectLater(
        rig.writeback.commitTurn(
          _source(source: 'turn-pending', expectedBoundary: 18),
          _result(
            turnKey: 'turn-pending',
            question: '待同步问题',
            answer: '待同步答复',
          ),
        ),
        _r3Error('unavailable'),
      );
      expect(rig.transport.submitCalls, 2);
      expect(rig.ledger.ledgerFor(key)!.outbox, isNotEmpty);
      final pendingOpKeys = rig.ledger
          .ledgerFor(key)!
          .outbox
          .keys
          .toSet();

      // Host history gains a new turn (and includes turn-1): rebuild to gen 2.
      final rows = <OfficialHistorySourceMessage>[
        ...rig.writtenBackRows(
          'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
          seed: _seedRows(),
        ),
        ..._extraHistoryRows(),
      ];
      rig.history.snapshot = _snapshot(
        rows,
        cutoffSeq: 105,
        firstVisibleSeq: 1,
      );
      final rebuilt = await rig.sessions.resolveTarget(rig.inputA);
      expect(rebuilt, isNotNull);
      expect(rebuilt!.sessionId, 'dsh-2');
      expect(rebuilt.sessionGeneration, 2);
      final mapping = rig.store.mappingFor(key)!;
      expect(mapping.sessionGeneration, 2);
      expect(rig.store.retiredFor(key), isNotEmpty);
      expect(rig.driver.createCalls, 2);

      // The pending old-generation entry is dropped without any submit.
      rig.now += 100000;
      final resolved = await rig.writeback.retryPending();
      expect(resolved, greaterThanOrEqualTo(1));
      expect(rig.transport.submitCalls, 2, reason: 'stale pending never submitted');
      expect(rig.ledger.ledgerFor(key)!.outbox, isEmpty);
      expect(rig.ledger.ledgerFor(key)!.receipts, hasLength(3));

      // A new writeback under the retired generation is rejected.
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-new',
          question: '旧代问题',
          answer: '旧代答复',
          boundary: 30,
        ),
      );
      await expectLater(
        rig.writeback.commitTurn(
          _source(source: 'turn-new', expectedBoundary: 24),
          _result(turnKey: 'turn-new', question: '旧代问题', answer: '旧代答复'),
        ),
        _r3Error('stale_generation'),
      );
      expect(rig.transport.submitCalls, 2);

      // A committed turn still replays by its stable business keys.
      final replay = await rig.writeback.commitTurn(
        _source(expectedBoundary: 18),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成',
        ),
      );
      expect(replay.messages, first.messages);
      expect(rig.transport.submitCalls, 2);
      expect(pendingOpKeys, isNotEmpty);
    });
  });

  group('preview-approved shares', () {
    Future<(OfficialWritebackPreview, OfficialPreviewApproval)> approvedPreview(
      _Rig rig, {
      OfficialWritebackTarget target = OfficialWritebackTarget.privateShare,
      String? targetId,
      String turnKey = 'turn-share',
      String question = '分享一下',
      String answer = '分享内容',
      int ttlMs = 120000,
      int expectedBoundary = 12,
    }) async {
      final source = _source(source: turnKey, expectedBoundary: expectedBoundary);
      final result = _result(turnKey: turnKey, question: question, answer: answer);
      final preview = await rig.writeback.previewSharedTurn(
        source: source,
        result: result,
        target: target,
        targetId: targetId,
        ttlMs: ttlMs,
      );
      final pending = await rig.writeback.requestSharedApproval(
        preview: preview,
        approvalId: 'ap-$turnKey',
        ownerAccountId: _owner,
      );
      final approval = decideOfficialPreviewApproval(
        pending,
        actorId: _owner,
        decision: 'once',
        nowMs: rig.now,
      );
      return (preview, approval);
    }

    test('deny, expired, changed target and changed content all write nothing', () async {
      final rig = await _Rig.create(withShareExecutor: true);
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      final key = _key();
      final source = _source(source: 'turn-share', expectedBoundary: 12);
      final result = _result(
        turnKey: 'turn-share',
        question: '分享一下',
        answer: '分享内容',
      );

      // Owner deny: denied before any consumption or network.
      await expectLater(
        rig.writeback.commitSharedTurnWithOwnerDecision(
          source: source,
          result: result,
          target: OfficialWritebackTarget.privateShare,
          approvalId: 'ap-deny',
          ownerAccountId: _owner,
          decision: 'deny',
        ),
        _r3Error('approval_denied'),
      );
      expect(rig.transport.submitCalls, 0);
      expect(rig.ledger.ledgerFor(key), isNull, reason: 'deny writes nothing');

      // Wrong owner cannot request/decide a share.
      await expectLater(
        rig.writeback.commitSharedTurnWithOwnerDecision(
          source: source,
          result: result,
          target: OfficialWritebackTarget.privateShare,
          approvalId: 'ap-other',
          ownerAccountId: 'owner-2',
          decision: 'once',
        ),
        _r3Error('approval_forbidden'),
      );
      expect(rig.transport.submitCalls, 0);

      // Expired approval.
      final (preview, approval) = await approvedPreview(rig, ttlMs: 1000);
      rig.now += 5000;
      await expectLater(
        rig.writeback.commitSharedTurn(
          source: source,
          result: result,
          target: OfficialWritebackTarget.privateShare,
          preview: preview,
          approval: approval,
        ),
        _r3Error('approval_invalid'),
      );
      expect(rig.transport.submitCalls, 0);

      // Changed target (approval was for privateShare, delivery asks group).
      final (preview2, approval2) = await approvedPreview(
        rig,
        turnKey: 'turn-share-2',
      );
      await expectLater(
        rig.writeback.commitSharedTurn(
          source: _source(source: 'turn-share-2', expectedBoundary: 12),
          result: _result(
            turnKey: 'turn-share-2',
            question: '分享一下',
            answer: '分享内容',
          ),
          target: OfficialWritebackTarget.group,
          targetId: 'group-1',
          preview: preview2,
          approval: approval2,
        ),
        _r3Error('approval_invalid'),
      );
      expect(rig.transport.submitCalls, 0);
      expect(rig.shareExecutor!.deliveries, 0);

      // Changed content (approval was for "分享内容", delivery asks another text).
      final (preview3, approval3) = await approvedPreview(
        rig,
        turnKey: 'turn-share-3',
      );
      await expectLater(
        rig.writeback.commitSharedTurn(
          source: _source(source: 'turn-share-3', expectedBoundary: 12),
          result: _result(
            turnKey: 'turn-share-3',
            question: '分享一下',
            answer: '被修改的内容',
          ),
          target: OfficialWritebackTarget.privateShare,
          preview: preview3,
          approval: approval3,
        ),
        _r3Error('approval_invalid'),
      );
      expect(rig.transport.submitCalls, 0);
      final ledger = rig.ledger.ledgerFor(key);
      expect(ledger == null || ledger.receipts.isEmpty, isTrue);
      expect(
        ledger == null || ledger.consumedApprovals.isEmpty,
        isTrue,
        reason: 'invalid approvals are never consumed',
      );
    });

    test('owner once approval delivers privateShare exactly once; the approval cannot be reused', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      final key = _key();
      final source = _source(source: 'turn-share', expectedBoundary: 12);
      final result = _result(
        turnKey: 'turn-share',
        question: '分享一下',
        answer: '分享内容',
      );
      final (preview, approval) = await approvedPreview(rig);
      final first = await rig.writeback.commitSharedTurn(
        source: source,
        result: result,
        target: OfficialWritebackTarget.privateShare,
        preview: preview,
        approval: approval,
      );
      expect(first.messages, hasLength(2));
      expect(rig.transport.submitCalls, 1);
      final submitted = rig.transport.submits.single;
      expect(submitted.target, OfficialWritebackTarget.privateShare);
      final ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.receipts, hasLength(2));
      expect(ledger.consumedApprovals.keys, contains('ap-turn-share'));
      expect(ledger.consumedApprovals['ap-turn-share']!.usedAtMs, rig.now);
      // A share is not a bound write-back: it does not touch the bound
      // mapping or source map.
      expect(rig.store.mappingFor(key)!.expectedBoundary, 12);
      expect(rig.store.sourceMapFor(key)!.sources, hasLength(4));

      // Reusing the same consumed approval is rejected with no network.
      await expectLater(
        rig.writeback.commitSharedTurn(
          source: source,
          result: result,
          target: OfficialWritebackTarget.privateShare,
          preview: preview,
          approval: approval,
        ),
        _r3Error('approval_invalid'),
      );
      expect(rig.transport.submitCalls, 1);
      expect(rig.ledger.ledgerFor(key)!.receipts, hasLength(2));
    });

    test('a host-style privateShare answer keyed by the bound-chat business key is adopted under the share key', () async {
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      // The real host route carries no target and computes operation keys with
      // the bound-chat target; the client still keeps the share business key.
      rig.transport.hostKeysBoundForPrivateShare = true;
      final key = _key();
      final source = _source(source: 'turn-share', expectedBoundary: 12);
      final result = _result(
        turnKey: 'turn-share',
        question: '分享一下',
        answer: '分享内容',
      );
      final (preview, approval) = await approvedPreview(rig);
      final delivered = await rig.writeback.commitSharedTurn(
        source: source,
        result: result,
        target: OfficialWritebackTarget.privateShare,
        preview: preview,
        approval: approval,
      );
      expect(delivered.messages, hasLength(2));
      expect(rig.transport.submitCalls, 1);
      // The host response was keyed by the bound-chat keys...
      final hostReceipt = rig.transport.turns['turn-share']!.receipts.first;
      final shareOps = officialWritebackOperationsForTurn(
        ownerAccountId: _owner,
        aiProfileId: _profileA,
        conversationId: _convA,
        target: 'private_share',
        turn: rig.transport.submits.single.turn,
      );
      expect(hostReceipt.operationKey, isNot(shareOps.first.operationKey));
      // ...but the client ledger keys them by the private-share business key
      // and the host-assigned message ids are preserved.
      final ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.receipts.keys, unorderedEquals(shareOps.map((op) => op.operationKey)));
      expect(
        ledger.receipts[shareOps.first.operationKey]!.messageId,
        hostReceipt.messageId,
      );
      // The durable ledger survives a strict reload (receipt key == map key).
      final reloaded = await OfficialTurnWritebackStore.load(rig.ledgerPersistence);
      expect(reloaded.ledgerFor(key)!.receipts, hasLength(2));
      // Reusing the consumed approval is rejected before any duplicate check.
      await expectLater(
        rig.writeback.commitSharedTurn(
          source: source,
          result: result,
          target: OfficialWritebackTarget.privateShare,
          preview: preview,
          approval: approval,
        ),
        _r3Error('approval_invalid'),
      );
      expect(rig.transport.submitCalls, 1);
      // A fresh approval for the same already-delivered turn is a duplicate:
      // same receipts, no submit, and the approval is not consumed for nothing.
      final preview2 = await rig.writeback.previewSharedTurn(
        source: source,
        result: result,
        target: OfficialWritebackTarget.privateShare,
      );
      final pending2 = await rig.writeback.requestSharedApproval(
        preview: preview2,
        approvalId: 'ap-share-replay',
        ownerAccountId: _owner,
      );
      final approval2 = decideOfficialPreviewApproval(
        pending2,
        actorId: _owner,
        decision: 'once',
        nowMs: rig.now,
      );
      final replay = await rig.writeback.commitSharedTurn(
        source: source,
        result: result,
        target: OfficialWritebackTarget.privateShare,
        preview: preview2,
        approval: approval2,
      );
      expect(replay.messages, delivered.messages);
      expect(rig.transport.submitCalls, 1);
      expect(
        rig.ledger.ledgerFor(key)!.consumedApprovals.keys,
        isNot(contains('ap-share-replay')),
      );
    });

    test('group/external without an executor is unsupported with no write; an injected executor delivers once', () async {
      // No executor: explicit unsupported, nothing consumed, no network.
      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      await expectLater(
        rig.writeback.commitSharedTurnWithOwnerDecision(
          source: _source(source: 'turn-group', expectedBoundary: 12),
          result: _result(
            turnKey: 'turn-group',
            question: '发到群里',
            answer: '群内容',
          ),
          target: OfficialWritebackTarget.group,
          targetId: 'group-1',
          approvalId: 'ap-group',
          ownerAccountId: _owner,
          decision: 'once',
        ),
        _r3Error('unsupported_capability'),
      );
      expect(rig.transport.submitCalls, 0);
      final none = rig.ledger.ledgerFor(_key());
      expect(none == null || none.consumedApprovals.isEmpty, isTrue);
      expect(none == null || none.receipts.isEmpty, isTrue);

      // With an injected executor the approved share is delivered exactly once.
      final rig2 = await _Rig.create(withShareExecutor: true);
      addTearDown(rig2.dispose);
      await rig2.prepareInitial();
      final source = _source(source: 'turn-group', expectedBoundary: 12);
      final result = _result(
        turnKey: 'turn-group',
        question: '发到群里',
        answer: '群内容',
      );
      final (preview, approval) = await approvedPreview(
        rig2,
        target: OfficialWritebackTarget.group,
        targetId: 'group-1',
        turnKey: 'turn-group',
        question: '发到群里',
        answer: '群内容',
      );
      final delivered = await rig2.writeback.commitSharedTurn(
        source: source,
        result: result,
        target: OfficialWritebackTarget.group,
        targetId: 'group-1',
        preview: preview,
        approval: approval,
      );
      expect(delivered.messages, hasLength(2));
      expect(rig2.transport.submitCalls, 0, reason: 'group never uses the private-chat route');
      expect(rig2.shareExecutor!.deliveries, 1);
      expect(rig2.shareExecutor!.requests.single.target, OfficialWritebackTarget.group);
      expect(rig2.shareExecutor!.requests.single.targetId, 'group-1');
      expect(rig2.shareExecutor!.approvals.single.approvalId, 'ap-turn-group');
      final ledger = rig2.ledger.ledgerFor(_key())!;
      expect(ledger.consumedApprovals.keys, contains('ap-turn-group'));
      expect(ledger.receipts, hasLength(2));
      // Business keys include target/targetId, so a later bound write-back of
      // the same turn is a different operation, not a duplicate.
      final boundKey = officialWritebackOperationsForTurn(
        ownerAccountId: _owner,
        aiProfileId: _profileA,
        conversationId: _convA,
        target: 'bound_private_chat',
        turn: rig2.shareExecutor!.requests.single.turn,
      );
      for (final op in boundKey) {
        expect(ledger.receipts.containsKey(op.operationKey), isFalse);
      }
      await expectLater(
        rig2.writeback.commitSharedTurn(
          source: source,
          result: result,
          target: OfficialWritebackTarget.group,
          targetId: 'group-1',
          preview: preview,
          approval: approval,
        ),
        _r3Error('approval_invalid'),
      );
      expect(rig2.shareExecutor!.deliveries, 1);
    });
  });

  group('weekly-report scenario (two-page RTF v1 -> v2 table)', () {
    test('seed + real RTF v1/v2 write-back: history carries real artifact id/version, re-prepare reuses and replays are free', () async {
      const fixtureDir = 'evidence/r3/batch1/G4b/fixtures';
      final v1Bytes = await File('$fixtureDir/weekly-report-v1.rtf').readAsBytes();
      final v2Bytes = await File('$fixtureDir/weekly-report-v2.rtf').readAsBytes();
      final v1Sha = sha256.convert(v1Bytes).toString();
      final v2Sha = sha256.convert(v2Bytes).toString();
      final manifest =
          (jsonDecode(
                await File('$fixtureDir/manifest.json').readAsString(),
              )
              as Map)
              .cast<String, Object?>();
      final manifestV1 = (manifest['v1'] as Map).cast<String, Object?>();
      final manifestV2 = (manifest['v2'] as Map).cast<String, Object?>();
      // Distinct, real two-page RTF fixtures (v1 list page 2, v2 table page 2).
      expect(v1Sha, isNot(v2Sha));
      expect(v1Sha, manifestV1['sha256']);
      expect(v2Sha, manifestV2['sha256']);
      expect(v1Bytes.length, manifestV1['size']);
      expect(v2Bytes.length, manifestV2['size']);
      expect(utf8.decode(v1Bytes), contains(r'\page'));
      expect(utf8.decode(v2Bytes), contains(r'\trowd'));
      expect(utf8.decode(v2Bytes), contains(r'\cellx'));

      OfficialWritebackArtifact fixtureArtifact({
        required List<int> bytes,
        required String sha,
        int version = 1,
        int? baseVersion,
      }) => OfficialWritebackArtifact(
        artifactId: 'weekly-report',
        version: version,
        baseVersion: baseVersion,
        name: '项目周报.rtf',
        mime: 'application/rtf',
        contentBase64: base64Encode(bytes),
        sha256: sha,
        size: bytes.length,
      );

      final rig = await _Rig.create();
      addTearDown(rig.dispose);
      await rig.prepareInitial();
      final key = _key();

      // v1: question + final answer + two-page RTF produced by the fake DSH.
      final v1 = fixtureArtifact(bytes: v1Bytes, sha: v1Sha);
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成（第一版）',
          boundary: 18,
          artifacts: <OfficialWritebackArtifact>[v1],
        ),
      );
      final first = await rig.writeback.commitTurn(
        _source(),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成（第一版）',
        ),
      );
      expect(first.artifacts, <String, String>{
        'weekly-report': 'att-weekly-report-v1',
      });
      expect(rig.transport.submitCalls, 1);
      final v1Receipt = rig.transport
          .artifactReceipts('turn-1')
          .single;
      expect(v1Receipt.sha256, v1Sha);
      expect(v1Receipt.size, v1Bytes.length);
      expect(v1Receipt.name, '项目周报.rtf');

      // Rebuild the 鲸言 (host) history turn from the receipts: it carries the
      // real logical artifact id/version and the AI-owned attachment copy.
      final rowsV1 = rig.writtenBackRows(
        'turn-1',
        question: '帮我写本周周报',
        answer: '周报已生成（第一版）',
        seed: _seedRows(),
      );
      final historyV1 = _snapshot(rowsV1, cutoffSeq: 103);
      final writtenTurn = historyV1.selection.turns.last;
      expect(writtenTurn.userText, '帮我写本周周报');
      expect(writtenTurn.assistantText, '周报已生成（第一版）');
      expect(writtenTurn.assistantArtifacts, hasLength(1));
      final historyArtifact = writtenTurn.assistantArtifacts.single;
      expect(historyArtifact.artifactId, 'weekly-report');
      expect(historyArtifact.version, 1);
      expect(historyArtifact.attachmentId, 'att-weekly-report-v1');
      expect(historyArtifact.name, '项目周报.rtf');
      expect(historyArtifact.mime, 'application/rtf');
      expect(historyArtifact.accessible, isTrue);
      // The persisted source-map digest matches the host selection digest.
      final mappedRecords = rig.store.sourceMapFor(key)!.sources;
      final selectionRecords = officialSessionSourceRecords(
        historyV1.selection,
      );
      expect(mappedRecords, hasLength(6));
      expect(
        mappedRecords.map((r) => r.digest),
        selectionRecords.map((r) => r.digest),
      );
      rig.history.snapshot = historyV1;
      final reuseV1 = await rig.sessions.resolveTarget(rig.inputA);
      expect(reuseV1, isNotNull);
      expect(reuseV1!.sessionId, 'dsh-1');
      expect(reuseV1.sessionGeneration, 1);
      expect(reuseV1.expectedBoundary, 18);
      expect(rig.driver.appendCalls, 0);
      expect(rig.driver.createCalls, 1);

      // "第二页改表格": same artifact id, version 2, baseVersion 1, table RTF.
      final v2 = fixtureArtifact(
        bytes: v2Bytes,
        sha: v2Sha,
        version: 2,
        baseVersion: 1,
      );
      rig.registerTurn(
        _committedTurn(
          turnKey: 'turn-2',
          question: '第二页改表格',
          answer: '第二页已改为表格',
          boundary: 24,
          artifacts: <OfficialWritebackArtifact>[v2],
        ),
      );
      final second = await rig.writeback.commitTurn(
        _source(source: 'turn-2', expectedBoundary: 18),
        _result(
          turnKey: 'turn-2',
          question: '第二页改表格',
          answer: '第二页已改为表格',
          artifacts: <OfficialWritebackArtifact>[v2],
        ),
      );
      expect(second.artifacts, <String, String>{
        'weekly-report': 'att-weekly-report-v2',
      });
      expect(rig.transport.submitCalls, 2);
      final ledger = rig.ledger.ledgerFor(key)!;
      expect(ledger.artifactVersions, <String, int>{'weekly-report': 2});
      // v1 is retained; both attachment ids exist as distinct deliveries.
      final artifactReceipts = ledger.receipts.values
          .where((r) => r.part == OfficialWritebackPart.artifact)
          .toList();
      expect(artifactReceipts, hasLength(2));
      expect(
        artifactReceipts.map((r) => r.attachmentId),
        unorderedEquals(<String>['att-weekly-report-v1', 'att-weekly-report-v2']),
      );
      expect(
        artifactReceipts.map((r) => r.artifactVersion),
        unorderedEquals(<int>[1, 2]),
      );

      // Host history after v2: both turns are present; the plan is reuse.
      final rowsV2 = rig.writtenBackRows(
        'turn-2',
        question: '第二页改表格',
        answer: '第二页已改为表格',
        seed: rowsV1,
      );
      final historyV2 = _snapshot(rowsV2, cutoffSeq: 106);
      rig.history.snapshot = historyV2;
      final reuseV2 = await rig.sessions.resolveTarget(rig.inputA);
      expect(reuseV2, isNotNull);
      expect(reuseV2!.sessionId, 'dsh-1');
      expect(reuseV2.sessionGeneration, 1);
      expect(reuseV2.expectedBoundary, 24);
      expect(rig.driver.appendCalls, 0);
      expect(rig.driver.createCalls, 1);
      expect(rig.store.sourceMapFor(key)!.sources, hasLength(8));
      expect(
        rig.store.sourceMapFor(key)!.sources.map((r) => r.digest),
        officialSessionSourceRecords(historyV2.selection).map((r) => r.digest),
      );

      // Replaying both turns is free: no extra submit, no new messages or
      // version rows, no model/tool call, no duplicate history records.
      final replayV2 = await rig.writeback.commitTurn(
        _source(source: 'turn-2', expectedBoundary: 24),
        _result(
          turnKey: 'turn-2',
          question: '第二页改表格',
          answer: '第二页已改为表格',
          artifacts: <OfficialWritebackArtifact>[v2],
        ),
      );
      final replayV1 = await rig.writeback.commitTurn(
        _source(expectedBoundary: 18),
        _result(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          answer: '周报已生成（第一版）',
        ),
      );
      expect(replayV2.artifacts, second.artifacts);
      expect(replayV1.artifacts, first.artifacts);
      expect(rig.transport.submitCalls, 2);
      expect(rig.ledger.ledgerFor(key)!.receipts, hasLength(6));
      expect(rig.ledger.ledgerFor(key)!.artifactVersions, <String, int>{'weekly-report': 2});
      expect(rig.store.sourceMapFor(key)!.sources, hasLength(8));
      expect(rig.store.mappingFor(key)!.expectedBoundary, 24);
      expect(rig.turnDriver.modelCalls, 0);
      expect(rig.turnDriver.toolCalls, 0);
      expect(rig.turnDriver.acked, containsAll(<String>['turn-1', 'turn-2']));
    });
  });
}
