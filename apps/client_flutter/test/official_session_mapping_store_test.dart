// R3/G3b PR2 tests: durable session mapping + source map store.
//
// Real JSON-shaped persistence doubles (account-scoped ClientPersistence +
// reconnectable in-memory store): atomic single-checkpoint writes, CAS and
// tombstone fences, cross-restart recovery, account isolation and fail-closed
// handling of corrupt/unknown archives. No host, DSH runtime or network.

import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart' show ClientPersistence;
import 'package:jingyu_core/official_session.dart';

const String _owner = 'owner-1';
const String _ownerB = 'owner-2';
const String _aiProfile = 'profile-1';
const String _aiAccount = 'ai-account-1';
const String _conversation = 'conv-1';
const String _digest =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

String _key({
  String owner = _owner,
  String aiProfile = _aiProfile,
  String conversation = _conversation,
}) => officialSessionLogicalKey(owner, aiProfile, conversation);

OfficialSessionMapping _mapping({
  String owner = _owner,
  String aiProfile = _aiProfile,
  String aiAccount = _aiAccount,
  String conversation = _conversation,
  String sessionId = 'dsh-session-1',
  int generation = 1,
  int authGeneration = 1,
  int personaVersion = 1,
  int expectedBoundary = 40,
  int sourceCutoffSeq = 11,
  int sourceRevision = 2,
  int? firstVisibleSeq,
  String seedDigest = 'seed-1',
  String importBatchId = 'batch-1',
  OfficialSessionMappingState state = OfficialSessionMappingState.active,
  String? retiredReason,
}) => OfficialSessionMapping(
  ownerAccountId: owner,
  aiProfileId: aiProfile,
  aiAccountId: aiAccount,
  aiDisplayName: '小鲸',
  conversationId: conversation,
  sessionId: sessionId,
  sessionGeneration: generation,
  authGeneration: authGeneration,
  personaVersion: personaVersion,
  bindingDigest: _digest,
  expectedBoundary: expectedBoundary,
  sourceCutoffSeq: sourceCutoffSeq,
  sourceRevision: sourceRevision,
  firstVisibleSeq: firstVisibleSeq,
  seedDigest: seedDigest,
  importBatchId: importBatchId,
  state: state,
  retiredReason: retiredReason,
  createdAtMs: 1000,
  updatedAtMs: 2000,
);

OfficialSessionSourceMap _sourceMap({
  String owner = _owner,
  String aiProfile = _aiProfile,
  String conversation = _conversation,
  int turns = 2,
  int updatedAtMs = 2000,
}) {
  final sources = <OfficialSessionSourceRecord>[];
  for (var i = 0; i < turns; i++) {
    sources.add(
      OfficialSessionSourceRecord(
        messageId: 'u$i',
        seq: 2 * i + 1,
        revision: 0,
        role: OfficialHistoryRole.user,
        digest: 'du$i',
        eventStart: 8 * i,
        eventEnd: 8 * i,
      ),
    );
    sources.add(
      OfficialSessionSourceRecord(
        messageId: 'a$i',
        seq: 2 * i + 2,
        revision: 0,
        role: OfficialHistoryRole.assistant,
        digest: 'da$i',
        eventStart: 8 * i + 3,
        eventEnd: 8 * i + 7,
      ),
    );
  }
  return OfficialSessionSourceMap(
    ownerAccountId: owner,
    aiProfileId: aiProfile,
    conversationId: conversation,
    sources: List<OfficialSessionSourceRecord>.unmodifiable(sources),
    updatedAtMs: updatedAtMs,
  );
}

class _MemoryClientPersistence implements ClientPersistence {
  _MemoryClientPersistence([Map<String, Object?>? initial])
    : _data = initial == null
          ? null
          : (jsonDecode(jsonEncode(initial)) as Map).cast<String, Object?>();

  Map<String, Object?>? _data;
  int writes = 0;

  @override
  Future<Map<String, Object?>?> read() async => _data == null
      ? null
      : (jsonDecode(jsonEncode(_data)) as Map).cast<String, Object?>();

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    writes++;
    _data = (jsonDecode(jsonEncode(snapshot)) as Map).cast<String, Object?>();
  }
}

class _FailingPersistence implements OfficialSessionMappingPersistence {
  _FailingPersistence(this.inner);
  final InMemoryOfficialSessionMappingPersistence inner;
  bool failNextWrite = false;

  @override
  Future<Map<String, Object?>?> read() => inner.read();

  @override
  Future<void> write(Map<String, Object?> data) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('disk full');
    }
    await inner.write(data);
  }
}

