// R3/G7 PR1: OfficialTurnWritebackStore.clear — revocation-side outbox cleanup.
//
// Real writeback store (in-memory persistence). Logout/revoke/delete must clear
// writeback rows even in local-only mode, where host writeback itself is
// refused.

import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:client_flutter/features/official_agent/official_turn_writeback_store.dart';
import 'package:flutter_test/flutter_test.dart';

OfficialTurnWritebackLedger _ledger({
  required String owner,
  required String aiProfile,
  String conversation = 'conv-1',
}) => OfficialTurnWritebackLedger.empty(
  ownerAccountId: owner,
  aiProfileId: aiProfile,
  aiAccountId: 'ai-$aiProfile',
  conversationId: conversation,
);

String _key(String owner, String aiProfile) =>
    officialSessionLogicalKey(owner, aiProfile, 'conv-1');

Future<OfficialTurnWritebackStore> _seededStore() async {
  final store = await OfficialTurnWritebackStore.load(
    InMemoryOfficialTurnWritebackPersistence(),
  );
  await store.save(_ledger(owner: 'owner-a', aiProfile: 'profile-1'));
  await store.save(_ledger(owner: 'owner-a', aiProfile: 'profile-2'));
  await store.save(_ledger(owner: 'owner-b', aiProfile: 'profile-1'));
  return store;
}

void main() {
  test('clear with no scope drops every writeback ledger', () async {
    final store = await _seededStore();
    final removed = await store.clear();
    expect(removed, 3);
    expect(store.ledgers, isEmpty);
    // Idempotent: nothing left to clear makes no further write.
    expect(await store.clear(), 0);
  });

  test('owner scope drops only that owner; AI scope drops only that AI', () async {
    final store = await _seededStore();
    expect(await store.clear(ownerAccountId: 'owner-a', aiProfileId: 'profile-1'), 1);
    expect(store.ledgers, hasLength(2));
    expect(store.ledgerFor(_key('owner-a', 'profile-2')), isNotNull);
    expect(store.ledgerFor(_key('owner-b', 'profile-1')), isNotNull);
    expect(store.ledgerFor(_key('owner-a', 'profile-1')), isNull);

    expect(await store.clear(ownerAccountId: 'owner-a'), 1);
    expect(store.ledgers, hasLength(1));
    expect(store.ledgerFor(_key('owner-b', 'profile-1')), isNotNull);
    expect(store.ledgerFor(_key('owner-a', 'profile-2')), isNull);
  });

  test('clear is allowed in local-only mode (revocation, not a host writeback)', () async {
    final persistence = InMemoryOfficialTurnWritebackPersistence();
    final writable = await OfficialTurnWritebackStore.load(persistence);
    await writable.save(_ledger(owner: 'owner-a', aiProfile: 'profile-1'));

    final localOnly = await OfficialTurnWritebackStore.load(
      persistence,
      isLocalOnly: () => true,
    );
    expect(localOnly.isLocalOnly, isTrue);
    expect(await localOnly.clear(), 1);
    expect(localOnly.ledgers, isEmpty);
    // The read path still works; host writeback stays refused.
    expect(
      () => localOnly.save(_ledger(owner: 'owner-a', aiProfile: 'profile-1')),
      throwsA(isA<OfficialTurnWritebackLocalOnlyException>()),
    );
  });

  test('a failing persistence write leaves memory unchanged', () async {
    final inner = InMemoryOfficialTurnWritebackPersistence();
    final failing = _FailingPersistence(inner);
    final store = await OfficialTurnWritebackStore.load(failing);
    await store.save(_ledger(owner: 'owner-a', aiProfile: 'profile-1'));
    failing.failNext = true;
    await expectLater(store.clear(), throwsA(isA<StateError>()));
    expect(store.ledgers, hasLength(1));
  });
}

class _FailingPersistence implements OfficialTurnWritebackPersistence {
  _FailingPersistence(this.inner);
  final InMemoryOfficialTurnWritebackPersistence inner;
  bool failNext = false;

  @override
  Future<Map<String, Object?>?> read() => inner.read();

  @override
  Future<void> write(Map<String, Object?> data) async {
    if (failNext) {
      failNext = false;
      throw StateError('disk full');
    }
    await inner.write(data);
  }
}
