import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/memory_library_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_memory_library_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final List<({String method, String path})> calls = [];
  bool unauthorized = false;
  bool failReads = false;
  bool summariesUnauthorized = false;
  bool summariesNotConnected = false;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method: method, path: path));
    if (method != 'GET') {
      throw StateError('the memory library page must never write');
    }
    if (unauthorized) {
      throw const HostRequestException(
        Failure(FailureCode.forbidden, 'Memory library not authorized'),
      );
    }
    if (failReads) throw const SocketException('offline');
    if (path.contains('/context')) {
      return {
        'available': true,
        'tokenAccounting': 'unavailable',
        'window': 'last_20_messages',
        'recentMessages': 4,
        'recentBytes': 2048,
        'memoryBytes': 1024,
      };
    }
    if (path.contains('/health')) {
      return {
        'available': true,
        'generation': 'g1',
        'settingsRevision': 1,
        'gates': [
          {'id': 'memory_capture', 'state': 'granted', 'reason': 'enabled'},
          {'id': 'summaries', 'state': 'granted', 'reason': 'summary_enabled'},
        ],
      };
    }
    if (path.contains('/memories/')) {
      return {
        'available': true,
        'id': 'm-1',
        'tier': 't0',
        'status': 'active',
        'evidence': 'userStated',
        'createdAt': '2026-01-01T00:00:00.000Z',
        'text': '记住我喜欢桂花',
        'sourceCount': 1,
        'sources': [
          {'messageId': 'msg-1', 'sentAt': '2026-01-01T00:00:00.000Z'},
        ],
      };
    }
    if (path.contains('/memories')) {
      return {
        'available': true,
        'items': [
          {
            'id': 'm-1',
            'tier': 't0',
            'status': 'active',
            'createdAt': '2026-01-01T00:00:00.000Z',
            'preview': '记住我喜欢桂花',
          },
        ],
        'nextAfter': null,
      };
    }
    if (path.contains('/summaries/')) {
      if (summariesUnauthorized) {
        throw const HostRequestException(
          Failure(FailureCode.forbidden, 'Summaries not authorized'),
        );
      }
      return {
        'available': true,
        'summaryId': 's-1',
        'status': 'published',
        'kind': 'rolling',
        'version': 1,
        'recordedAt': '2026-01-01T00:00:00.000Z',
        'text': 'owner: 记住我喜欢桂花\nai: 好，我记住了',
        'sourceCount': 2,
        'sources': [
          {'messageId': 'msg-1', 'sentAt': '2026-01-01T00:00:00.000Z'},
          {'messageId': 'msg-2', 'sentAt': '2026-01-01T00:01:00.000Z'},
        ],
      };
    }
    if (summariesUnauthorized) {
      throw const HostRequestException(
        Failure(FailureCode.forbidden, 'Summaries not authorized'),
      );
    }
    if (summariesNotConnected) {
      return {
        'available': false,
        'reason': 'table_missing',
        'items': const <Object?>[],
        'nextAfter': null,
      };
    }
    return {
      'available': true,
      'items': [
        {
          'summaryId': 's-1',
          'status': 'published',
          'kind': 'rolling',
          'version': 1,
          'sourceCount': 2,
          'recordedAt': '2026-01-01T00:00:00.000Z',
          'preview': 'owner: 记住我喜欢桂花',
        },
      ],
      'nextAfter': null,
    };
  }
}

