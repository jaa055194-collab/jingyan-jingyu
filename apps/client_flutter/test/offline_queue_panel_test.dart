import 'package:client_flutter/features/android_private_ai/offline_queue_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  Future<void> pump(
    WidgetTester tester, {
    required bool available,
    int pending = 0,
    DateTime? lastSync,
    required Future<void> Function() onRetry,
    required Future<void> Function() onClear,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OfflineQueuePanel(
            available: available,
            pendingCount: pending,
            lastSyncAt: lastSync,
            onRetry: onRetry,
            onClear: onClear,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('shows the pending count and the last sync time', (tester) async {
    await pump(
      tester,
      available: true,
      pending: 3,
      lastSync: DateTime.utc(2026, 12, 14, 8, 30),
      onRetry: () async {},
      onClear: () async {},
    );
    expect(find.byKey(const Key('offline-queue-count')), findsOneWidget);
    expect(find.text('待同步：3 条'), findsOneWidget);
    expect(find.byKey(const Key('offline-queue-last-sync')), findsOneWidget);
  });

  testWidgets('manual retry runs once', (tester) async {
    var retries = 0;
    await pump(
      tester,
      available: true,
      pending: 1,
      onRetry: () async => retries++,
      onClear: () async {},
    );
    await tester.tap(find.byKey(const Key('offline-queue-retry')));
    await tester.pumpAndSettle();
    expect(retries, 1);
  });

  testWidgets('clearing needs a second confirmation', (tester) async {
    var clears = 0;
    await pump(
      tester,
      available: true,
      pending: 2,
      onRetry: () async {},
      onClear: () async => clears++,
    );
    await tester.tap(find.byKey(const Key('offline-queue-clear')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('offline-queue-clear-dialog')), findsOneWidget);
    expect(clears, 0);

    await tester.tap(find.byKey(const Key('offline-queue-clear-cancel')));
    await tester.pumpAndSettle();
    expect(clears, 0);

    await tester.tap(find.byKey(const Key('offline-queue-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('offline-queue-clear-confirm')));
    await tester.pumpAndSettle();
    expect(clears, 1);
  });

  testWidgets('without an encrypted vault nothing is offered', (tester) async {
    await pump(
      tester,
      available: false,
      onRetry: () async {},
      onClear: () async {},
    );
    expect(find.byKey(const Key('offline-queue-unavailable')), findsOneWidget);
    expect(
      find.text('本机加密存储不可用：离线待发不会缓存，请保持联网。'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('offline-queue-retry')), findsNothing);
    expect(find.byKey(const Key('offline-queue-clear')), findsNothing);
  });
}
