// R3/G3b PR1 tests: history preparation coordinator, seed build, journaled
// create/attach, same-ID recovery after interruption/attach failure, duplicate
// create guard, session conflict, stale/revoked binding fence, B1 TurnExchange
// receipts and real client-persistence round-trip. Fake history/driver only:
// no host HTTP, platform channel, real DSH runtime or tool execution.

import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_history_source.dart';
import 'package:client_flutter/features/official_agent/official_session_driver.dart';
import 'package:client_flutter/features/official_agent/official_session_preparer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart' show ClientPersistence;
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/official_session.dart';

const String _owner = 'owner-1';
const String _aiProfile = 'ai-profile-1';
const String _aiAccount = 'ai-account-1';
const String _conversation = 'conv-1';
const String _personaDigest =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

AgentPresetBinding _binding({
  int authGeneration = 1,
  int personaVersion = 1,
  AgentPresetState state = AgentPresetState.active,
  String aiProfileId = _aiProfile,
  String aiAccountId = _aiAccount,
  String conversationId = _conversation,
}) => AgentPresetBinding.create(
  runtimeGeneration: 1,
  ownerAccountId: _owner,
  aiProfileId: aiProfileId,
  aiAccountId: aiAccountId,
  aiDisplayName: '小鲸',
  conversationId: conversationId,
  personaVersion: personaVersion,
  personaDigest: _personaDigest,
  authGeneration: authGeneration,
  state: state,
  createdAtMs: 1000,
  updatedAtMs: 1000,
);

OfficialHistorySourceSnapshot _snapshot({
  List<(String, String)> turns = const [('你好', '你好呀'), ('帮我看看文件', '文件在这里')],
  int? cutoffSeq,
  int? revision,
  String conversationId = _conversation,
  String aiDisplayName = '小鲸',
  List<OfficialHistoryArtifact> artifacts = const [],
}) {
  final rows = <OfficialHistorySourceMessage>[];
  var seq = 1;
  for (var i = 0; i < turns.length; i++) {
    final (user, assistant) = turns[i];
    rows.add(
      OfficialHistorySourceMessage(
        messageId: 'u$i',
        seq: seq++,
        revision: 0,
        role: OfficialHistoryRole.user,
        senderId: _owner,
        text: user,
        atUtcMs: 1790000000000 + i * 2000,
      ),
    );
    rows.add(
      OfficialHistorySourceMessage(
        messageId: 'a$i',
        seq: seq++,
        revision: 0,
        role: OfficialHistoryRole.assistant,
        senderId: _aiAccount,
        text: assistant,
        atUtcMs: 1790000001000 + i * 2000,
        replyToMessageId: 'u$i',
        artifacts: i == turns.length - 1 ? artifacts : const [],
      ),
    );
  }
  final selection = selectOfficialHistoryTurns(
    messages: rows,
    ownerAccountId: _owner,
    aiProfileId: _aiProfile,
    aiAccountId: _aiAccount,
    conversationId: conversationId,
    cutoffSeq: cutoffSeq ?? (seq == 1 ? 0 : seq),
    sourceRevision: revision ?? 0,
    firstVisibleSeq: null,
  );
  return OfficialHistorySourceSnapshot(
    selection: selection,
    aiDisplayName: aiDisplayName,
    grantRevision: 3,
  );
}

class _FakeHistorySource implements OfficialHistorySource {
  _FakeHistorySource(this.snapshot);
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

class _FakeDriver implements OfficialSessionDriver {
  bool exists = false;
  bool persistedComplete = false;
  bool attached = false;
  bool workspaceReady = false;
  bool listed = false;
  bool followReady = false;
  bool firstScreenReady = false;
  String? seedDigest;
  int? eventCount;
  int? boundary;
  String? inspectionError;
  String? activeSessionId;

  int inspectCalls = 0;
  int createCalls = 0;
  int attachCalls = 0;
  int retireCalls = 0;
  final List<String> createdIds = <String>[];
  final List<String> attachedIds = <String>[];
  final List<String> retiredIds = <String>[];
  final List<String> calls = <String>[];

  bool staleGeneration = false;
  bool failCreateWithoutPersist = false;
  bool createAcceptedButNotFlushed = false;
  bool throwAfterPersistOnCreate = false;
  bool failAttach = false;
  bool attachThrows = false;
  bool attachAcceptedWithoutWorkspace = false;
  bool inspectThrows = false;
  bool retireAccepted = true;