Future<void> _pump(
  WidgetTester tester,
  _FakeConnection connection, {
  Object? Function()? sessionContext,
  Listenable? sessionChanges,
  String? aiAccountId = 'ai-1',
  VoidCallback? onOpenAutoMemory,
}) async {
  tester.view.physicalSize = const Size(390, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(Brightness.light),
      home: MemoryLibraryScreen(
        api: aiAccountId == null
            ? null
            : OwnerMemoryLibraryApi(connection),
        aiAccountId: aiAccountId,
        aiDisplayName: '小鲸',
        sessionContext: sessionContext,
        sessionChanges: sessionChanges,
        onOpenAutoMemory: onOpenAutoMemory,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows bytes-only context, gates, memory and summary previews',
      (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    await _pump(tester, connection);

    expect(find.byKey(const Key('memory-library-context')), findsOneWidget);
    expect(find.byKey(const Key('memory-library-health')), findsOneWidget);
    expect(find.byKey(const Key('memory-library-gate-summaries')), findsOneWidget);
    expect(find.byKey(const Key('memory-library-item-m-1')), findsOneWidget);
    expect(find.byKey(const Key('memory-library-summary-s-1')), findsOneWidget);
    expect(
      find.byKey(const Key('memory-library-summaries-not-connected')),
      findsNothing,
    );
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(connection.calls.every((call) => call.method == 'GET'), isTrue);
  });

  testWidgets('an undelivered summary layer still reads as not connected',
      (tester) async {
    final connection = _FakeConnection()..summariesNotConnected = true;
    addTearDown(connection.close);
    await _pump(tester, connection);

    expect(
      find.byKey(const Key('memory-library-summaries-not-connected')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('memory-library-summary-s-1')), findsNothing);
  });

  testWidgets('an unauthorized summary layer keeps the rest of the page',
      (tester) async {
    final connection = _FakeConnection()..summariesUnauthorized = true;
    addTearDown(connection.close);
    await _pump(tester, connection);

    expect(find.byKey(const Key('memory-library-body')), findsOneWidget);
    expect(find.byKey(const Key('memory-library-item-m-1')), findsOneWidget);
    expect(
      find.byKey(const Key('memory-library-summaries-unauthorized')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('memory-library-summary-s-1')), findsNothing);
  });

  testWidgets('a summary detail read shows body and source handles only',
      (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    await _pump(tester, connection);

    await tester.tap(find.byKey(const Key('memory-library-summary-s-1')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('memory-library-summary-detail')),
      findsOneWidget,
    );
    expect(find.textContaining('记住我喜欢桂花'), findsWidgets);
    expect(
      find.byKey(const Key('memory-library-summary-detail-sources')),
      findsOneWidget,
    );
    expect(connection.calls.every((call) => call.method == 'GET'), isTrue);
  });

  testWidgets('a detail read shows text and source handles only', (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    await _pump(tester, connection);

    await tester.tap(find.byKey(const Key('memory-library-item-m-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('memory-library-detail')), findsOneWidget);
    expect(find.text('记住我喜欢桂花'), findsOneWidget);
    expect(
      find.byKey(const Key('memory-library-detail-sources')),
      findsOneWidget,
    );
    expect(connection.calls.every((call) => call.method == 'GET'), isTrue);
  });

  testWidgets('an unauthorized grant shows no entry or count', (tester) async {
    final connection = _FakeConnection()..unauthorized = true;
    addTearDown(connection.close);
    await _pump(tester, connection);

    expect(find.byKey(const Key('memory-library-unauthorized')), findsOneWidget);
    expect(find.byKey(const Key('memory-library-body')), findsNothing);
    expect(find.byKey(const Key('memory-library-item-m-1')), findsNothing);
    expect(find.text('还没有开启自动记忆'), findsOneWidget);
    expect(find.textContaining('高级配置 → 自动记忆'), findsOneWidget);
    expect(
      find.byKey(const Key('memory-library-open-auto-memory')),
      findsNothing,
      reason: 'without a route there must be no dead button',
    );
  });

  testWidgets('the unauthorized state opens this AI settings when wired',
      (tester) async {
    final connection = _FakeConnection()..unauthorized = true;
    addTearDown(connection.close);
    var opened = 0;
    await _pump(tester, connection, onOpenAutoMemory: () => opened++);

    final button = find.byKey(const Key('memory-library-open-auto-memory'));
    expect(button, findsOneWidget);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(opened, 1);
    expect(find.byKey(const Key('memory-library-item-m-1')), findsNothing);
  });

  testWidgets('an unreachable host never falls back to cached content',
      (tester) async {
    final connection = _FakeConnection()..failReads = true;
    addTearDown(connection.close);
    await _pump(tester, connection);

    expect(find.byKey(const Key('memory-library-failed')), findsOneWidget);
    expect(find.byKey(const Key('memory-library-body')), findsNothing);
  });

  testWidgets('without a host connection the page stays unbound', (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    await _pump(tester, connection, aiAccountId: null);

    expect(find.byKey(const Key('memory-library-unbound')), findsOneWidget);
    expect(connection.calls, isEmpty);
  });

  testWidgets('a locked or switched session clears the page', (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    final session = ValueNotifier<Object?>(Object());
    await _pump(
      tester,
      connection,
      sessionContext: () => session.value,
      sessionChanges: session,
    );
    expect(find.byKey(const Key('memory-library-body')), findsOneWidget);

    session.value = Object();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('memory-library-session-invalid')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('memory-library-body')), findsNothing);
  });
}
