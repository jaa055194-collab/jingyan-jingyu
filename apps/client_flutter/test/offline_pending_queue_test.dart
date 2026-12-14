import 'package:client_flutter/data/offline_pending_queue.dart';
import 'package:client_flutter/data/offline_pending_sync.dart';
import 'package:client_flutter/data/vault_blob_store.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

/// In-memory stand-in for the encrypted vault. It only records what the queue
/// hands to the vault, so a test can prove nothing is written when the vault
/// is absent and that a duplicate exchange id never becomes a second row.
final class _FakeVault implements VaultRecordStore {
  final Map<String, Map<String, Object?>> records = {};

  @override
  Future<Map<String, Object?>?> readRecord(String scope) async =>
      records[scope];

  @override
  Future<void> writeRecord(String scope, Map<String, Object?> record) async =>
      records[scope] = record;

  @override
  Future<void> removeRecord(String scope) async => records.remove(scope);
}

/// Records every replayed exchange id and can fail selected ones the way the
/// host does: canonical conflict or a transient outage.
final class _FakePush {
  final List<String> pushed = [];
  Set<String> conflicts = const {};
  Set<String> transient = const {};

  Future<int> call(
    String profileId, {
    required String exchangeId,
    required String user,
    required String assistant,
  }) async {
    pushed.add(exchangeId);
    if (conflicts.contains(exchangeId)) {
      throw const HostRequestException(
        Failure(FailureCode.conflict, 'changed'),
      );
    }
    if (transient.contains(exchangeId)) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, 'offline'),
      );
    }
    return pushed.length;
  }
}

OfflinePendingItem _item(String id, {int attempt = 0}) => OfflinePendingItem(
  profile: 'profile-a',
  exchangeId: id,
  user: '我：$id',
  assistant: 'AI：$id',
  attempt: attempt,
  createdAt: '2026-12-14T00:00:0${id.length % 10}.000Z',
);

void main() {
  test('the same client id never becomes a second queue row', () async {
    final vault = _FakeVault();
    final queue = OfflinePendingQueue(store: vault, owner: 'owner');
    expect(await queue.enqueue(_item('ex-1')), isTrue);
    expect(await queue.enqueue(_item('ex-1')), isFalse);
    expect((await queue.pending()).length, 1);
  });

  test('syncing the same item twice produces exactly one push per sync', () async {
    final vault = _FakeVault();
    final queue = OfflinePendingQueue(store: vault, owner: 'owner');
    final push = _FakePush();
    await queue.enqueue(_item('ex-1'));

    final first = await OfflinePendingSync(push: push.call, queue: queue).run();
    expect(first.pushed, 1);
    expect(await queue.pending(), isEmpty);

    // A second sync has nothing left to replay, so no duplicate is produced.
    final second = await OfflinePendingSync(push: push.call, queue: queue).run();
    expect(second.isEmpty, isTrue);
    expect(push.pushed, ['ex-1']);
  });

  test('a transient failure keeps the item and counts the attempt', () async {
    final vault = _FakeVault();
    final queue = OfflinePendingQueue(store: vault, owner: 'owner');
    final push = _FakePush()..transient = {'ex-1'};
    await queue.enqueue(_item('ex-1'));

    final report = await OfflinePendingSync(push: push.call, queue: queue).run();
    expect(report.kept, 1);
    final pending = await queue.pending();
    expect(pending.single.attempt, 1);
    expect(pending.single.exchangeId, 'ex-1');
  });

  test('a canonical conflict drops the item instead of replaying it', () async {
    final vault = _FakeVault();
    final queue = OfflinePendingQueue(store: vault, owner: 'owner');
    final push = _FakePush()..conflicts = {'ex-1'};
    await queue.enqueue(_item('ex-1'));

    final report = await OfflinePendingSync(push: push.call, queue: queue).run();
    expect(report.dropped, 1);
    expect(await queue.pending(), isEmpty);
  });

  test('without a vault nothing is written and the queue is disabled', () async {
    final queue = OfflinePendingQueue(store: null, owner: 'owner');
    expect(queue.available, isFalse);
    expect(await queue.enqueue(_item('ex-1')), isFalse);
    expect(await queue.pending(), isEmpty);
    final report = await OfflinePendingSync(
      push: _FakePush().call,
      queue: queue,
    ).run();
    expect(report.isEmpty, isTrue);
  });

  test('interleaved enqueue, remove and clear leave a consistent queue', () async {
    final vault = _FakeVault();
    final queue = OfflinePendingQueue(store: vault, owner: 'owner');
    final ops = <Future<void>>[];
    for (var i = 0; i < 20; i++) {
      ops.add(queue.enqueue(_item('ex-$i')).then((_) {}));
      if (i.isOdd) ops.add(queue.remove('ex-${i - 1}'));
      if (i == 10) ops.add(queue.clear());
    }
    await Future.wait(ops);

    final pending = await queue.pending();
    final ids = pending.map((item) => item.exchangeId).toList();
    expect(ids.toSet().length, ids.length, reason: 'no duplicate rows');
    for (final item in pending) {
      expect(item.exchangeId, startsWith('ex-'));
    }
    // After the clear at i=10, every row that was enqueued and not removed by
    // the interleaved odd-index removals must still be there.
    for (final id in ['ex-11', 'ex-13', 'ex-15', 'ex-17', 'ex-19']) {
      expect(ids, contains(id), reason: 'no lost rows after the clear');
    }
    expect(ids, isNot(contains('ex-12')));
  });

  test('overlapping replays never push the same id twice', () async {
    final vault = _FakeVault();
    final queue = OfflinePendingQueue(store: vault, owner: 'owner');
    final push = _FakePush();
    for (var i = 0; i < 5; i++) {
      await queue.enqueue(_item('ex-$i'));
    }
    final sync = OfflinePendingSync(push: push.call, queue: queue);

    await Future.wait([
      sync.run(),
      sync.run(),
      queue.enqueue(_item('ex-late')),
    ]);

    final ids = push.pushed;
    expect(ids.toSet().length, ids.length, reason: 'no duplicate pushes');
  });

  test('clear empties the queue and dequeue removes one item', () async {
    final vault = _FakeVault();
    final queue = OfflinePendingQueue(store: vault, owner: 'owner');
    await queue.enqueue(_item('ex-1'));
    await queue.enqueue(_item('ex-2'));
    await queue.remove('ex-1');
    expect((await queue.pending()).single.exchangeId, 'ex-2');
    await queue.clear();
    expect(await queue.pending(), isEmpty);
    expect(await queue.lastSyncAt(), isNull);
  });
}
