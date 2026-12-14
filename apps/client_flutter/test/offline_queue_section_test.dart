import 'package:client_flutter/data/offline_pending_queue.dart';
import 'package:client_flutter/data/vault_blob_store.dart';
import 'package:client_flutter/features/chat/offline_queue_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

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

/// The page-facing binding over a real queue, so the test proves the mounted
/// section shows the queue's actual contents rather than a cached value.
final class _QueueBinding implements OfflineQueueBinding {
  _QueueBinding(this.queue);

  final OfflinePendingQueue queue;
  int retries = 0;
  int clears = 0;

  @override
  bool get available => queue.available;

  @override
  Future<int> pendingCount() async => (await queue.pending()).length;

  @override
  Future<DateTime?> lastSyncAt() => queue.lastSyncAt();

  @override
  Future<void> retry() async {
    retries++;
    for (final item in await queue.pending()) {
      await queue.remove(item.exchangeId);
    }
  }

  @override
  Future<void> clear() async {
    clears++;
    await queue.clear();
  }
}

OfflinePendingItem _item(String id) => OfflinePendingItem(
  profile: 'profile-a',
  exchangeId: id,
  user: '我：$id',
  assistant: 'AI：$id',
  attempt: 0,
  createdAt: '2026-12-14T00:00:00.000Z',
);

void main() {
  testWidgets('the mounted section shows the real queue count and actions', (
    tester,
  ) async {
    final vault = _FakeVault();
    final queue = OfflinePendingQueue(store: vault, owner: 'owner');
    await queue.enqueue(_item('ex-1'));
    await queue.enqueue(_item('ex-2'));
    final binding = _QueueBinding(queue);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: OfflineQueueSection(binding: binding)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('offline-queue-section')), findsOneWidget);
    expect(find.text('待同步 2 条'), findsOneWidget);

    await tester.tap(find.byKey(const Key('offline-queue-section')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('offline-queue-panel')), findsOneWidget);
    expect(find.text('待同步：2 条'), findsOneWidget);

    await tester.tap(find.byKey(const Key('offline-queue-retry')));
    await tester.pumpAndSettle();
    expect(binding.retries, 1);
    expect(await queue.pending(), isEmpty);
    expect(find.text('待同步：0 条'), findsOneWidget);
  });

  testWidgets('the section reports an unavailable vault without actions', (
    tester,
  ) async {
    final queue = OfflinePendingQueue(store: null, owner: 'owner');
    final binding = _QueueBinding(queue);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: OfflineQueueSection(binding: binding)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('offline-queue-section')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('offline-queue-unavailable')), findsOneWidget);
    expect(find.byKey(const Key('offline-queue-retry')), findsNothing);
  });
}