  OfficialSessionCreateReceipt _create(
    String sessionId,
    OfficialHistorySeed seed,
  ) {
    createCalls++;
    createdIds.add(sessionId);
    calls.add('create');
    if (staleGeneration) {
      return const OfficialSessionCreateReceipt(
        accepted: false,
        persisted: false,
        errorCode: OfficialSessionDriverReason.staleGeneration,
      );
    }
    if (failCreateWithoutPersist) {
      return const OfficialSessionCreateReceipt(
        accepted: false,
        persisted: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
    if (createAcceptedButNotFlushed) {
      return const OfficialSessionCreateReceipt(
        accepted: true,
        persisted: false,
      );
    }
    activeSessionId = sessionId;
    exists = true;
    persistedComplete = true;
    seedDigest = seed.digest;
    eventCount = seed.events.length;
    boundary = seed.boundary;
    if (throwAfterPersistOnCreate) throw StateError('connection dropped');
    return OfficialSessionCreateReceipt(
      accepted: true,
      persisted: true,
      eventCount: seed.events.length,
      boundary: seed.boundary,
      seedDigest: seed.digest,
    );
  }

  @override
  Future<OfficialSessionInspection> inspectSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  }) async {
    inspectCalls++;
    calls.add('inspect');
    if (inspectThrows) throw StateError('inspect unavailable');
    if (staleGeneration) {
      return const OfficialSessionInspection(
        exists: false,
        persistedComplete: false,
        errorCode: OfficialSessionDriverReason.staleGeneration,
      );
    }
    if (activeSessionId == null && exists) activeSessionId = sessionId;
    final known = activeSessionId == sessionId;
    return OfficialSessionInspection(
      exists: known && exists,
      persistedComplete: known && persistedComplete,
      attached: known && attached,
      workspaceReady: known && workspaceReady,
      listed: known && listed,
      followReady: known && followReady,
      firstScreenReady: known && firstScreenReady,
      eventCount: known && exists ? eventCount : null,
      boundary: known && exists ? boundary : null,
      seedDigest: known && exists ? seedDigest : null,
      errorCode: inspectionError,
    );
  }

  @override
  Future<OfficialSessionCreateReceipt> createSeededSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required OfficialHistorySeed seed,
  }) async => _create(sessionId, seed);

  @override
  Future<OfficialSessionAttachReceipt> attachSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    String? workspaceId,
  }) async {
    attachCalls++;
    attachedIds.add(sessionId);
    calls.add('attach');
    if (staleGeneration) {
      return const OfficialSessionAttachReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.staleGeneration,
      );
    }
    if (attachThrows) throw StateError('attach connection dropped');
    if (attachAcceptedWithoutWorkspace) {
      return const OfficialSessionAttachReceipt(
        accepted: true,
        workspaceReady: false,
        listed: true,
        followReady: true,
        firstScreenReady: true,
      );
    }
    if (failAttach) {
      return const OfficialSessionAttachReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.attachFailed,
      );
    }
    attached = true;
    workspaceReady = true;
    listed = true;
    followReady = true;
    firstScreenReady = true;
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
    retireCalls++;
    retiredIds.add(sessionId);
    calls.add('retire');
    if (staleGeneration) {
      return const OfficialSessionRetireReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.staleGeneration,
      );
    }
    if (!retireAccepted) {
      return const OfficialSessionRetireReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
    attached = false;
    workspaceReady = false;
    listed = false;
    followReady = false;
    firstScreenReady = false;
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
  }) async => const OfficialSessionAppendReceipt(
    accepted: false,
    supported: false,
    errorCode: OfficialSessionDriverReason.runtimeUnavailable,
  );
}

class _MemoryPersistence implements ClientPersistence {
  _MemoryPersistence([Map<String, Object?>? initial])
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

/// Fails exactly once when asked to persist a journal at [failStage]; later
/// writes succeed. Used to simulate a crash window after attach succeeded but
/// before the 'attached' checkpoint reached disk.
class _FlakyJournalStore implements OfficialSessionJournalStore {
  _FlakyJournalStore(this._inner, {required this.failStage});
  final OfficialSessionJournalStore _inner;
  final OfficialSessionImportStage failStage;
  bool failed = false;

  @override
  Future<OfficialSessionImportJournal?> read(String key) => _inner.read(key);

  @override
  Future<void> write(OfficialSessionImportJournal journal) async {
    if (!failed && journal.stage == failStage) {
      failed = true;
      throw StateError('simulated crash before checkpoint');
    }
    await _inner.write(journal);
  }
}

/// Captures B1 commitTurn delegation: the preparer must forward the exact
/// source/result without inventing a receipt.
class _FakeTurnWriteback implements TurnExchange {
  final List<(TurnSource, R3Json)> commits = <(TurnSource, R3Json)>[];
  TurnReceipt receipt = const TurnReceipt(
    messages: <String, String>{'u0': 'm1'},
    artifacts: <String, String>{'a1': 'att-1'},
  );

  @override
  Future<SessionReceipt> prepareSession(
    String binding,
    int cutoff,
    int revision,
  ) async => throw UnimplementedError();

  @override
  Future<TurnReceipt> commitTurn(TurnSource source, R3Json result) async {
    commits.add((source, result));
    return receipt;
  }
}

class _Rig {
  _Rig({
    AgentPresetBinding? binding,
    OfficialHistorySourceSnapshot? snapshot,
    this.sessionId = 'sess-1',
    this.turnWriteback,
  }) : binding = binding ?? _binding(),
       snapshot = snapshot ?? _snapshot() {
    final store = ClientPersistenceOfficialSessionJournalStore(persistence);
    preparer = OfficialSessionPreparer(
      historySource: historySource,
      driver: driver,
      journalStore: store,
      turnWriteback: turnWriteback,
      bindingResolver: () => currentBinding,
      onPublished: (receipt, seed, journal) async {
        published.add((receipt: receipt, seed: seed, journal: journal));
      },
      newSessionId: () => sessionId,
      newImportBatchId: () => 'batch-1',
      nowMs: () => 5000,
    );
  }

