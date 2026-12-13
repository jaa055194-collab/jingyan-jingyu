import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/history_backfill_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_history_backfill_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> _unconfigured() => const {
  'configured': false,
  'consumed': false,
  'revision': 0,
  'rangeDays': null,
  'maxMessages': null,
  'maxBytes': null,
  'createdAt': null,
  'consumedAt': null,
  'targetMatches': false,
};

Map<String, Object?> _status({
  required bool consumed,
  required int revision,
  int? rangeDays = 7,
  bool targetMatches = true,
}) => {
  'configured': true,
  'consumed': consumed,
  'revision': revision,
  'rangeDays': rangeDays,
  'maxMessages': 50,
  'maxBytes': 4096,
  'createdAt': '2026-12-14T00:00:00.000Z',
  'consumedAt': consumed ? '2026-12-14T00:01:00.000Z' : null,
  'targetMatches': targetMatches,
};

Map<String, Object?> _estimate({int messages = 12, int? rangeDays = 7}) => {
  'messages': messages,
  'storedBytes': 4096,
  'approxBytes': 3072,
  'magnitude': 'small',
  'rangeDays': rangeDays,
  'maxMessages': 50,
  'maxBytes': 4096,
};

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Map<String, Object?> status = _unconfigured();
  Map<String, Object?> estimate = _estimate();
  final List<Map<String, Object?>> writes = [];
  bool failReads = false;
  int revision = 0;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method == 'GET') {
      if (failReads) throw const SocketException('offline');
      return status;
    }
    final action = body!['action'] as String;
    writes.add(body);
    switch (action) {
      case 'estimate':
        return estimate;
      case 'create':
        revision += 1;
        status = _status(
          consumed: false,
          revision: revision,
          rangeDays: body['rangeDays'] as int?,
        );
        return status;
      case 'consume':
        revision += 1;
        status = _status(consumed: true, revision: revision);
        return status;
      case 'revoke':
        status = _unconfigured();
        return const {'revoked': true};
      default:
        throw StateError('unexpected action $action');
    }
  }
}

Future<void> _pump(
  WidgetTester tester,
  _FakeConnection connection, {
  Object? Function()? sessionContext,
  Listenable? sessionChanges,
  OwnerHistoryBackfillApi? api,
}) async {
  tester.view.physicalSize = const Size(390, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(Brightness.light),
      home: HistoryBackfillScreen(
        api: api ?? OwnerHistoryBackfillApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
        sessionContext: sessionContext,
        sessionChanges: sessionChanges,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('unconfigured: shows the estimate and authorizes 7 days once',
      (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    await _pump(tester, connection);

    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('history-backfill-loading')), findsNothing);
    expect(find.byKey(const Key('history-backfill-unbound')), findsNothing);
    expect(find.byKey(const Key('history-backfill-body')), findsOneWidget);
    expect(find.byKey(const Key('history-backfill-failed')), findsNothing);
    expect(find.byKey(const Key('history-backfill-range-7')), findsOneWidget);
    expect(find.byKey(const Key('history-backfill-estimate')), findsOneWidget);
    expect(find.byKey(const Key('history-backfill-create')), findsOneWidget);

    await tester.tap(find.byKey(const Key('history-backfill-create')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('history-backfill-disclosure')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const Key('history-backfill-disclosure-confirm')),
    );
    await tester.pumpAndSettle();

    final create = connection.writes.firstWhere(
      (body) => body['action'] == 'create',
    );
    expect(create['rangeDays'], 7);
    expect(create['confirmAllHistory'], false);
    expect(find.byKey(const Key('history-backfill-status')), findsOneWidget);
    expect(find.byKey(const Key('history-backfill-consume')), findsOneWidget);
    expect(find.byKey(const Key('history-backfill-revoke')), findsOneWidget);
  });

  testWidgets('all history needs a second confirmation', (tester) async {
    final connection = _FakeConnection();
    connection.estimate = _estimate(messages: 400, rangeDays: null);
    addTearDown(connection.close);
    await _pump(tester, connection);

    await tester.tap(find.byKey(const Key('history-backfill-range-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('history-backfill-create')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('history-backfill-disclosure-confirm')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('history-backfill-all-confirm')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('history-backfill-all-cancel')));
    await tester.pumpAndSettle();
    expect(
      connection.writes.where((body) => body['action'] == 'create'),
      isEmpty,
    );

    await tester.tap(find.byKey(const Key('history-backfill-create')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('history-backfill-disclosure-confirm')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('history-backfill-all-confirm-button')),
    );
    await tester.pumpAndSettle();

    final create = connection.writes.firstWhere(
      (body) => body['action'] == 'create',
    );
    expect(create['rangeDays'], isNull);
    expect(create['confirmAllHistory'], true);
  });

  testWidgets('consume marks the grant used and blocks a second use',
      (tester) async {
    final connection = _FakeConnection();
    connection.status = _status(consumed: false, revision: 1);
    connection.revision = 1;
    addTearDown(connection.close);
    await _pump(tester, connection);

    await tester.tap(find.byKey(const Key('history-backfill-consume')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('history-backfill-consume-disclosure')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const Key('history-backfill-consume-confirm')),
    );
    await tester.pumpAndSettle();

    expect(find.text('已用（一次性）'), findsOneWidget);
    expect(find.byKey(const Key('history-backfill-consume')), findsNothing);
    expect(find.byKey(const Key('history-backfill-revoke')), findsNothing);
    expect(find.byKey(const Key('history-backfill-reset')), findsOneWidget);
  });

  testWidgets('a changed recipient disables consuming', (tester) async {
    final connection = _FakeConnection();
    connection.status = _status(
      consumed: false,
      revision: 1,
      targetMatches: false,
    );
    addTearDown(connection.close);
    await _pump(tester, connection);

    expect(
      find.byKey(const Key('history-backfill-target-warning')),
      findsOneWidget,
    );
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('history-backfill-consume')),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('revoke returns to the unconfigured form', (tester) async {
    final connection = _FakeConnection();
    connection.status = _status(consumed: false, revision: 1);
    addTearDown(connection.close);
    await _pump(tester, connection);

    await tester.tap(find.byKey(const Key('history-backfill-revoke')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('history-backfill-revoke-confirm')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('history-backfill-range-7')), findsOneWidget);
    expect(find.byKey(const Key('history-backfill-create')), findsOneWidget);
  });

  testWidgets('a locked or switched session clears the page', (tester) async {
    final connection = _FakeConnection();
    connection.status = _status(consumed: false, revision: 1);
    addTearDown(connection.close);
    final session = ValueNotifier<Object?>(Object());
    await _pump(
      tester,
      connection,
      sessionContext: () => session.value,
      sessionChanges: session,
    );
    expect(find.byKey(const Key('history-backfill-status')), findsOneWidget);

    session.value = Object();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('history-backfill-session-invalid')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('history-backfill-status')), findsNothing);
  });

  testWidgets('an unreachable host never authorizes anything', (tester) async {
    final connection = _FakeConnection();
    connection.failReads = true;
    addTearDown(connection.close);
    await _pump(tester, connection);

    expect(find.byKey(const Key('history-backfill-failed')), findsOneWidget);
    expect(connection.writes, isEmpty);
  });
}