void main() {
  group('initial commit and cross-restart recovery', () {
    test('a fresh archive is empty and an initial checkpoint round-trips', () async {
      final persistence = InMemoryOfficialSessionMappingPersistence();
      final store = await OfficialSessionMappingStore.load(persistence);
      expect(store.isEmpty, isTrue);
      expect(store.mappingFor(_key()), isNull);

      final key = _key();
      await store.commitCheckpoint(
        mapping: _mapping(expectedBoundary: 40, firstVisibleSeq: 1),
        sourceMap: _sourceMap(),
      );
      expect(persistence.writeAttempts, 1, reason: 'single checkpoint write');
      final saved = store.mappingFor(key)!;
      expect(saved.sessionId, 'dsh-session-1');
      expect(saved.sessionGeneration, 1);
      expect(saved.expectedBoundary, 40);
      expect(saved.firstVisibleSeq, 1);
      expect(saved.importBatchId, 'batch-1');
      expect(store.sourceMapFor(key)!.sources, hasLength(4));
      expect(store.sourceMapFor(key)!.sources.first.eventStart, 0);
      expect(store.sourceMapFor(key)!.sources.last.eventEnd, 15);

      // "Restart": a fresh store loads the same section and sees the same data.
      final restarted = await OfficialSessionMappingStore.load(persistence);
      final restored = restarted.mappingFor(key)!;
      expect(restored.sessionId, 'dsh-session-1');
      expect(restored.sessionGeneration, 1);
      expect(restored.expectedBoundary, 40);
      expect(restored.firstVisibleSeq, 1);
      expect(restored.state, OfficialSessionMappingState.active);
      expect(restored.seedDigest, 'seed-1');
      expect(restored.bindingStamp.bindingDigest, _digest);
      expect(restored.historyState(restarted.sourceMapFor(key)!).turnCount, 2);
      expect(restarted.sourceMapFor(key)!.sources[1].messageId, 'a0');
      expect(restarted.retiredFor(key), isEmpty);
    });

    test('an append checkpoint updates the same generation/session idempotently', () async {
      final persistence = InMemoryOfficialSessionMappingPersistence();
      final store = await OfficialSessionMappingStore.load(persistence);
      final key = _key();
      await store.commitCheckpoint(
        mapping: _mapping(expectedBoundary: 40),
        sourceMap: _sourceMap(turns: 2),
      );
      final updated = _mapping(
        expectedBoundary: 64,
        sourceCutoffSeq: 13,
        sourceRevision: 3,
        seedDigest: 'seed-2',
      );
      await store.commitCheckpoint(
        mapping: updated,
        sourceMap: _sourceMap(turns: 3, updatedAtMs: 3000),
        expectedCurrentGeneration: 1,
      );
      expect(persistence.writeAttempts, 2);
      expect(store.mappingFor(key)!.expectedBoundary, 64);
      expect(store.mappingFor(key)!.sessionGeneration, 1);
      expect(store.mappingFor(key)!.seedDigest, 'seed-2');
      expect(store.sourceMapFor(key)!.sources, hasLength(6));
      // Replaying the exact same checkpoint is idempotent (no conflict).
      await store.commitCheckpoint(
        mapping: updated,
        sourceMap: _sourceMap(turns: 3, updatedAtMs: 3000),
        expectedCurrentGeneration: 1,
      );
      expect(persistence.writeAttempts, 3);
      final restarted = await OfficialSessionMappingStore.load(persistence);
      expect(restarted.mappingFor(key)!.expectedBoundary, 64);
    });

    test('a write failure leaves memory and storage unchanged', () async {
      final inner = InMemoryOfficialSessionMappingPersistence();
      final persistence = _FailingPersistence(inner);
      final store = await OfficialSessionMappingStore.load(persistence);
      final key = _key();
      await store.commitCheckpoint(
        mapping: _mapping(),
        sourceMap: _sourceMap(),
      );
      final before = store.mappingFor(key)!;

      persistence.failNextWrite = true;
      await expectLater(
        store.commitCheckpoint(
          mapping: _mapping(expectedBoundary: 99, seedDigest: 'seed-failed'),
          sourceMap: _sourceMap(turns: 3),
          expectedCurrentGeneration: 1,
        ),
        throwsA(isA<StateError>()),
      );
      expect(store.mappingFor(key)!.sessionId, before.sessionId);
      expect(store.mappingFor(key)!.sessionGeneration, 1);
      expect(store.mappingFor(key)!.expectedBoundary, 40);
      expect(store.mappingFor(key)!.seedDigest, 'seed-1');
      expect(store.sourceMapFor(key)!.sources, hasLength(4));
      expect(store.latestGenerationFor(key), 1);
      final reloaded = await OfficialSessionMappingStore.load(inner);
      expect(reloaded.mappingFor(key)!.sessionId, 'dsh-session-1');
      expect(reloaded.mappingFor(key)!.sessionGeneration, 1);
      expect(reloaded.mappingFor(key)!.expectedBoundary, 40);
      expect(reloaded.sourceMapFor(key)!.sources, hasLength(4));
    });
  });

  group('CAS, tombstones and the generation fence', () {
    test('a different live session/generation is refused; reusing a retired one is refused', () async {
      final persistence = InMemoryOfficialSessionMappingPersistence();
      final store = await OfficialSessionMappingStore.load(persistence);
      final key = _key();
      await store.commitCheckpoint(
        mapping: _mapping(),
        sourceMap: _sourceMap(),
      );

      await expectLater(
        store.commitCheckpoint(
          mapping: _mapping(sessionId: 'dsh-other', generation: 1),
          sourceMap: _sourceMap(),
        ),
        throwsA(
          isA<OfficialSessionMappingConflict>().having(
            (e) => e.code,
            'code',
            'generation_conflict',
          ),
        ),
      );
      await expectLater(
        store.commitCheckpoint(
          mapping: _mapping(sessionId: 'dsh-session-2', generation: 2),
          sourceMap: _sourceMap(),
        ),
        throwsA(
          isA<OfficialSessionMappingConflict>().having(
            (e) => e.code,
            'code',
            'generation_conflict',
          ),
        ),
      );
      await expectLater(
        store.commitCheckpoint(
          mapping: _mapping(),
          sourceMap: _sourceMap(),
          expectedCurrentGeneration: 9,
        ),
        throwsA(
          isA<OfficialSessionMappingConflict>().having(
            (e) => e.code,
            'code',
            'expected_generation',
          ),
        ),
      );

      // Fence the live generation, then a new generation is allowed.
      final before = await store.fence(
        logicalKey: key,
        state: OfficialSessionMappingState.needsRebuild,
        reason: 'source_removed',
        nowMs: 3000,
      );
      expect(before!.sessionGeneration, 1);
      expect(store.mappingFor(key)!.state, OfficialSessionMappingState.needsRebuild);
      expect(store.mappingFor(key)!.retiredReason, 'source_removed');
      expect(store.isFenced(key, sessionId: 'dsh-session-1'), isTrue);
      expect(store.isFenced(key, sessionGeneration: 1), isTrue);
      expect(store.isFenced(key, sessionGeneration: 2), isFalse);
      expect(persistence.writeAttempts, 2);

      // Same generation/session cannot be committed after fencing.
      await expectLater(
        store.commitCheckpoint(
          mapping: _mapping(),
          sourceMap: _sourceMap(),
        ),
        throwsA(isA<OfficialSessionMappingConflict>()),
      );
      // A new session at generation 2 succeeds and clears the live state.
      await store.commitCheckpoint(
        mapping: _mapping(sessionId: 'dsh-session-2', generation: 2),
        sourceMap: _sourceMap(),
        expectedCurrentGeneration: 1,
      );
      expect(store.mappingFor(key)!.sessionId, 'dsh-session-2');
      expect(store.mappingFor(key)!.sessionGeneration, 2);
      expect(store.mappingFor(key)!.state, OfficialSessionMappingState.active);
      expect(store.isFenced(key, sessionId: 'dsh-session-1'), isTrue);
      expect(store.latestGenerationFor(key), 2);

      // Reusing the retired session ID or an older generation is refused.
      await expectLater(
        store.commitCheckpoint(
          mapping: _mapping(sessionId: 'dsh-session-1', generation: 3),
          sourceMap: _sourceMap(),
        ),
        throwsA(
          isA<OfficialSessionMappingConflict>().having(
            (e) => e.code,
            'code',
            'retired_session',
          ),
        ),
      );
      await expectLater(
        store.commitCheckpoint(
          mapping: _mapping(sessionId: 'dsh-session-3', generation: 1),
          sourceMap: _sourceMap(),
        ),
        throwsA(isA<OfficialSessionMappingConflict>()),
      );

      // Tombstones survive a restart.
      final restarted = await OfficialSessionMappingStore.load(persistence);
      expect(restarted.retiredFor(key), hasLength(1));
      expect(restarted.retiredFor(key).single.sessionId, 'dsh-session-1');
      expect(restarted.retiredFor(key).single.sessionGeneration, 1);
      expect(restarted.retiredFor(key).single.reason, 'source_removed');
      expect(restarted.isFenced(key, sessionId: 'dsh-session-1'), isTrue);
      expect(restarted.mappingFor(key)!.sessionGeneration, 2);
    });

    test('fencing is idempotent and keeps one tombstone per generation', () async {
      final persistence = InMemoryOfficialSessionMappingPersistence();
      final store = await OfficialSessionMappingStore.load(persistence);
      final key = _key();
      await store.commitCheckpoint(
        mapping: _mapping(),
        sourceMap: _sourceMap(),
      );
      await store.fence(
        logicalKey: key,
        state: OfficialSessionMappingState.revoked,
        reason: 'revoked',
      );
      final writes = persistence.writeAttempts;
      final again = await store.fence(
        logicalKey: key,
        state: OfficialSessionMappingState.revoked,
        reason: 'revoked',
      );
      expect(again!.state, OfficialSessionMappingState.revoked);
      expect(store.retiredFor(key), hasLength(1));
      expect(persistence.writeAttempts, writes);
    });

    test('a fence write failure still fences in memory (old generation rejected)', () async {
      final inner = InMemoryOfficialSessionMappingPersistence();
      final persistence = _FailingPersistence(inner);
      final store = await OfficialSessionMappingStore.load(persistence);
      final key = _key();
      await store.commitCheckpoint(
        mapping: _mapping(),
        sourceMap: _sourceMap(),
      );
      persistence.failNextWrite = true;
      await expectLater(
        store.fence(
          logicalKey: key,
          state: OfficialSessionMappingState.revoked,
          reason: 'revoked',
        ),
        throwsA(isA<StateError>()),
      );
      // In memory the old generation is fenced immediately.
      expect(store.mappingFor(key)!.state, OfficialSessionMappingState.revoked);
      expect(store.isFenced(key, sessionGeneration: 1), isTrue);
      // The durable copy still holds the old row; startup must re-check it
      // against the ledger/source and fence again (it is never trusted alone).
      final reloaded = await OfficialSessionMappingStore.load(inner);
      expect(reloaded.mappingFor(key)!.state, OfficialSessionMappingState.active);
    });
  });

  group('account isolation and invalidateOwner', () {
    test('two accounts in separate ClientPersistence instances stay isolated', () async {
      final clientA = _MemoryClientPersistence();
      final clientB = _MemoryClientPersistence();
      final storeA = await OfficialSessionMappingStore.load(
        ClientPersistenceOfficialSessionMappingPersistence(clientA),
      );
      final storeB = await OfficialSessionMappingStore.load(
        ClientPersistenceOfficialSessionMappingPersistence(clientB),
      );
      await storeA.commitCheckpoint(
        mapping: _mapping(),
        sourceMap: _sourceMap(),
      );
      await storeB.commitCheckpoint(
        mapping: _mapping(
          owner: _ownerB,
          sessionId: 'dsh-owner-b',
        ),
        sourceMap: _sourceMap(owner: _ownerB),
      );
      expect(clientA.writes, 1);
      expect(clientB.writes, 1);
      final a = await OfficialSessionMappingStore.load(
        ClientPersistenceOfficialSessionMappingPersistence(clientA),
      );
      final b = await OfficialSessionMappingStore.load(
        ClientPersistenceOfficialSessionMappingPersistence(clientB),
      );
      expect(a.mappingFor(_key())!.sessionId, 'dsh-session-1');
      expect(a.mappingFor(_key(owner: _ownerB)), isNull);
      expect(b.mappingFor(_key(owner: _ownerB))!.sessionId, 'dsh-owner-b');
      expect(b.mappingFor(_key()), isNull);

      // The adapter writes only its own section and keeps other sections.
      final persisted = await clientA.read();
      expect(persisted!.keys, <String>[officialSessionMappingSection]);
      expect(
        ClientPersistenceOfficialSessionMappingPersistence.defaultSection,
        'officialAgentSessionMapping',
      );
    });

    test('invalidateOwner fences one owner only; dual-AI rows are independent', () async {
      final persistence = InMemoryOfficialSessionMappingPersistence();
      final store = await OfficialSessionMappingStore.load(persistence);
      final keyA = _key();
      final keyB = _key(owner: _ownerB);
      final keyOtherAi = _key(aiProfile: 'profile-2');
      await store.commitCheckpoint(
        mapping: _mapping(),
        sourceMap: _sourceMap(),
      );
      await store.commitCheckpoint(
        mapping: _mapping(
          owner: _ownerB,
          sessionId: 'dsh-b',
        ),
        sourceMap: _sourceMap(owner: _ownerB),
      );
      await store.commitCheckpoint(
        mapping: _mapping(
          aiProfile: 'profile-2',
          aiAccount: 'ai-account-2',
          sessionId: 'dsh-a2',
        ),
        sourceMap: _sourceMap(aiProfile: 'profile-2'),
      );
      final count = await store.invalidateOwner(
        _owner,
        state: OfficialSessionMappingState.revoked,
        reason: 'revoked',
        nowMs: 4000,
      );
      expect(count, 2);
      expect(store.mappingFor(keyA)!.state, OfficialSessionMappingState.revoked);
      expect(store.mappingFor(keyOtherAi)!.state, OfficialSessionMappingState.revoked);
      expect(store.mappingFor(keyB)!.state, OfficialSessionMappingState.active);
      expect(store.isFenced(keyA, sessionId: 'dsh-session-1'), isTrue);
      expect(store.isFenced(keyB, sessionId: 'dsh-b'), isFalse);

      final restarted = await OfficialSessionMappingStore.load(persistence);
      expect(restarted.mappingFor(keyA)!.state, OfficialSessionMappingState.revoked);
      expect(restarted.mappingFor(keyB)!.state, OfficialSessionMappingState.active);
    });
  });

  group('fail-closed archives', () {
    test('an unknown or missing schema version fails closed', () async {
      final persistence = InMemoryOfficialSessionMappingPersistence(<String, Object?>{
        'schemaVersion': 2,
        'mappings': <String, Object?>{},
        'sourceMaps': <String, Object?>{},
        'retired': <String, Object?>{},
      });
      await expectLater(
        OfficialSessionMappingStore.load(persistence),
        throwsFormatException,
      );
      final missing = InMemoryOfficialSessionMappingPersistence(<String, Object?>{
        'mappings': <String, Object?>{},
      });
      await expectLater(
        OfficialSessionMappingStore.load(missing),
        throwsFormatException,
      );
    });

    test('malformed records, key mismatches and orphan source maps fail closed', () async {
      final validMapping = _mapping().toJson();
      final validSources = _sourceMap().toJson();
      final cases = <Map<String, Object?>>[
        // Key does not match the record.
        <String, Object?>{
          'schemaVersion': 1,
          'mappings': <String, Object?>{'wrong-key': validMapping},
          'sourceMaps': <String, Object?>{
            'wrong-key': validSources,
          },
          'retired': <String, Object?>{},
        },
        // Active mapping without a source map.
        <String, Object?>{
          'schemaVersion': 1,
          'mappings': <String, Object?>{_key(): validMapping},
          'sourceMaps': <String, Object?>{},
          'retired': <String, Object?>{},
        },
        // Bad field type.
        <String, Object?>{
          'schemaVersion': 1,
          'mappings': <String, Object?>{
            _key(): <String, Object?>{...validMapping, 'sessionGeneration': 0},
          },
          'sourceMaps': <String, Object?>{_key(): validSources},
          'retired': <String, Object?>{},
        },
        // Bad retired tombstone.
        <String, Object?>{
          'schemaVersion': 1,
          'mappings': <String, Object?>{_key(): validMapping},
          'sourceMaps': <String, Object?>{_key(): validSources},
          'retired': <String, Object?>{
            _key(): <Object?>[
              <String, Object?>{'sessionId': 'x'},
            ],
          },
        },
      ];
      for (final raw in cases) {
        final persistence = InMemoryOfficialSessionMappingPersistence(raw);
        await expectLater(
          OfficialSessionMappingStore.load(persistence),
          throwsFormatException,
          reason: 'archive must be rejected: $raw',
        );
      }
    });

    test('the ClientPersistence adapter fails closed on a non-object section', () async {
      final client = _MemoryClientPersistence(<String, Object?>{
        officialSessionMappingSection: 'not-an-object',
      });
      await expectLater(
        OfficialSessionMappingStore.load(
          ClientPersistenceOfficialSessionMappingPersistence(client),
        ),
        throwsFormatException,
      );
    });

    test('unknown additive fields on an old snapshot are ignored', () async {
      final mapping = _mapping().toJson()..['futureField'] = 'ignored';
      final sources = _sourceMap().toJson()..['futureField'] = 7;
      final persistence = InMemoryOfficialSessionMappingPersistence(<String, Object?>{
        'schemaVersion': 1,
        'mappings': <String, Object?>{_key(): mapping},
        'sourceMaps': <String, Object?>{_key(): sources},
        'retired': <String, Object?>{},
        'futureTopLevel': true,
      });
      final store = await OfficialSessionMappingStore.load(persistence);
      expect(store.mappingFor(_key())!.sessionId, 'dsh-session-1');
      expect(store.sourceMapFor(_key())!.sources, hasLength(4));
    });
  });
}
