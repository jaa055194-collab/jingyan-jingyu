// R3/G7 PR1: logout / revoke / delete invalidation of session mappings.
//
// Real durable mapping store (in-memory persistence double) — no host, DSH
// runtime or network. Verifies that invalidated mappings are revoked with
// tombstones kept, caches are listed, other owners/AIs are untouched and a
// late writer can never resurrect an old generation.

import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

const String _ownerA = 'owner-a';
const String _ownerB = 'owner-b';
const String _digest =
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

String _key(String owner, String aiProfile, String conversation) =>
    officialSessionLogicalKey(owner, aiProfile, conversation);

OfficialSessionMapping _mapping({
  required String owner,
  required String aiProfile,
  String conversation = 'conv-1',
  String sessionId = 'dsh-1',
  int generation = 1,
}) => OfficialSessionMapping(
  ownerAccountId: owner,
  aiProfileId: aiProfile,
  aiAccountId: 'ai-$aiProfile',
  aiDisplayName: '小鲸',
  conversationId: conversation,
  sessionId: sessionId,
  sessionGeneration: generation,
  authGeneration: 1,
  personaVersion: 1,
  bindingDigest: _digest,
  expectedBoundary: 10,
  sourceCutoffSeq: 3,
  sourceRevision: 1,
  seedDigest: 'seed-1',
  importBatchId: 'batch-1',
  state: OfficialSessionMappingState.active,
  createdAtMs: 1000,
  updatedAtMs: 2000,
);

OfficialSessionSourceMap _sourceMap({
  required String owner,
  required String aiProfile,
  String conversation = 'conv-1',
}) => OfficialSessionSourceMap(
  ownerAccountId: owner,
  aiProfileId: aiProfile,
  conversationId: conversation,
  sources: const <OfficialSessionSourceRecord>[
    OfficialSessionSourceRecord(
      messageId: 'u0',
      seq: 1,
      revision: 0,
      role: OfficialHistoryRole.user,
      digest: 'du0',
      eventStart: 0,
      eventEnd: 0,
    ),
  ],
  updatedAtMs: 2000,
);

Future<OfficialSessionMappingStore> _storeWith({
  List<OfficialSessionMapping>? mappings,
  OfficialSessionMappingPersistence? persistence,
}) async {
  final store = await OfficialSessionMappingStore.load(
    persistence ?? InMemoryOfficialSessionMappingPersistence(),
  );
  for (final mapping in mappings ??
      <OfficialSessionMapping>[
        _mapping(owner: _ownerA, aiProfile: 'ai-1', conversation: 'conv-1'),
        _mapping(
          owner: _ownerA,
          aiProfile: 'ai-1',
          conversation: 'conv-2',
          sessionId: 'dsh-2',
        ),
        _mapping(owner: _ownerA, aiProfile: 'ai-2', conversation: 'conv-3'),
        _mapping(owner: _ownerB, aiProfile: 'ai-1', conversation: 'conv-1'),
      ]) {
    await store.commitCheckpoint(
      mapping: mapping,
      sourceMap: _sourceMap(
        owner: mapping.ownerAccountId,
        aiProfile: mapping.aiProfileId,
        conversation: mapping.conversationId,
      ),
    );
  }
  return store;
}