  final TurnExchange? turnWriteback;
  AgentPresetBinding binding;
  AgentPresetBinding get currentBinding => binding;
  OfficialHistorySourceSnapshot snapshot;
  final _FakeDriver driver = _FakeDriver();
  final _MemoryPersistence persistence = _MemoryPersistence();
  late final _FakeHistorySource historySource = _FakeHistorySource(snapshot);
  late final OfficialSessionPreparer preparer;
  final List<({SessionReceipt receipt, OfficialHistorySeed seed, OfficialSessionImportJournal journal})>
  published = [];
  String sessionId;
  int generation = 1;

  Future<SessionReceipt> prepare({String? importBatchId}) => preparer.prepare(
    binding: binding,
    sessionId: sessionId,
    sessionGeneration: generation,
    snapshot: snapshot,
    importBatchId: importBatchId ?? 'batch-1',
  );
}

void main() {
  group('prepare happy path', () {
    test('journal is written before create; create -> verify -> attach -> publish', () async {
      final rig = _Rig();
      final receipt = await rig.prepare();
      expect(rig.driver.calls.first, 'inspect');
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 1);
      expect(rig.driver.createdIds, ['sess-1']);
      expect(rig.driver.attachedIds, ['sess-1']);
      expect(rig.driver.calls.where((c) => c == 'create'), hasLength(1));
      expect(receipt.sessionId, 'sess-1');
      expect(receipt.generation, 1);
      // 2 turns x 6 events each (no artifacts).
      expect(receipt.expectedBoundary, 12);
      expect(rig.published, hasLength(1));
      expect(rig.published.single.receipt, receipt);
      expect(rig.published.single.seed.boundary, 12);
      expect(rig.published.single.seed.metadata.ownerAccountId, _owner);
      expect(rig.published.single.seed.metadata.aiDisplayName, '小鲸');
      expect(rig.published.single.seed.metadata.headerSystem, '');
      expect(rig.published.single.seed.metadata.authGeneration, 1);
      expect(rig.published.single.journal.stage, OfficialSessionImportStage.attached);
      final journal = await ClientPersistenceOfficialSessionJournalStore(
        rig.persistence,
      ).read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal, isNotNull);
      expect(journal!.stage, OfficialSessionImportStage.published);
      expect(journal.boundary, 12);
      expect(journal.sessionId, 'sess-1');
      expect(journal.lastErrorCode, isNull);
      // Journal never contains message text.
      final raw = jsonEncode(await rig.persistence.read());
      expect(raw, isNot(contains('你好')));
      expect(raw, isNot(contains('文件在这里')));
      // No tool execution occurred; artifacts absent in this seed.
      expect(
        rig.published.single.seed.events.where(
          (e) => e.type == 'tool/call' || e.type == 'tool/result',
        ),
        isEmpty,
      );
    });

    test('published journal is idempotent across a fresh store/preparer instance', () async {
      final rig = _Rig();
      final first = await rig.prepare();
      final createdBefore = rig.driver.createCalls;
      final attachedBefore = rig.driver.attachCalls;
      final fresh = _Rig(snapshot: rig.snapshot, sessionId: 'ignored');
      final freshPreparer = OfficialSessionPreparer(
        historySource: fresh.historySource,
        driver: fresh.driver,
        journalStore: ClientPersistenceOfficialSessionJournalStore(
          rig.persistence,
        ),
        newSessionId: () => 'should-not-be-used',
        newImportBatchId: () => 'batch-new',
        nowMs: () => 9000,
      );
      final second = await freshPreparer.prepare(
        binding: rig.binding,
        sessionId: 'sess-1',
        sessionGeneration: 1,
        snapshot: rig.snapshot,
        importBatchId: 'batch-1',
      );
      expect(second.sessionId, first.sessionId);
      expect(second.expectedBoundary, first.expectedBoundary);
      expect(fresh.driver.createCalls, 0);
      expect(fresh.driver.attachCalls, 0);
      expect(fresh.driver.inspectCalls, 0);
      // Original rig also unchanged (idempotent).
      final again = await rig.prepare();
      expect(again.sessionId, first.sessionId);
      expect(rig.driver.createCalls, createdBefore);
      expect(rig.driver.attachCalls, attachedBefore);
    });
  });

  group('interruption and same-ID recovery', () {
    test('attach failure keeps persisted journal; retry re-attaches the same ID without create', () async {
      final rig = _Rig();
      rig.driver.failAttach = true;
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.attachFailed,
          ),
        ),
      );
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 1);
      final store = ClientPersistenceOfficialSessionJournalStore(rig.persistence);
      var journal = await store.read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.persisted);
      expect(journal.boundary, 12);
      expect(journal.lastErrorCode, OfficialSessionPrepareReason.attachFailed);

      rig.driver.failAttach = false;
      final receipt = await rig.prepare();
      expect(receipt.sessionId, 'sess-1');
      expect(receipt.expectedBoundary, 12);
      expect(rig.driver.createCalls, 1, reason: 'no duplicate create');
      expect(rig.driver.attachCalls, 2);
      expect(rig.driver.createdIds, ['sess-1']);
      expect(rig.driver.attachedIds, ['sess-1', 'sess-1']);
      journal = await store.read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.published);
      expect(rig.published, hasLength(1));
    });

    test('unknown create outcome that actually persisted is read back, not created twice', () async {
      final rig = _Rig();
      rig.driver.throwAfterPersistOnCreate = true;
      final receipt = await rig.prepare();
      expect(receipt.sessionId, 'sess-1');
      expect(receipt.expectedBoundary, 12);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 1);
      expect(rig.driver.calls.where((c) => c == 'create'), hasLength(1));
    });

    test('create accepted but not durably flushed fails persist_failed, then retries same preallocated ID', () async {
      final rig = _Rig();
      rig.driver.createAcceptedButNotFlushed = true;
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.persistFailed,
          ),
        ),
      );
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 0);
      final store = ClientPersistenceOfficialSessionJournalStore(rig.persistence);
      final journal = await store.read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.preparing);
      expect(journal.sessionId, 'sess-1');
      expect(journal.lastErrorCode, OfficialSessionPrepareReason.persistFailed);

      rig.driver.createAcceptedButNotFlushed = false;
      final receipt = await rig.prepare();
      expect(receipt.sessionId, 'sess-1');
      expect(rig.driver.createCalls, 2);
      expect(rig.driver.createdIds, ['sess-1', 'sess-1']);
      expect(rig.driver.attachCalls, 1);
    });

    test('attach accepted but workspace not verified is attach_failed and reattaches same ID', () async {
      final rig = _Rig();
      rig.driver.attachAcceptedWithoutWorkspace = true;
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.attachFailed,
          ),
        ),
      );
      rig.driver.attachAcceptedWithoutWorkspace = false;
      final receipt = await rig.prepare();
      expect(receipt.sessionId, 'sess-1');
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 2);
    });

    test('attach connection drop that actually attached is verified by read-back', () async {
      final rig = _Rig();
      rig.driver.attachThrows = true;
      rig.driver.attachCalls = 0;
      // Simulate the association landing even though the receipt was lost:
      // attachThrows never sets flags, so inspect still reports unattached and
      // the caller must report attach_failed instead of pretending success.
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.attachFailed,
          ),
        ),
      );
      rig.driver.attachThrows = false;
      final receipt = await rig.prepare();
      expect(receipt.sessionId, 'sess-1');
      expect(rig.driver.createCalls, 1);
    });

    test('cancellation before create persists journal and never calls driver', () async {
      final rig = _Rig();
      final cancelling = OfficialSessionPreparer(
        historySource: rig.historySource,
        driver: rig.driver,
        journalStore: ClientPersistenceOfficialSessionJournalStore(
          rig.persistence,
        ),
        newSessionId: () => 'sess-cancel',
        newImportBatchId: () => 'batch-1',
        nowMs: () => 5000,
        isCancelled: () => true,
      );
      await expectLater(
        cancelling.prepare(
          binding: rig.binding,
          sessionId: 'sess-cancel',
          sessionGeneration: 1,
          snapshot: rig.snapshot,
          importBatchId: 'batch-1',
        ),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.cancelled,
          ),
        ),
      );
      expect(rig.driver.inspectCalls, 0);
      expect(rig.driver.createCalls, 0);
      final journal = await ClientPersistenceOfficialSessionJournalStore(
        rig.persistence,
      ).read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.preparing);
      expect(journal.sessionId, 'sess-cancel');
    });

    test('retired journal is terminal: same ID/generation can never be prepared again', () async {
      final rig = _Rig();
      await rig.prepare();
      final retired = await rig.preparer.retire(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        conversationId: _conversation,
        authGeneration: 1,
        sessionGeneration: 1,
      );
      expect(retired.accepted, isTrue);
      final inspectBefore = rig.driver.inspectCalls;
      final attachBefore = rig.driver.attachCalls;
      final createBefore = rig.driver.createCalls;
      // Same sessionId + generation + seed + binding: refused before any driver call.
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.staleGeneration,
          ),
        ),
      );
      expect(rig.driver.inspectCalls, inspectBefore);
      expect(rig.driver.createCalls, createBefore);
      expect(rig.driver.attachCalls, attachBefore);
      // Journal stays retired.
      final journal = await ClientPersistenceOfficialSessionJournalStore(
        rig.persistence,
      ).read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.retired);

      // A fresh generation with a new session ID is allowed and leaves the
      // retired record untouched as the old target.
      rig.sessionId = 'sess-2';
      rig.generation = 2;
      final fresh = await rig.prepare();
      expect(fresh.sessionId, 'sess-2');
      expect(fresh.generation, 2);
      expect(rig.driver.createdIds, ['sess-1', 'sess-2']);
    });

    test('existing complete session with missing verification fields fails closed as conflict', () async {
      final rig = _Rig();
      rig.driver.exists = true;
      rig.driver.persistedComplete = true;
      rig.driver.attached = true;
      rig.driver.workspaceReady = true;
      rig.driver.listed = true;
      rig.driver.followReady = true;
      rig.driver.firstScreenReady = true;
      // Missing seedDigest / boundary / eventCount must never be treated as a match.
      rig.driver.seedDigest = null;
      rig.driver.eventCount = null;
      rig.driver.boundary = null;
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.sessionConflict,
          ),
        ),
      );
      expect(rig.driver.createCalls, 0);
      expect(rig.driver.attachCalls, 0);
      expect(rig.published, isEmpty);
    });

    test('crash after attach success before attached checkpoint does not repeat attach on retry', () async {
      final rig = _Rig();
      final realStore = ClientPersistenceOfficialSessionJournalStore(
        rig.persistence,
      );
      final flaky = _FlakyJournalStore(
        realStore,
        failStage: OfficialSessionImportStage.attached,
      );
      final preparer = OfficialSessionPreparer(
        historySource: rig.historySource,
        driver: rig.driver,
        journalStore: flaky,
        newSessionId: () => 'sess-1',
        newImportBatchId: () => 'batch-1',
        nowMs: () => 5000,
      );
      Future<SessionReceipt> run() => preparer.prepare(
        binding: rig.binding,
        sessionId: 'sess-1',
        sessionGeneration: 1,
        snapshot: rig.snapshot,
        importBatchId: 'batch-1',
      );
      await expectLater(
        run(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.persistFailed,
          ),
        ),
      );
      // Driver actually attached successfully; journal on disk is still 'persisted'.
      expect(rig.driver.attachCalls, 1);
      final durable = await realStore.read(
        '$_owner\u0000$_aiProfile\u0000$_conversation',
      );
      expect(durable!.stage, OfficialSessionImportStage.persisted);
      expect(flaky.failed, isTrue);

      final receipt = await run();
      expect(receipt.sessionId, 'sess-1');
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 1, reason: 'readback proved usable; attach not repeated');
      final finalJournal = await realStore.read(
        '$_owner\u0000$_aiProfile\u0000$_conversation',
      );
      expect(finalJournal!.stage, OfficialSessionImportStage.published);
    });

    test('failed retire is preserved across a rebuild and can be retried by old target', () async {
      final rig = _Rig();
      await rig.prepare();
      rig.driver.retireAccepted = false;
      var retired = await rig.preparer.retire(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        conversationId: _conversation,
        authGeneration: 1,
        sessionGeneration: 1,
      );
      expect(retired.accepted, isFalse);
      expect(rig.driver.retireCalls, 1);

      // Rebuild generation 2 with a new session ID; the old target is carried
      // in pendingRetires even though the current journal is overwritten.
      rig.sessionId = 'sess-2';
      rig.generation = 2;
      final receipt = await rig.prepare(importBatchId: 'batch-2');
      expect(receipt.sessionId, 'sess-2');
      expect(receipt.generation, 2);
      var journal = await ClientPersistenceOfficialSessionJournalStore(
        rig.persistence,
      ).read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.published);
      expect(journal.sessionId, 'sess-2');
      expect(journal.pendingRetires, hasLength(1));
      expect(journal.pendingRetires.single.sessionId, 'sess-1');
      expect(journal.pendingRetires.single.sessionGeneration, 1);

      // Retry retiring generation 1: finds the pending target and calls the
      // driver for the OLD session ID, without retiring the current one.
      rig.driver.retireAccepted = true;
      retired = await rig.preparer.retire(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        conversationId: _conversation,
        authGeneration: 1,
        sessionGeneration: 1,
      );
      expect(retired.accepted, isTrue);
      expect(rig.driver.retireCalls, 2);
      expect(rig.driver.retiredIds, ['sess-1', 'sess-1']);
      journal = await ClientPersistenceOfficialSessionJournalStore(
        rig.persistence,
      ).read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.published);
      expect(journal.sessionId, 'sess-2');
      expect(journal.pendingRetires, isEmpty);
    });

    test('existing complete session with a different seed digest is a session_conflict', () async {
      final rig = _Rig();
      rig.driver.exists = true;
      rig.driver.persistedComplete = true;
      rig.driver.seedDigest = 'f' * 64;
      rig.driver.eventCount = 12;
      rig.driver.boundary = 12;
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.sessionConflict,
          ),
        ),
      );
      expect(rig.driver.createCalls, 0);
      expect(rig.driver.attachCalls, 0);
      expect(rig.published, isEmpty);
    });

    test('stale generation from driver is propagated and old generation cannot overwrite', () async {
      final rig = _Rig();
      await rig.prepare();
      // A live published generation 1 cannot be replaced by an older/equal one.
      final inspectBefore = rig.driver.inspectCalls;
      rig.driver.staleGeneration = true;
      final fresh = OfficialSessionPreparer(
        historySource: rig.historySource,
        driver: rig.driver,
        journalStore: ClientPersistenceOfficialSessionJournalStore(
          rig.persistence,
        ),
        newSessionId: () => 'sess-1',
        newImportBatchId: () => 'batch-2',
        nowMs: () => 6000,
      );
      await expectLater(
        fresh.prepare(
          binding: rig.binding,
          sessionId: 'different-id',
          sessionGeneration: 1,
          snapshot: rig.snapshot,
          importBatchId: 'batch-2',
        ),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.staleGeneration,
          ),
        ),
      );
      expect(rig.driver.inspectCalls, inspectBefore);
    });
  });

  group('binding and identity fences', () {
    test('retired binding is refused before any driver call', () async {
      final rig = _Rig(
        binding: _binding(state: AgentPresetState.retired),
      );
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.revoked,
          ),
        ),
      );
      expect(rig.driver.inspectCalls, 0);
      expect(rig.driver.createCalls, 0);
    });

    test('history identity mismatch with binding is invalid_binding', () async {
      final rig = _Rig(
        binding: _binding(aiAccountId: 'other-ai-account'),
      );
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.invalidBinding,
          ),
        ),
      );
      expect(rig.driver.createCalls, 0);
    });

    test('seed changed for the same live session generation is conflict, not overwrite', () async {
      final rig = _Rig();
      await rig.prepare();
      final changed = _snapshot(
        turns: const [('你好', '你好呀')],
      );
      await expectLater(
        rig.prepareWith(changed),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            anyOf(
              OfficialSessionPrepareReason.conflict,
              OfficialSessionPrepareReason.staleGeneration,
            ),
          ),
        ),
      );
      expect(rig.driver.createCalls, 1);
    });

    test('driver stale_generation on inspection is propagated as stale_generation', () async {
      final rig = _Rig();
      rig.driver.staleGeneration = true;
      await expectLater(
        rig.prepare(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.staleGeneration,
          ),
        ),
      );
      expect(rig.driver.createCalls, 0);
      expect(rig.driver.attachCalls, 0);
    });

    test('publish failure keeps journal attached and resume republishes without create/attach', () async {
      final rig = _Rig();
      var failPublish = true;
      final store = ClientPersistenceOfficialSessionJournalStore(rig.persistence);
      final preparer = OfficialSessionPreparer(
        historySource: rig.historySource,
        driver: rig.driver,
        journalStore: store,
        newSessionId: () => 'sess-1',
        newImportBatchId: () => 'batch-1',
        nowMs: () => 5000,
        onPublished: (receipt, seed, journal) async {
          if (failPublish) throw StateError('mapping store busy');
        },
      );
      Future<SessionReceipt> run() => preparer.prepare(
        binding: rig.binding,
        sessionId: 'sess-1',
        sessionGeneration: 1,
        snapshot: rig.snapshot,
        importBatchId: 'batch-1',
      );
      await expectLater(
        run(),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.publishFailed,
          ),
        ),
      );
      var journal = await store.read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.attached);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 1);
      failPublish = false;
      final receipt = await run();
      expect(receipt.sessionId, 'sess-1');
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 1);
      journal = await store.read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.published);
    });
  });

  group('B1 TurnExchange', () {
    test('prepareSession returns verified SessionReceipt and commitTurn stays unsupported without a delegate', () async {
      final rig = _Rig();
      final receipt = await rig.preparer.prepareSession(
        rig.binding.bindingDigest,
        rig.snapshot.selection.sourceCutoffSeq,
        rig.snapshot.selection.sourceRevision,
      );
      expect(receipt.sessionId, 'sess-1');
      expect(receipt.generation, 1);
      expect(receipt.expectedBoundary, 12);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 1);
      await expectLater(
        rig.preparer.commitTurn(
          (
            source: 'src',
            sessionId: receipt.sessionId,
            generation: receipt.generation,
            expectedBoundary: receipt.expectedBoundary,
          ),
          const <String, Object?>{'text': 'x'},
        ),
        throwsA(
          isA<R3Error>().having((e) => e.code, 'code', 'unsupported_capability'),
        ),
      );
      expect(rig.driver.calls.where((c) => c == 'create'), hasLength(1));
    });

    test('commitTurn forwards the exact source/result to the injected write-back exchange', () async {
      final fake = _FakeTurnWriteback();
      final rig = _Rig(turnWriteback: fake);
      final receipt = await rig.preparer.prepareSession(
        rig.binding.bindingDigest,
        rig.snapshot.selection.sourceCutoffSeq,
        rig.snapshot.selection.sourceRevision,
      );
      expect(receipt.sessionId, 'sess-1');
      final source = (
        source: 'src',
        sessionId: receipt.sessionId,
        generation: receipt.generation,
        expectedBoundary: receipt.expectedBoundary,
      );
      final result = <String, Object?>{'text': 'x'};
      final committed = await rig.preparer.commitTurn(source, result);
      expect(committed.messages, <String, String>{'u0': 'm1'});
      expect(committed.artifacts, <String, String>{'a1': 'att-1'});
      expect(fake.commits, hasLength(1));
      expect(fake.commits.single.$1, source);
      expect(fake.commits.single.$2, result);
      expect(rig.driver.calls.where((c) => c == 'create'), hasLength(1));
    });

    test('prepareSession rejects stale cutoff/revision with stale_generation', () async {
      final rig = _Rig();
      await expectLater(
        rig.preparer.prepareSession(
          rig.binding.bindingDigest,
          rig.snapshot.selection.sourceCutoffSeq - 1,
          rig.snapshot.selection.sourceRevision,
        ),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.staleGeneration,
          ),
        ),
      );
      expect(rig.driver.inspectCalls, 0);
      expect(rig.driver.createCalls, 0);
    });

    test('prepareSession refuses revoked/retired binding before reading history', () async {
      final rig = _Rig(
        binding: _binding(state: AgentPresetState.revoked),
      );
      await expectLater(
        rig.preparer.prepareSession(
          rig.binding.bindingDigest,
          rig.snapshot.selection.sourceCutoffSeq,
          rig.snapshot.selection.sourceRevision,
        ),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.revoked,
          ),
        ),
      );
      expect(rig.historySource.calls, 0);
      expect(rig.driver.createCalls, 0);
    });

    test('prepareSession with a changed source/binding mints a new generation and session ID', () async {
      final rig = _Rig();
      final cutoff = rig.snapshot.selection.sourceCutoffSeq;
      final first = await rig.preparer.prepareSession(
        rig.binding.bindingDigest,
        cutoff,
        0,
      );
      expect(first.generation, 1);
      expect(rig.driver.createdIds, ['sess-1']);
      // Source advances: new snapshot and new generation.
      final freshSnapshot = _snapshot(
        turns: const [('你好', '你好呀'), ('帮我看看文件', '文件在这里'), ('继续', '好的')],
      );
      rig.historySource.snapshot = freshSnapshot;
      rig.sessionId = 'sess-2';
      final next = freshSnapshot.selection;
      final second = await rig.preparer.prepareSession(
        rig.binding.bindingDigest,
        next.sourceCutoffSeq,
        next.sourceRevision,
      );
      expect(second.generation, 2);
      expect(second.sessionId, 'sess-2');
      expect(second.expectedBoundary, 18);
      expect(rig.driver.createdIds, ['sess-1', 'sess-2']);
    });

    test('prepareSession treats a changed selection with the same cutoff/revision as a new generation', () async {
      final rig = _Rig();
      final cutoff = rig.snapshot.selection.sourceCutoffSeq;
      final first = await rig.preparer.prepareSession(
        rig.binding.bindingDigest,
        cutoff,
        0,
      );
      expect(first.generation, 1);
      expect(first.sessionId, 'sess-1');
      // Same cutoff/revision, but the selection now contains only the first turn
      // (e.g. recall-before-original/edited turn removed): the seed digest changes.
      final changed = _snapshot(
        turns: const [('你好', '你好呀')],
        cutoffSeq: cutoff,
        revision: 0,
      );
      rig.historySource.snapshot = changed;
      rig.sessionId = 'sess-2';
      final second = await rig.preparer.prepareSession(
        rig.binding.bindingDigest,
        cutoff,
        0,
      );
      expect(second.generation, 2, reason: 'must not reuse the stale published journal');
      expect(second.sessionId, 'sess-2');
      expect(second.expectedBoundary, 6);
      expect(rig.driver.createdIds, ['sess-1', 'sess-2']);
      expect(rig.driver.attachCalls, 2);
    });

    test('prepareSession resumes the same session after attach failure', () async {
      final rig = _Rig();
      rig.driver.failAttach = true;
      final cutoff = rig.snapshot.selection.sourceCutoffSeq;
      await expectLater(
        rig.preparer.prepareSession(rig.binding.bindingDigest, cutoff, 0),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.attachFailed,
          ),
        ),
      );
      rig.driver.failAttach = false;
      final receipt = await rig.preparer.prepareSession(
        rig.binding.bindingDigest,
        cutoff,
        0,
      );
      expect(receipt.sessionId, 'sess-1');
      expect(receipt.generation, 1);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 2);
    });

    test('prepareSession reuses a published journal created with an explicit workspaceId', () async {
      final rig = _Rig();
      final cutoff = rig.snapshot.selection.sourceCutoffSeq;
      final first = await rig.preparer.prepare(
        binding: rig.binding,
        sessionId: 'sess-1',
        sessionGeneration: 1,
        snapshot: rig.snapshot,
        importBatchId: 'batch-1',
        workspaceId: 'ws-1',
      );
      expect(first.sessionId, 'sess-1');
      expect(first.expectedBoundary, 12);
      final inspectBefore = rig.driver.inspectCalls;
      final createBefore = rig.driver.createCalls;
      final attachBefore = rig.driver.attachCalls;
      // B1 replay must compute the same seed digest (workspaceId included) and
      // return the verified receipt instead of a false conflict.
      final replay = await rig.preparer.prepareSession(
        rig.binding.bindingDigest,
        cutoff,
        0,
      );
      expect(replay.sessionId, 'sess-1');
      expect(replay.generation, 1);
      expect(replay.expectedBoundary, 12);
      expect(rig.driver.inspectCalls, inspectBefore);
      expect(rig.driver.createCalls, createBefore);
      expect(rig.driver.attachCalls, attachBefore);
    });

    test('prepareSession resumes an attach-failed journal with workspaceId on the same ID', () async {
      final rig = _Rig();
      rig.driver.failAttach = true;
      final cutoff = rig.snapshot.selection.sourceCutoffSeq;
      await expectLater(
        rig.preparer.prepare(
          binding: rig.binding,
          sessionId: 'sess-1',
          sessionGeneration: 1,
          snapshot: rig.snapshot,
          importBatchId: 'batch-1',
          workspaceId: 'ws-1',
        ),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.attachFailed,
          ),
        ),
      );
      rig.driver.failAttach = false;
      final receipt = await rig.preparer.prepareSession(
        rig.binding.bindingDigest,
        cutoff,
        0,
      );
      expect(receipt.sessionId, 'sess-1');
      expect(receipt.generation, 1);
      expect(rig.driver.createCalls, 1);
      expect(rig.driver.attachCalls, 2);
      final journal = await ClientPersistenceOfficialSessionJournalStore(
        rig.persistence,
      ).read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.workspaceId, 'ws-1');
      expect(journal.stage, OfficialSessionImportStage.published);
    });
  });

  group('retirement and persistence', () {
    test('retire calls driver, marks journal retired and refuses stale generation', () async {
      final rig = _Rig();
      await rig.prepare();
      final receipt = await rig.preparer.retire(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        conversationId: _conversation,
        authGeneration: 1,
        sessionGeneration: 1,
      );
      expect(receipt.accepted, isTrue);
      expect(rig.driver.retireCalls, 1);
      final journal = await ClientPersistenceOfficialSessionJournalStore(
        rig.persistence,
      ).read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.retired);
      await expectLater(
        rig.preparer.retire(
          ownerAccountId: _owner,
          aiProfileId: _aiProfile,
          conversationId: _conversation,
          authGeneration: 2,
          sessionGeneration: 1,
        ),
        throwsA(
          isA<OfficialSessionPrepareException>().having(
            (e) => e.code,
            'code',
            OfficialSessionPrepareReason.staleGeneration,
          ),
        ),
      );
    });

    test('retire failure leaves journal published for retry', () async {
      final rig = _Rig();
      await rig.prepare();
      rig.driver.retireAccepted = false;
      final receipt = await rig.preparer.retire(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        conversationId: _conversation,
        authGeneration: 1,
        sessionGeneration: 1,
      );
      expect(receipt.accepted, isFalse);
      final journal = await ClientPersistenceOfficialSessionJournalStore(
        rig.persistence,
      ).read('$_owner\u0000$_aiProfile\u0000$_conversation');
      expect(journal!.stage, OfficialSessionImportStage.published);
      expect(journal.lastErrorCode, OfficialSessionDriverReason.runtimeUnavailable);
    });

    test('concurrent journal writes to different keys keep both updates', () async {
      final persistence = _MemoryPersistence();
      final storeA = ClientPersistenceOfficialSessionJournalStore(persistence);
      final storeB = ClientPersistenceOfficialSessionJournalStore(persistence);
      OfficialSessionImportJournal journal(String key, String sessionId) =>
          OfficialSessionImportJournal(
            ownerAccountId: _owner,
            aiProfileId: 'ai-$key',
            aiAccountId: _aiAccount,
            conversationId: _conversation,
            sessionId: sessionId,
            sessionGeneration: 1,
            authGeneration: 1,
            personaVersion: 1,
            bindingDigest: 'a' * 64,
            importBatchId: 'batch-$key',
            sourceCutoffSeq: 1,
            sourceRevision: 1,
            seedDigest: 'b' * 64,
            boundary: 6,
            stage: OfficialSessionImportStage.persisted,
            attempts: 1,
            updatedAtMs: 1,
          );
      final a = journal('a', 'sess-a');
      final b = journal('b', 'sess-b');
      await Future.wait(<Future<void>>[storeA.write(a), storeB.write(b)]);
      final readA = await storeA.read(a.logicalKey);
      final readB = await storeB.read(b.logicalKey);
      expect(readA, isNotNull);
      expect(readB, isNotNull);
      expect(readA!.sessionId, 'sess-a');
      expect(readB!.sessionId, 'sess-b');
    });

    test('journal store round-trips through client persistence and rejects corruption', () async {
      final persistence = _MemoryPersistence();
      final store = ClientPersistenceOfficialSessionJournalStore(persistence);
      final journal = OfficialSessionImportJournal(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
        conversationId: _conversation,
        sessionId: 'sess-9',
        sessionGeneration: 2,
        authGeneration: 3,
        personaVersion: 4,
        bindingDigest: 'a' * 64,
        importBatchId: 'batch-9',
        sourceCutoffSeq: 20,
        sourceRevision: 7,
        firstVisibleSeq: 5,
        seedDigest: 'c' * 64,
        boundary: 16,
        stage: OfficialSessionImportStage.persisted,
        attempts: 2,
        updatedAtMs: 1234,
        lastErrorCode: 'attach_failed',
      );
      await store.write(journal);
      final reopened = ClientPersistenceOfficialSessionJournalStore(persistence);
      final read = await reopened.read(journal.logicalKey);
      expect(read, isNotNull);
      expect(read!.toJson(), journal.toJson());
      expect(read.seedDigest, 'c' * 64);
      expect(read.boundary, 16);

      final corrupt = _MemoryPersistence(<String, Object?>{
        ClientPersistenceOfficialSessionJournalStore.defaultSection: <String, Object?>{
          journal.logicalKey: <String, Object?>{'sessionId': 7},
        },
      });
      await expectLater(
        ClientPersistenceOfficialSessionJournalStore(corrupt).read(
          journal.logicalKey,
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });
}

extension on _Rig {
  Future<SessionReceipt> prepareWith(
    OfficialHistorySourceSnapshot changed,
  ) async {
    snapshot = changed;
    historySource.snapshot = changed;
    return prepare();
  }
}