void main() {
  group('invalidateForLogout', () {
    test('revokes only that owner\'s live mappings, keeps tombstones and lists caches', () async {
      final persistence = InMemoryOfficialSessionMappingPersistence();
      final store = await _storeWith(persistence: persistence);
      final writesBefore = persistence.writeAttempts;

      final result = await store.invalidateForLogout(_ownerA, nowMs: 5000);

      expect(result.invalidatedMappings, 3);
      expect(result.tombstonesKept, 3);
      expect(
        result.cacheKeys,
        containsAll(<String>[
          OfficialMappingCacheKeys.recentViews,
          OfficialMappingCacheKeys.searchIndex,
          OfficialMappingCacheKeys.materialSync,
          OfficialMappingCacheKeys.webCache,
          OfficialMappingCacheKeys.sessionHandles,
        ]),
      );
      expect(result.cacheKeys, isNot(contains(OfficialMappingCacheKeys.sourceMaps)));
      expect(persistence.writeAttempts, writesBefore + 1, reason: 'single batched write');

      for (final key in <String>[
        _key(_ownerA, 'ai-1', 'conv-1'),
        _key(_ownerA, 'ai-1', 'conv-2'),
        _key(_ownerA, 'ai-2', 'conv-3'),
      ]) {
        final mapping = store.mappingFor(key)!;
        expect(mapping.state, OfficialSessionMappingState.revoked);
        expect(mapping.retiredReason, 'logout');
        expect(mapping.updatedAtMs, 5000);
        expect(store.retiredFor(key), hasLength(1));
        expect(store.isFenced(key, sessionId: mapping.sessionId), isTrue);
        // Source maps remain (only delete drops them).
        expect(store.sourceMapFor(key), isNotNull);
      }
      // Owner B is untouched.
      final other = store.mappingFor(_key(_ownerB, 'ai-1', 'conv-1'))!;
      expect(other.state, OfficialSessionMappingState.active);
      expect(store.retiredFor(_key(_ownerB, 'ai-1', 'conv-1')), isEmpty);

      // Restart: the durable section carries the revoked rows + tombstones.
      final reloaded = await OfficialSessionMappingStore.load(persistence);
      final revoked = reloaded.mappingFor(_key(_ownerA, 'ai-1', 'conv-1'))!;
      expect(revoked.state, OfficialSessionMappingState.revoked);
      expect(reloaded.retiredFor(_key(_ownerA, 'ai-1', 'conv-1')), hasLength(1));
      expect(reloaded.isFenced(_key(_ownerA, 'ai-1', 'conv-1'), sessionId: 'dsh-1'), isTrue);
      // Re-running logout is idempotent: nothing to invalidate, no write.
      final writesAfterReload = persistence.writeAttempts;
      final again = await reloaded.invalidateForLogout(_ownerA, nowMs: 6000);
      expect(again.invalidatedMappings, 0);
      expect(again.tombstonesKept, 3);
      expect(persistence.writeAttempts, writesAfterReload);
    });

    test('a late writer cannot resurrect an old session or generation', () async {
      final store = await _storeWith(
        mappings: <OfficialSessionMapping>[
          _mapping(owner: _ownerA, aiProfile: 'ai-1', conversation: 'conv-1'),
        ],
      );
      final key = _key(_ownerA, 'ai-1', 'conv-1');
      await store.invalidateForLogout(_ownerA, nowMs: 5000);

      // Same session id (even with a higher generation) is refused.
      await expectLater(
        store.commitCheckpoint(
          mapping: _mapping(
            owner: _ownerA,
            aiProfile: 'ai-1',
            sessionId: 'dsh-1',
            generation: 2,
          ),
          sourceMap: _sourceMap(owner: _ownerA, aiProfile: 'ai-1'),
        ),
        throwsA(
          isA<OfficialSessionMappingConflict>().having(
            (conflict) => conflict.code,
            'code',
            'retired_session',
          ),
        ),
      );
      // A new session id with a non-increasing generation is refused too.
      await expectLater(
        store.commitCheckpoint(
          mapping: _mapping(
            owner: _ownerA,
            aiProfile: 'ai-1',
            sessionId: 'dsh-new',
            generation: 1,
          ),
          sourceMap: _sourceMap(owner: _ownerA, aiProfile: 'ai-1'),
        ),
        throwsA(
          isA<OfficialSessionMappingConflict>().having(
            (conflict) => conflict.code,
            'code',
            'retired_generation',
          ),
        ),
      );
      // The revoked row and tombstone are still there; nothing became active.
      expect(store.mappingFor(key)!.state, OfficialSessionMappingState.revoked);
      expect(store.mappings.where((m) => m.ownerAccountId == _ownerA && m.isActive), isEmpty);
    });
  });

  group('invalidateForRevoke', () {
    test('scopes to one AI profile; other AIs of the same owner stay active', () async {
      final store = await _storeWith();
      final result = await store.invalidateForRevoke(
        ownerAccountId: _ownerA,
        aiProfileId: 'ai-1',
        nowMs: 7000,
      );
      expect(result.invalidatedMappings, 2);
      expect(
        store.mappingFor(_key(_ownerA, 'ai-1', 'conv-1'))!.state,
        OfficialSessionMappingState.revoked,
      );
      expect(
        store.mappingFor(_key(_ownerA, 'ai-1', 'conv-2'))!.state,
        OfficialSessionMappingState.revoked,
      );
      expect(
        store.mappingFor(_key(_ownerA, 'ai-2', 'conv-3'))!.state,
        OfficialSessionMappingState.active,
      );
      expect(
        store.mappingFor(_key(_ownerB, 'ai-1', 'conv-1'))!.state,
        OfficialSessionMappingState.active,
      );
      expect(
        store.retiredFor(_key(_ownerA, 'ai-2', 'conv-3')),
        isEmpty,
      );
    });
  });

  group('invalidateForDelete', () {
    test('drops source maps, keeps tombstones and includes sourceMaps in caches', () async {
      final persistence = InMemoryOfficialSessionMappingPersistence();
      final store = await _storeWith(persistence: persistence);
      final result = await store.invalidateForDelete(_ownerA, nowMs: 8000);

      expect(result.invalidatedMappings, 3);
      expect(result.tombstonesKept, 3);
      expect(result.cacheKeys, contains(OfficialMappingCacheKeys.sourceMaps));
      for (final key in <String>[
        _key(_ownerA, 'ai-1', 'conv-1'),
        _key(_ownerA, 'ai-1', 'conv-2'),
        _key(_ownerA, 'ai-2', 'conv-3'),
      ]) {
        expect(store.mappingFor(key)!.state, OfficialSessionMappingState.revoked);
        expect(store.mappingFor(key)!.retiredReason, 'account_deleted');
        expect(store.sourceMapFor(key), isNull);
        expect(store.retiredFor(key), hasLength(1));
      }
      // Owner B keeps its active mapping + source map.
      expect(
        store.mappingFor(_key(_ownerB, 'ai-1', 'conv-1'))!.state,
        OfficialSessionMappingState.active,
      );
      expect(store.sourceMapFor(_key(_ownerB, 'ai-1', 'conv-1')), isNotNull);

      // Reload validates (revoked mappings do not need a source map).
      final reloaded = await OfficialSessionMappingStore.load(persistence);
      expect(reloaded.mappingFor(_key(_ownerA, 'ai-1', 'conv-1'))!.state,
          OfficialSessionMappingState.revoked);
      expect(reloaded.sourceMapFor(_key(_ownerA, 'ai-1', 'conv-1')), isNull);
      expect(reloaded.retiredFor(_key(_ownerA, 'ai-1', 'conv-1')), hasLength(1));
    });
  });

  group('edge cases', () {
    test('unknown owner / already-revoked state returns zero counts but still lists caches', () async {
      final store = await _storeWith(
        mappings: <OfficialSessionMapping>[
          _mapping(owner: _ownerA, aiProfile: 'ai-1', conversation: 'conv-1'),
        ],
      );
      final missing = await store.invalidateForLogout('nobody', nowMs: 1);
      expect(missing.invalidatedMappings, 0);
      expect(missing.tombstonesKept, 0);
      expect(missing.cacheKeys, isNotEmpty);

      final first = await store.invalidateForLogout(_ownerA, nowMs: 2);
      final second = await store.invalidateForLogout(_ownerA, nowMs: 3);
      expect(first.invalidatedMappings, 1);
      expect(second.invalidatedMappings, 0);
      expect(second.tombstonesKept, 1);
    });

    test('empty owner is rejected', () async {
      final store = await _storeWith();
      await expectLater(
        store.invalidateForLogout('  '),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        store.invalidateForDelete(''),
        throwsA(isA<FormatException>()),
      );
    });

    test('exportMigration after invalidation carries revoked rows + tombstones for that owner only', () async {
      final store = await _storeWith();
      await store.invalidateForLogout(_ownerA, nowMs: 9000);
      final export = await store.exportMigration(ownerAccountId: _ownerA, nowMs: 9100);
      expect(export.ownerAccountId, _ownerA);
      expect(export.mappings, hasLength(3));
      expect(export.activeCount, 0);
      expect(export.mappings.every((m) => m.state == OfficialSessionMappingState.revoked), isTrue);
      expect(export.retired.length, 3);
      expect(export.tombstoneCount, 3);
      expect(export.sourceMaps, hasLength(3));
      expect(export.sourceMaps.every((s) => s.ownerAccountId == _ownerA), isTrue);

      final roundTrip = OfficialMappingMigrationExport.fromJson(export.toJson());
      expect(roundTrip.mappings, hasLength(3));
      expect(roundTrip.tombstoneCount, 3);
    });
  });
}
